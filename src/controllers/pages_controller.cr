class PagesController < ApplicationController
  # get /pages/*path
  #
  # Query parameters select the page's history views, which share the
  # page URL so the page's ACL applies to them:
  #   ?history    list of commits that touched the page
  #   ?rev=<oid>  page content as of that commit
  #   ?diff=<oid> what that commit changed in the page
  def show
    # Permissions are checked against the page's canonical URL rather than
    # the path as typed: /pages/Secret and /pages/secr%65t are "secret".
    page = Fluence::Page.new params.url["path"]
    acl_permit! :read, page.url
    page.process!

    if params.query.has_key? "history"
      show_history page
    elsif rev = params.query["rev"]?.try(&.scrub)
      show_revision page, rev
    elsif rev = params.query["diff"]?.try(&.scrub)
      show_diff page, rev
    else
      show_show page, Fluence::Media.new(page.name)
    end
  end

  # Commits that touched the page; the newest HISTORY_LIMIT unless ?all.
  HISTORY_LIMIT = 100

  private def show_history(page)
    limit = params.query.has_key?("all") ? 0 : HISTORY_LIMIT
    commits = page.history limit
    truncated = limit > 0 && commits.size == limit
    tree = page_tree
    title = "History of #{page.title} - #{title()}"
    render "history.slang"
  end

  private def show_revision(page, rev)
    commit = commit_or_redirect(page, rev) || return
    body = page.read_at commit
    body_html = Fluence::Markdown.to_html body
    writable = Fluence::ACL.permitted? current_user, page.url, Acl::Perm::Write
    tree = page_tree
    title = "#{page.title} @ #{commit.short_oid} - #{title()}"
    render "revision.slang"
  rescue Fluence::Error404
    flash["danger"] = "The page did not exist in revision #{rev}."
    redirect_to "#{page.url}?history"
  end

  private def show_diff(page, rev)
    commit = commit_or_redirect(page, rev) || return
    diff = page.diff commit
    tree = page_tree
    title = "Changes to #{page.title} @ #{commit.short_oid} - #{title()}"
    render "diff.slang"
  end

  # The commit *rev* from the page's history, or nil after redirecting to
  # the history when it is not one of them.
  private def commit_or_redirect(page, rev) : Fluence::Storage::Commit?
    if rev.matches? Fluence::Storage::REV
      commit = page.history.find &.oid.starts_with?(rev)
    end
    return commit if commit
    flash["danger"] = "Revision '#{rev}' is not part of the history of page '#{page.name}'."
    redirect_to "#{page.url}?history"
    nil
  end

  # *conflict* is a message to a user whose edit, *unsaved*, was refused
  # because of somebody else's. The editor then shows theirs again.
  private def show_show(page, media, conflict : String? = nil, unsaved : String? = nil)
    exists = !page.content.nil?
    base = Fluence::File.version page.content
    body = page.content || ""
    body_html = Fluence::Markdown.to_html body
    last_commit = exists ? page.history(1).first? : nil
    writable = Fluence::ACL.permitted? current_user, page.url, Acl::Perm::Write
    body = page.default_content if writable && !exists
    body = unsaved if unsaved
    open_in_edit = open_in_edit? page, exists

    unless exists || conflict
      flash["info"] = "The page '#{page.name}' does not exist yet."
      if writable
        flash["info"] += " You could create it by typing and saving new content."
      else
        flash["info"] += " Register or login to be able to create it."
      end
    end

    groups_read = Fluence::ACL.groups_having_any_access_to page.url, Acl::Perm::Read
    groups_write = Fluence::ACL.groups_having_any_access_to page.url, Acl::Perm::Write, true
    title = "#{page.title} - #{title()}"

    tree = page_tree

    render "show.slang"
  end

  # Whether the editor opens in edit mode (as opposed to preview) for
  # *page* (which *exists* or not): the ?edit and ?view query parameters
  # decide, then the user's editor_mode setting, otherwise the
  # open_*_in_edit options.
  private def open_in_edit?(page, exists : Bool) : Bool
    return true if params.query.has_key? "edit"
    return false if params.query.has_key? "view"
    case current_user.settings.editor_mode
    when "edit" then return true
    when "view" then return false
    end
    options = Fluence::OPTIONS
    options.open_in_edit ||
      (!exists && options.open_new_in_edit) ||
      (exists && page.content.presence.nil? && options.open_empty_in_edit)
  end

  # post /pages/*path
  def update
    page = Fluence::Page.new params.url["path"]
    acl_permit! :write, page.url
    if params.body["rename"]?
      update_rename(page)
    elsif params.body["delete"]?
      update_delete(page)
      # We do not want empty body to mean page deletion.
      # elsif (params.body["body"]?.to_s.empty?)
      #  update_delete(page)
    else
      update_edit(page)
    end
  end

  private def update_rename(main_page)
    new_main_name = params.body["input-page-name"]?.to_s.strip
    return redirect_to main_page.url if new_main_name.empty?
    # TODO: if input-page-name does not begin with /, do relative rename to the current path
    renaming = Fluence::Page::Renaming.new main_page, new_main_name, subtree: !!params.body["input-page-subtree"]?
    return unless writable! main_page, renaming.old_urls
    renaming.new_urls.each do |url|
      unless Fluence::ACL.permitted?(current_user, url, Acl::Perm::Write)
        raise Fluence::Error403.new "You are not permitted to write to '#{url}'."
      end
    end

    renaming.run! current_user, intlinks: !!params.body["input-page-intlinks"]?
    renaming.pages.each do |old_name, new_name|
      flash["success success-#{old_name}"] = "Page '#{old_name}' has been renamed to '#{new_name}'"
    end
    if renaming.links_left?
      flash["warning"] = "Some pages still have links to the old name: you are not permitted to change them, or they are not valid UTF-8."
    end
    redirect_to Fluence::Page.new(new_main_name).url
  rescue e : Fluence::Page::AlreadyExists | Fluence::Error
    flash["danger danger-#{main_page.name}"] = e.to_s
    redirect_to main_page.url
  end

  private def update_delete(main_page)
    unless params.body["input-page-name"]?.to_s.strip.empty?
      pages = [main_page]
      if params.body["input-page-subtree"]?
        pages += subtree_of main_page
      end
      return unless writable! main_page, pages.map(&.url) + pages.flat_map { |page| attachment_urls page }

      pages.each do |page|
        page.delete current_user if page.exists?
        flash["success success-#{page.name}"] = "Page '#{page.name}' has been deleted"
      rescue e
        flash["danger danger-#{page.name}"] = e.to_s
        redirect_to page.url
        return
      end
    end
    redirect_to "#{Fluence::OPTIONS.homepage}"
  end

  # Saves the page body. Answers JSON ({success} or {success, error}) when
  # the client asks for it (Accept: application/json), as "Save & continue"
  # does; otherwise redirects to the page, reopening the editor when the
  # form was submitted with "continue".
  #
  # The editor also sends the version of the page it was opened with, as
  # "base". If that is not the current one any more, nothing is saved, and
  # the user gets a warning, and the current version as the new "base": saving
  # once more then replaces it. Requests without a "base" always save.
  private def update_edit(page)
    action = page.exists? ? "updated" : "created"
    error = nil
    # Browsers submit the text of a form with CRLF line ends.
    body = params.body["body"].gsub("\r\n", "\n")
    begin
      page.update! current_user, body, params.body["summary"]?, params.body["base"]?
    rescue Fluence::EditConflict
      return edit_conflict page, body
    rescue err
      error = "Error: cannot update #{page.name}, #{err.message}"
    end

    if wants_json?
      @env.response.content_type = "application/json"
      return (error ? {success: false, error: error} : {success: true, title: page.title, base: Fluence::File.version(body)}).to_json
    end
    if error
      flash["danger"] = error
    else
      flash["success"] = %Q(Page '#{page.name}' has been #{action})
    end
    redirect_to params.body["continue"]? ? "#{page.url}?edit" : page.url
  end

  private def edit_conflict(page, unsaved : String)
    page.process!
    message = "This page has been #{page.content ? "changed" : "deleted or renamed"}#{last_change page} since you began to edit it."
    if wants_json?
      @env.response.content_type = "application/json"
      return {success: false, error: message, conflict: true, base: Fluence::File.version(page.content)}.to_json
    end
    @env.response.status_code = 409
    show_show page, Fluence::Media.new(page.name), message, unsaved
  end

  # Who made the last change of the page, and when, if it is in the history:
  # in a working tree, files can be changed without a commit.
  private def last_change(page) : String?
    return unless commit = page.history(1).first?
    content = begin
      page.read_at commit
    rescue Fluence::Error404
      nil
    end
    " by #{commit.author} (#{commit.time.to_s "%Y-%m-%d %H:%M"})" if content == page.content
  end

  # get /sitemap
  def sitemap
    acl_permit! :read
    tree = page_tree
    media = media_tree
    title = "Sitemap - #{title()}"
    render "sitemap.slang"
  end

  # get /pages/search?q=
  #
  # Searches page names, titles, and content, and attachment names and
  # (text) content; each result is subject to the requester's read ACL.
  def search
    acl_permit! :read
    query = params.query["q"]?.to_s.delete('\0').strip
    results = [] of Fluence::Page
    media_results = [] of Fluence::Media
    unless query.empty?
      user = current_user
      results = Fluence::PAGES.search_entries(query).select do |page|
        Fluence::ACL.permitted? user, page.url, Acl::Perm::Read
      end
      media_results = Fluence::MEDIA.search_entries(query).select do |media|
        Fluence::ACL.permitted? user, media.url, Acl::Perm::Read
      end
    end
    title = "Search - #{title()}"
    render "search.slang"
  end

  # The page an attachment ("<page name>/<file name>") belongs to; nil
  # for media stored outside any page's directory.
  private def owner_page(media : Fluence::Media) : Fluence::Page?
    dir = ::File.dirname media.name
    dir == "." ? nil : Fluence::Page.new(dir)
  end

  # get /titles/*slug
  #
  # Pages looked up by title: every readable page whose title (or name's
  # last component) slugifies to *slug*. A single match redirects to the
  # page; several are shown one after another, so that e.g. each team
  # member's ".../calendar" page appears together on /titles/calendar.
  def titles
    slug = Fluence::Page.sanitize(params.url["slug"].to_s).strip "/"
    acl_permit! :read, "#{Fluence::OPTIONS.titles_prefix}/#{slug}"
    pages = Fluence::PAGES.with_slug(slug).select do |page|
      Fluence::ACL.permitted?(current_user, page.url, Acl::Perm::Read)
    end
    if pages.size == 1
      redirect_to pages.first.url
      return
    end
    sections = pages.map { |page| {page, Fluence::Markdown.to_html(page.read)} }
    tree = page_tree
    title = "Pages titled '#{slug}' - #{title()}"
    html = render "titles.slang"
    pages.empty? ? not_found(html) : html
  end

  # Whether the user may write to all *urls*, those of *main_page*, perhaps
  # its subpages, and their attachments; if not, a flash and a redirect are
  # queued. Which ones are protected is not told, since the user may not be
  # permitted to know of them.
  private def writable!(main_page, urls : Array(String)) : Bool
    user = current_user
    refused = urls.find { |url| !Fluence::ACL.permitted?(user, url, Acl::Perm::Write) }
    return true unless refused
    kind = refused.starts_with?("#{Fluence::OPTIONS.pages_prefix}/") ? "subpages" : "attachments"
    flash["danger"] = "You are not permitted to write to all #{kind} of '#{main_page.name}'."
    redirect_to main_page.url
    false
  end

  private def attachment_urls(page) : Array(String)
    page.attachment_paths.map { |path| "#{Fluence::OPTIONS.media_prefix}/#{path.lchop("media/").scrub}" }
  end

  private def subtree_of(page)
    Fluence::PAGES.names(page.name).map { |name| Fluence::Page.new(name) }
  end
end

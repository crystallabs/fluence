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

  private def show_show(page, media)
    exists = !page.content.nil?
    body = page.content || ""
    body_html = Fluence::Markdown.to_html body
    last_commit = exists ? page.history(1).first? : nil
    writable = Fluence::ACL.permitted? current_user, page.url, Acl::Perm::Write
    body = page.default_content if writable && !exists
    open_in_edit = open_in_edit? page, exists

    unless exists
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
    subtree = !!params.body["input-page-subtree"]?
    overwrite = !!params.body["input-page-overwrite"]?
    pages = [main_page]
    if subtree
      pages += subtree_of main_page
    end
    return unless writable! main_page, pages
    # TODO: if input-page-name does not begin with /, do relative rename to the current path

    page = main_page
    old_url = page.url
    begin
      old_main_name = main_page.name
      new_main_name = Fluence::Page.new(new_main_name).name
      renames = pages.map { |entry| {entry, Fluence::Page.new(new_main_name + entry.name.lchop(old_main_name))} }
      # Checked for all pages before the first one is moved, so that a
      # subtree is not left half renamed.
      renames.each { |entry, new_page| check_rename! entry, new_page, overwrite }

      renames.each do |entry, new_page|
        page, old_url, old_name = entry, entry.url, entry.name
        page.rename! current_user, new_page.name, overwrite, intlinks: !!params.body["input-page-intlinks"]?,
          subtree: subtree ? {old_main_name, new_main_name} : nil
        flash["success success-#{old_name}"] = "Page '#{old_name}' has been renamed to '#{page.name}'"
        if page.links_left?
          flash["warning warning-#{old_name}"] = "Some links to '#{old_name}' are in pages you are not permitted to change, and still have the old name."
        end
      end
    rescue e : Fluence::Page::AlreadyExists | Fluence::Error
      flash["danger danger-#{page.name}"] = e.to_s
      return redirect_to old_url
    end
    redirect_to main_page.url
  end

  # Raises unless *page* can be renamed to *new_page*: the user must be
  # permitted to write at the destination too, including where the page's
  # attachments move to, and there must be no page yet, unless it is to be
  # overwritten.
  private def check_rename!(page, new_page, overwrite : Bool)
    old_url, new_url = {page, new_page}.map { |entry| Fluence::Media.new(entry.name).url }
    destinations = [new_page.url] + attachment_urls(page).map { |url| new_url + url.lchop(old_url) }
    destinations.each do |url|
      unless Fluence::ACL.permitted?(current_user, url, Acl::Perm::Write)
        raise Fluence::Error403.new "You are not permitted to write to '#{url}'."
      end
    end
    page.check_destination! new_page, overwrite
  end

  private def update_delete(main_page)
    unless params.body["input-page-name"]?.to_s.strip.empty?
      pages = [main_page]
      if params.body["input-page-subtree"]?
        pages += subtree_of main_page
      end
      return unless writable! main_page, pages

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
  private def update_edit(page)
    action = page.exists? ? "updated" : "created"
    error = nil
    begin
      # Browsers submit the text of a form with CRLF line ends.
      page.update! current_user, params.body["body"].gsub("\r\n", "\n"), params.body["summary"]?
    rescue err
      error = "Error: cannot update #{page.name}, #{err.message}"
    end

    if wants_json?
      @env.response.content_type = "application/json"
      return (error ? {success: false, error: error} : {success: true, title: page.title}).to_json
    end
    if error
      flash["danger"] = error
    else
      flash["success"] = %Q(Page '#{page.name}' has been #{action})
    end
    redirect_to params.body["continue"]? ? "#{page.url}?edit" : page.url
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

  # Whether the user may write to all *pages* (*main_page* and perhaps its
  # subpages) and their attachments; if not, a flash and a redirect are
  # queued. Which ones are protected is not told, since the user may not be
  # permitted to know of them.
  private def writable!(main_page, pages) : Bool
    user = current_user
    protected_entries = if !pages.all? { |page| Fluence::ACL.permitted?(user, page.url, Acl::Perm::Write) }
                          "subpages"
                        elsif !pages.all? { |page| attachment_urls(page).all? { |url| Fluence::ACL.permitted?(user, url, Acl::Perm::Write) } }
                          "attachments"
                        end
    return true unless protected_entries
    flash["danger"] = "You are not permitted to write to all #{protected_entries} of '#{main_page.name}'."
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

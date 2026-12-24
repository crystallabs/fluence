require "uri"

require "./file"
require "./errors"
require "./page/*"

# `Page` is a representation of something that can be accessed
# from a URL /pages/*path.
#
# It associates a name (and URL) with content stored under "pages/" in the
# wiki storage. Title, table of contents, and internal links are derived
# from the content on demand via `process!`; nothing is cached.
class Fluence::Page < Fluence::File
  property slug : String # URL-friendly title
  property toc : Page::TableOfContent::Toc
  property intlinks : Page::InternalLinks::LinkList

  # The content as of the last `process!`; nil if the page did not exist.
  getter content : String?

  def initialize(name : String)
    name = Page.sanitize(name).strip "/"
    raise Error403.new "The page name is empty" if name.empty?
    title = ::File.basename name
    super("pages/#{name}.md", name, "#{Fluence::OPTIONS.pages_prefix}/#{name}", title)

    @slug = Page.title_to_slug @title
    @intlinks = Page::InternalLinks::LinkList.new
    @toc = Page::TableOfContent::Toc.new

    jail!
  end

  def storage_prefix : String
    "pages"
  end

  def kind : String
    "page"
  end

  # Beginning of the URL
  def url_prefix : String
    Fluence::OPTIONS.pages_prefix
  end

  # Translates a storage path ("pages/test/title.md") into a page name
  # ("test/title"); nil for paths that are not wiki pages, or whose name
  # is not addressable by URL (see `File.canonical_name?`).
  def self.storage_path_to_name(path : String) : String?
    return unless path.starts_with?("pages/") && path.ends_with?(".md")
    name = path.lchop("pages/").chomp(".md")
    name if canonical_name?(name)
  end

  # Content a new page starts with in the editor: a heading made from the
  # last component of the name ("docs/my-page" -> "# My Page").
  def default_content : String
    "# #{::File.basename(@name).split('-').map(&.capitalize).join(' ')}\n\n"
  end

  # Pages take their display title from their first markdown heading.
  def self.titled?
    true
  end

  # Pages are text. Bytes that are not UTF-8 (a page pushed in another
  # encoding) are replaced, since text operations on them would raise.
  def read : String
    super.scrub
  end

  def read_at(commit : Fluence::Storage::Commit) : String
    super.scrub
  end

  def diff(commit : Fluence::Storage::Commit) : String
    super.scrub
  end

  # Re-derives title, table of contents, and internal links from content.
  def process!
    @content = begin
      read
    rescue Error404
      nil
    end
    content = @content || ""
    @toc = Page::TableOfContent.toc content
    @title = Page::TableOfContent.title(@toc) || ::File.basename(@name)
    @slug = Page.title_to_slug @title
    @intlinks = Page::InternalLinks.links_in_content content, @name
    self
  end

  def children1
    Fluence::PAGES.children1 self
  end

  # Names under which a page could not be opened, since the wiki has
  # something else at their URL (see config/routes.cr).
  RESERVED_NAMES = %w[search]

  # Raises `Error403` if the page is about to get a reserved name. One that
  # has it already (from a `git push`) can still be changed.
  private def check_reserved!(page : Fluence::File)
    if RESERVED_NAMES.includes?(page.name) && !page.exists?
      raise Error403.new "The name '#{page.name}' is reserved"
    end
  end

  def write(user : Fluence::User, body, summary : String? = nil, details : String? = nil)
    check_reserved! self
    super
  end

  def check_destination!(new_page : Fluence::File, overwrite : Bool)
    check_reserved! new_page
    super
  end

  # Does any page exist below this one?
  def directory?
    !subpage_names.empty?
  end

  # Names of the existing pages below this one.
  private def subpage_names : Array(String)
    Fluence::PAGES.names @name
  end

  # Storage paths of this page's attachments: everything under
  # "media/<name>/" except what belongs to a subpage, whose attachments
  # are its own and stay with it.
  def attachment_paths : Array(String)
    reserved = subpage_names.map { |name| "media/#{name}/" }
    storage.list("media/#{@name}/").reject { |path| reserved.any? { |dir| path.starts_with? dir } }
  end

  # Deletes the page together with its attachments (but not those of
  # subpages, see `#attachment_paths`), in one commit.
  def delete(user : Fluence::User)
    jail!
    attachments = attachment_paths
    details = attachments.empty? ? nil : "Removed along:\n" + attachments.join("\n") { |path| "  #{path}" }
    storage.delete [@path] + attachments, user, commit_message("Delete #{kind} #{@name}", nil, details)
    self
  end

  # Renames the page without modifying the current Page object. The
  # page's attachments move with it, in the same commit.
  # Returns the new Page object.
  def rename(user : Fluence::User, new_name, overwrite = false)
    new_page = Page.new(new_name)
    old_prefix = "media/#{@name}/"
    moves = attachment_paths.map { |path| {path, "media/#{new_page.name}/#{path.lchop old_prefix}"} }
    rename_to new_page, user, overwrite, moves
  end

  # Renames the page (with its attachments), updates self, and returns
  # self. In the page itself, links to the moved attachments, to itself, and
  # relative ones are rewritten to keep working; with *intlinks*, links
  # pointing at the old page name (and at its attachments) are rewritten in
  # all other pages too. When the rename is part of that of a whole subtree,
  # *subtree* holds the old and new name of its top page.
  def rename!(user : Fluence::User, new_name, overwrite = false, intlinks = false, subtree : {String, String}? = nil)
    old_name = @name
    # Attachments of subpages do not move, so links to them stay as well.
    keep = subpage_names.map { |name| media_url_for name }
    new_page = rename user, new_name, overwrite
    @path = new_page.path
    @name = new_page.name
    @url = new_page.url

    rewrite_own_links user, old_name, keep, subtree || {old_name, @name}, !subtree.nil?
    update_links user, old_name, keep if intlinks
    process!

    self
  end

  # URL under which the attachments of the page named *name* live.
  private def media_url_for(name : String) : String
    "#{Fluence::OPTIONS.media_prefix}/#{name}"
  end

  # Rewrites this page's own links after its rename from *old_name*: those
  # to its attachments, except under the *keep* URL prefixes (attachments
  # of subpages), and those to pages, of which *moved* (or, if *below*,
  # everything under it too) has a new name. No-op when nothing changes.
  private def rewrite_own_links(user : Fluence::User, old_name : String, keep : Array(String),
                                moved : {String, String}, below : Bool)
    content = read rescue return
    updated = Page::InternalLinks.rewrite_prefix content, media_url_for(old_name), media_url_for(@name), except: keep
    updated = Page::InternalLinks.rewrite_moved updated, old_name, @name do |name|
      if name == moved[0] || (below && name.starts_with?("#{moved[0]}/"))
        moved[1] + name.lchop(moved[0])
      else
        name
      end
    end
    return if updated == content
    write user, updated, nil, "Rewrite the page's own links after renaming page #{old_name} -> #{@name}"
  end

  private def pages_with_content(pages : Array(Page)) : Array({Page, String})
    contents = storage.read_files pages.map(&.path)
    pages.compact_map { |page| contents[page.path]?.try { |content| {page, content.scrub} } }
  end

  # Whether the last `#rename!` left links to the old name in pages the user
  # may not write to.
  getter? links_left = false

  # Rewrites markdown links resolving to *old_name*, and links to its
  # attachments (but not those under *keep*), in all other pages the user
  # may write to, to point at this page's current name.
  private def update_links(user : Fluence::User, old_name : String, keep : Array(String))
    pages = Fluence::PAGES.names.reject(@name).map { |name| Fluence::Page.new name }
    # In batches, so as not to hold the whole wiki in memory.
    pages.each_slice(100).flat_map { |slice| pages_with_content slice }.each do |page, content|
      name = page.name
      updated = Page::InternalLinks.rewrite_links content, name, old_name, @url
      updated = Page::InternalLinks.rewrite_prefix updated, media_url_for(old_name), media_url_for(@name), except: keep
      next if updated == content
      unless Fluence::ACL.permitted? user, page.url, Acl::Perm::Write
        @links_left = true
        next
      end
      page.write user, updated, nil, "Update links after renaming page #{old_name} -> #{@name}"
    end
  end
end

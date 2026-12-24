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
    document = Fluence::Markdown.parse content
    @toc = Page::TableOfContent.toc document
    @title = Page::TableOfContent.title(@toc) || ::File.basename(@name)
    @slug = Page.title_to_slug @title
    @intlinks = Page::InternalLinks.links_in_content content, @name, document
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
  def check_reserved!
    if RESERVED_NAMES.includes?(name) && !exists?
      raise Error403.new "The name '#{name}' is reserved"
    end
  end

  def write(user : Fluence::User, body, summary : String? = nil, details : String? = nil)
    check_reserved!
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

  # Renames the page together with its attachments, updates self, and
  # returns self; see `Renaming`, which also renames subpages.
  def rename!(user : Fluence::User, new_name : String, overwrite = false, intlinks = false)
    renaming = Renaming.new self, new_name
    renaming.run! user, overwrite, intlinks
    new_page = Page.new renaming.pages[@name]
    @path = new_page.path
    @name = new_page.name
    @url = new_page.url
    process!
  end
end

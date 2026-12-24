require "digest/sha256"

require "./errors"
require "./storage"

# `File` is a representation of anything that can be accessed
# via some sort of an URL and has ACLs applying to it.

# It is used to associate storage path, url and data.
#
# Pages and Media are two primary uses.
#
# Content lives in `Fluence::Storage` under a repo-relative path such as
# "pages/foo.md"; `jail!` ensures the path cannot escape the class' subtree.
abstract class Fluence::File
  class AlreadyExists < Exception
  end

  # Repo-relative storage path, e.g. "pages/foo/bar.md"
  property path : String

  # Name of the entry, e.g. "foo/bar"
  property name : String

  # Complete URL of the entry
  property url : String

  # Title of the entry
  property title : String

  def initialize(@path, @name, @url, @title)
  end

  abstract def url_prefix : String

  # Storage subtree this class lives under, e.g. "pages".
  abstract def storage_prefix : String

  # Re-derives metadata (title etc.) from the current content.
  abstract def process!

  # Kind of entry as named in commit messages: "page" or "media".
  abstract def kind : String

  protected def storage : Fluence::Storage
    Fluence::Storage.current
  end

  # Verifies that the storage path is normalized and stays within this
  # class' subtree (no "..", absolute paths, etc.), raising `Error403`
  # otherwise.
  def jail!
    jail_check @path
    self
  end

  private def jail_check(path : String)
    prefix = "#{storage_prefix}/"
    normalized = Path.posix(path).normalize.to_s
    unless normalized == path && path.starts_with?(prefix) && path.size > prefix.size
      raise Error403.new "Out of chroot (#{path} on #{prefix})"
    end
    # Git refuses such paths, but only after a working tree has the file.
    if path.split('/').any? &.compare(".git", case_insensitive: true).zero?
      raise Error403.new "Reserved name: #{path}"
    end
  end

  # Reads the content.
  def read
    jail!
    storage.read @path
  end

  # Identifies *content* (nil if there is none): an editor gets the version
  # of what it shows, and gives it back when saving (see `#write`).
  def self.version(content : String?) : String
    content ? Digest::SHA256.hexdigest(content.scrub) : "none"
  end

  # Writes *body*, re-derives metadata, and returns self. *summary* is an
  # optional user-supplied description of the change for the commit message;
  # for *base* see `#write`.
  def update!(user : Fluence::User, body, summary : String? = nil, base : String? = nil)
    write user, body, summary, base: base
    process!
    self
  end

  # Writes *body* as the new content, committing to git. The commit subject
  # names the action, kind, and entry ("Update page foo"); *summary* and
  # *details* go into the commit body.
  #
  # Raises `EditConflict` if the current content is not the version *base*
  # any more, on which *body* was written, unless it is *body* already.
  def write(user : Fluence::User, body, summary : String? = nil, details : String? = nil, base : String? = nil)
    jail!
    verb = exists? ? "Update" : create_verb
    check = ->(current : String?) do
      raise EditConflict.new unless current == body || base == Fluence::File.version(current)
    end
    storage.write @path, body, user, commit_message("#{verb} #{kind} #{@name}", summary, details), base ? check : nil
  end

  # Deletes the content, committing to git.
  def delete(user : Fluence::User)
    jail!
    storage.delete @path, user, commit_message("Delete #{kind} #{@name}")
    self
  end

  # Verb used in the commit subject when the entry is first written.
  protected def create_verb : String
    "Create"
  end

  # Longest accepted user-supplied change summary, in characters.
  SUMMARY_LIMIT = 500

  # Assembles a git commit message: *subject* line, then the user's
  # *summary* (trimmed to `SUMMARY_LIMIT`) and *details* as paragraphs,
  # each omitted when empty.
  protected def commit_message(subject : String, summary : String? = nil, details : String? = nil) : String
    paragraphs = [subject]
    # Control characters other than newlines and tabs mean nothing in a
    # message (and separate the fields of `Storage::LOG_FORMAT`).
    if summary = summary.try &.gsub(/[\x00-\x08\x0b-\x1f\x7f]/, "").strip.presence
      paragraphs << summary[0, SUMMARY_LIMIT]
    end
    if details = details.try &.strip.presence
      paragraphs << details
    end
    paragraphs.join "\n\n"
  end

  def exists?
    jail!
    storage.exists? @path
  end

  # Commits that touched the entry, newest first (see `Storage#log`).
  def history(limit : Int32 = 0) : Array(Fluence::Storage::Commit)
    jail!
    storage.log @path, limit
  end

  # Content as of commit *rev* (see `Storage#read_at`).
  def read_at(rev : String) : String
    jail!
    storage.read_at @path, rev
  end

  # Unified diff of what commit *rev* did to the entry (see `Storage#diff`).
  def diff(rev : String) : String
    jail!
    storage.diff @path, rev
  end

  # Content as of *commit* (from `#history`), read from the path the entry
  # had at that commit, so revisions from before a rename resolve.
  def read_at(commit : Fluence::Storage::Commit) : String
    storage.read_at historical_path(commit), commit.oid
  end

  # Unified diff of what *commit* (from `#history`) did to the entry, at
  # the path it had at that commit.
  def diff(commit : Fluence::Storage::Commit) : String
    storage.diff historical_path(commit), commit.oid
  end

  # The entry's path at *commit*, held to the same subtree as the current one.
  private def historical_path(commit : Fluence::Storage::Commit) : String
    jail!
    jail_check commit.path
    commit.path
  end

  # Content size in bytes; 0 if absent.
  def size : Int64
    storage.size(@path) || 0_i64
  end

  # Renames this entry's content to *new_page*'s location, committing to
  # git. Neither object is mutated; use the subclasses' `rename!` for that.
  protected def rename_to(new_page : Fluence::File, user : Fluence::User)
    jail!
    new_page.jail!
    if name == new_page.name
      raise AlreadyExists.new "Old and new name are the same, renaming not possible."
    end
    if new_page.exists?
      raise AlreadyExists.new "There is a #{kind} '#{new_page.name}' already. To use that name, delete or rename it first."
    end
    storage.rename [{@path, new_page.path}], user, commit_message("Rename #{kind} #{@name} -> #{new_page.name}")
    new_page
  end

  def self.sanitize(text : String)
    title_to_slug URI.decode(text).scrub
  end

  def self.title_to_slug(title : String) : String
    # In this order: "İ" becomes two characters, one of them not alphanumeric.
    title.downcase.gsub(/[^[:alnum:]\/]+/, "-")
  end

  # Whether *name* is what `sanitize` makes of it, i.e. whether an entry
  # under this name can be addressed by URL. Content that reaches the
  # repository by other means (a `git push`) under any other name cannot
  # be, so it is left out of listings rather than shown as unreachable.
  def self.canonical_name?(name : String) : Bool
    name.valid_encoding? && !name.empty? && !name.starts_with?('/') && !name.ends_with?('/') && title_to_slug(name) == name
  end
end

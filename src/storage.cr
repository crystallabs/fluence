require "../config/options"
require "./errors"

module Fluence
  # Storage is the interface to the wiki content. All paths are repo-relative
  # POSIX paths such as "pages/foo/bar.md" or "media/foo/file.png"; there is
  # no other state — the git repository (or the working tree backed by one)
  # is the single source of truth, so external modifications are always
  # visible without any cache or index to rebuild.
  #
  # Two implementations exist:
  #
  # - `Storage::GitRepo` operates directly on a (usually bare) git repository:
  #   reads come from HEAD via `git cat-file`/`ls-tree`, and writes create
  #   commits with the plumbing commands, without any checkout. This is the
  #   default for new installations; external contributions arrive via
  #   `git push`.
  # - `Storage::WorkTree` operates on a checked-out working tree and commits
  #   through regular `git add`/`commit`. Used automatically when the data
  #   directory is a checkout (contains `.git`); pages there may also be
  #   edited directly on the filesystem.
  abstract class Storage
    COMMITTER = {name: "Fluence Wiki", email: "fluence@localhost"}

    # One commit in the history of a file, as returned by `#log`. *path* is
    # where the file lived at that commit: `#log` follows renames, so it can
    # differ from the path the history was asked for.
    record Commit, oid : String, author : String, time : Time, subject : String, body : String, path : String do
      def short_oid : String
        oid[0, 8]
      end
    end

    # Shape of a revision accepted by `#read_at` and `#diff`: an abbreviated
    # or full commit hash. Symbolic names are deliberately rejected so a
    # revision coming from a URL can never be mistaken for a git option.
    REV = /\A[0-9a-f]{4,64}\z/

    # Format of the `git log` output parsed by `#parse_log`: each commit
    # starts with a record separator (0x1e) and its fields are separated by
    # 0x1f; `--name-only -z` then appends the file's path after a NUL.
    LOG_FORMAT = "%x1e%H%x1f%an%x1f%at%x1f%s%x1f%b"

    @@current : Storage?

    # The storage instance in use. Auto-detected from the data directory on
    # first use; specs and tools may assign their own.
    def self.current : Storage
      @@current ||= detect
    end

    def self.current=(storage : Storage?)
      @@current = storage
    end

    # Picks the storage implementation for the data directory *dir*:
    # an existing bare repository or working tree is used as-is; otherwise a
    # new bare repository is created (or a working tree, if the environment
    # variable FLUENCE_STORAGE is set to "worktree").
    def self.detect(dir : String = Fluence::OPTIONS.datadir) : Storage
      if ::File.exists?(::File.join(dir, "HEAD")) && ::Dir.exists?(::File.join(dir, "objects"))
        GitRepo.new dir
      elsif ::File.exists?(::File.join(dir, ".git")) # a file in linked worktrees and submodules
        WorkTree.new dir
      elsif ENV["FLUENCE_STORAGE"]? == "worktree"
        WorkTree.init dir
      else
        GitRepo.init dir
      end
    end

    # Runs the block with the content state pinned, so that every read in
    # it sees the same commit even if the repository changes meanwhile; the
    # block's own writes stay visible to it. Returns the block's value.
    # Storages without a commit to pin (`WorkTree` reads the filesystem)
    # simply yield.
    def snapshot(&)
      yield
    end

    # Returns the content of the file at *path*, or raises `Error404`.
    abstract def read(path : String) : String

    # Returns the contents of those of *paths* that exist.
    def read_files(paths : Array(String)) : Hash(String, String)
      ret = {} of String => String
      paths.each { |path| ret[path] = read path if exists? path }
      ret
    end

    abstract def exists?(path : String) : Bool

    # Returns the size in bytes of the file at *path*, or nil if absent.
    abstract def size(path : String) : Int64?

    # Returns all file paths under *prefix* (e.g. "pages"), repo-relative.
    abstract def list(prefix : String) : Array(String)

    # Writes *content* to *path* and commits, attributing *user* as author.
    # *check* is called with the content that is about to be replaced (nil if
    # there is none), and can raise to prevent that.
    abstract def write(path : String, content : String | IO, user : Fluence::User, message : String, check : (String? ->)? = nil)

    # Deletes the file at *path* and commits.
    def delete(path : String, user : Fluence::User, message : String)
      delete [path], user, message
    end

    # Deletes every file in *paths* in one commit.
    abstract def delete(paths : Array(String), user : Fluence::User, message : String)

    # So many paths go on one git command line, whose length is limited.
    PATHS_AT_ONCE = 500

    # Renames every `{old_path, new_path}` pair in *moves* in one commit.
    # Raises if there is something at one of the new paths already, unless it
    # is moved away itself.
    abstract def rename(moves : Array({String, String}), user : Fluence::User, message : String)

    # Renames *old_path* to *new_path* and commits.
    def rename(old_path : String, new_path : String, user : Fluence::User, message : String)
      rename [{old_path, new_path}], user, message
    end

    # Changes several files in one commit: yields each of *paths* that
    # exists with its current content, and stores what the block returns.
    # There is no commit if that is the same for all files. The block is
    # called again if the repository changes meanwhile.
    abstract def update(paths : Array(String), user : Fluence::User, message : String, &block : String, String -> String)

    # Raises unless every file in *moves* can go to its new path. The block
    # tells which of the paths it is given are files (true) or directories
    # (false).
    protected def check_moves!(moves : Array({String, String}), & : Array(String) -> Hash(String, Bool))
      old_paths = moves.map(&.[0]).to_set
      new_paths = moves.map(&.[1]).to_set
      parents = new_paths.flat_map { |path| ::Path.posix(path).parents.map(&.to_s) }.to_set
      existing = yield (new_paths | parents).reject(&.empty?).to_a
      existing.each do |path, file|
        # Directories can hold the new files, but not become one.
        next if file ? old_paths.includes?(path) : !new_paths.includes?(path)
        raise Error.new "There is a #{file ? "file" : "directory"} named #{path} already"
      end
    end

    # Returns the commits that touched *path*, newest first, following the
    # file across renames. At most *limit* commits when *limit* is positive.
    #
    # Git takes a file that is similar to another one for its copy, and goes
    # on with the history of the original, which is another page, maybe not
    # for the same readers. The history then continues with the file's own
    # earlier commits instead, if it had been deleted before.
    def log(path : String, limit : Int32 = 0) : Array(Commit)
      commits = [] of Commit
      rev = nil
      loop do
        found, copied = parse_log follow(path, limit > 0 ? limit - commits.size : 0, rev), path
        commits.concat found
        return commits if !copied || commits.size == limit
        path = found.last.path
        rev = "#{found.last.oid}^"
      end
    end

    # The output of `git log` with `#log_args`; empty if there is none.
    protected abstract def follow(path : String, limit : Int32, rev : String?) : String

    # Returns the content of *path* as of commit *rev*, or raises `Error404`
    # when the revision is unknown or did not contain the file.
    abstract def read_at(path : String, rev : String) : String

    # Returns the unified diff of what commit *rev* did to *path* (empty when
    # the commit did not touch it), or raises `Error404` for an unknown revision.
    abstract def diff(path : String, rev : String) : String

    # Returns paths under *prefix* whose content matches *query*
    # (fixed string, case-insensitive).
    abstract def search(query : String, prefix : String) : Array(String)

    # Returns a map of path => first level-1 markdown heading ("# ..." line,
    # without the marker) for files under *prefix* that have one.
    # A plain line scan: unlike `Page#title`, it does not skip code blocks.
    abstract def headings(prefix : String) : Hash(String, String)

    # The directory to hand to git commands that take a repository argument
    # (`git upload-pack <dir>`, `git receive-pack <dir>`): the bare
    # repository itself, or the root of the working tree.
    abstract def git_directory : String

    # Environment for `git grep`. Without a UTF-8 locale, as in many
    # containers, git ignores the case of ASCII letters only.
    GREP_ENV = begin
      locale = {"LC_ALL", "LC_CTYPE", "LANG"}.each.compact_map { |name| ENV[name]?.presence }.first?
      locale.to_s.matches?(/utf-?8/i) ? {} of String => String : {"LC_ALL" => "C.UTF-8"}
    end

    # `git grep` options common to `#search` and `#headings`: NUL-terminated
    # paths, no binary files, and an output format that the git
    # configuration of the host (grep.lineNumber, color.ui...) cannot change.
    GREP = ["grep", "-I", "-z", "--no-color", "--no-line-number", "--no-column"]

    # Arguments for `git log` listing the history of *path* up to *rev*
    # (default: HEAD).
    protected def log_args(path : String, limit : Int32, rev : String? = nil) : Array(String)
      args = ["log", "-z", "--follow", "--name-status", "--no-color", "--no-show-signature", "--format=#{LOG_FORMAT}"]
      args << "--max-count=#{limit}" if limit > 0
      args << rev if rev
      args + ["--", path]
    end

    # Parses `git log` output in `LOG_FORMAT` for the history of *path*, up
    # to the commit that made it as a copy of another file; the flag tells
    # whether there is one. A commit listing no file (a merge) is taken to
    # hold the file where the next newer commit did.
    protected def parse_log(output : String, path : String) : {Array(Commit), Bool}
      last_path = path
      commits = [] of Commit
      # A pushed commit's message may contain the separators itself: only a
      # record separator followed by a commit id starts a record.
      output.scrub.split(/\x1e(?=[0-9a-f]{40,64}\x1f)/, remove_empty: true).each do |record|
        fields, _, files = record.partition('\0')
        oid, author, time, subject, body = fields.split('\u001f', 5)
        # The status ("M", "R100"...), for a rename or copy the old path,
        # and the path.
        status, *paths = files.strip.strip('\0').split('\0')
        last_path = paths.last? || last_path
        commits << Commit.new oid, author, Time.unix(time.to_i64), subject, body.to_s.strip, last_path
        return {commits, true} if status.starts_with? 'C'
      end
      {commits, false}
    end

    # Arguments showing the diff commit *rev* made to *path*; a root commit
    # is compared against the empty tree, a merge against its first parent.
    protected def diff_args(path : String, rev : String) : Array(String)
      ["show", "--format=", "--no-color", "--no-ext-diff", "--no-show-signature", "--diff-merges=first-parent", rev, "--", path]
    end

    protected def check_rev!(rev : String)
      raise Error404.new "No such revision: #{rev}" unless rev.matches? REV
    end

    # Environment for git commands: pins the committer identity so no host
    # or repository git configuration is required, and sets the author to
    # the acting wiki user. Paths are always meant literally, never as
    # glob patterns.
    protected def git_env(user : Fluence::User? = nil) : Hash(String, String)
      env = {
        "GIT_COMMITTER_NAME"    => COMMITTER[:name],
        "GIT_COMMITTER_EMAIL"   => COMMITTER[:email],
        "GIT_LITERAL_PATHSPECS" => "1",
      }
      if user
        env["GIT_AUTHOR_NAME"] = user.name
        env["GIT_AUTHOR_EMAIL"] = "#{user.name}@localhost"
      end
      env
    end
  end
end

require "./users/user"
require "./storage/work_tree"
require "./storage/git_repo"

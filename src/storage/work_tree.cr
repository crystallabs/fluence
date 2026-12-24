module Fluence
  # Storage over a checked-out working tree whose history lives in `root/.git`.
  # Reads come straight from the filesystem, so pages edited directly on disk
  # are visible immediately; every write through the wiki is committed.
  class Storage::WorkTree < Storage
    getter root : String

    @lock = Mutex.new

    def initialize(root : String)
      @root = ::File.expand_path root
    end

    # Creates a new working tree repository at *root*.
    def self.init(root : String) : WorkTree
      ::Dir.mkdir_p root
      storage = new root
      storage.git! ["init", "."]
      storage
    end

    def git_directory : String
      @root
    end

    def read(path : String) : String
      raise Error404.new "No such file: #{path}" unless exists? path
      ::File.read abs(path)
    end

    def exists?(path : String) : Bool
      file = abs path
      ::File.file?(file) && inside?(file)
    end

    def size(path : String) : Int64?
      ::File.size abs(path) if exists? path
    end

    def list(prefix : String) : Array(String)
      files = [] of String
      prefix = prefix.chomp '/'
      collect prefix, files if ::Dir.exists?(abs(prefix)) && inside?(abs(prefix))
      files.sort!
    end

    # Adds the files below directory *dir* to *into*, hidden ones included,
    # without entering directories through symbolic links.
    private def collect(dir : String, into : Array(String))
      ::Dir.each_child(abs(dir)) do |name|
        next if name == ".git"
        path = "#{dir}/#{name}"
        next unless info = ::File.info?(abs(path), follow_symlinks: false)
        if info.directory?
          collect path, into
        elsif info.file? || exists?(path)
          into << path
        end
      end
    end

    def write(path : String, content : String | IO, user : Fluence::User, message : String)
      @lock.synchronize do
        file = abs(path)
        check_writable! path
        begin
          ::Dir.mkdir_p ::File.dirname(file)
          case content
          in String then ::File.write file, content
          in IO     then ::File.open(file, "w") { |io| IO.copy content, io }
          end
        rescue err : ::File::Error
          raise Error.new "Cannot write #{path}: #{reason err}"
        end
        commit [path], user, message
      end
    end

    def delete(paths : Array(String), user : Fluence::User, message : String)
      @lock.synchronize do
        paths.each { |path| raise Error404.new "No such file: #{path}" unless exists? path }
        set_aside(paths) { commit paths, user, message }
      end
    end

    def rename(moves : Array({String, String}), user : Fluence::User, message : String, overwrite : Bool = true)
      @lock.synchronize do
        moves.each { |old_path, _| raise Error404.new "No such file: #{old_path}" unless exists? old_path }
        moves.each { |_, new_path| check_writable! new_path }
        check_moves!(moves, overwrite) do |paths|
          paths.select { |path| ::File.exists? abs(path) }.to_h { |path| {path, !::Dir.exists?(abs(path))} }
        end
        replaced = moves.map(&.[1]).select { |path| exists? path }
        set_aside(moves.map(&.[0]) | replaced) do |aside|
          placed = [] of {String, String}
          begin
            moves.each do |old_path, new_path|
              ::Dir.mkdir_p ::File.dirname(abs(new_path))
              ::File.rename aside[old_path], abs(new_path)
              placed << {old_path, new_path}
            end
            commit moves.flat_map { |old_path, new_path| [old_path, new_path] }, user, message
          rescue err
            placed.each { |old_path, new_path| ::File.rename abs(new_path), aside[old_path] }
            moves.each { |_, new_path| prune_empty_dirs ::File.dirname(abs(new_path)) }
            unstage moves.map(&.[1])
            raise err
          end
        end
      end
    end

    def update(paths : Array(String), user : Fluence::User, message : String, &block : String, String -> String)
      @lock.synchronize do
        # path => content before and after
        changes = {} of String => {String, String}
        paths.each do |path|
          next unless exists? path
          content = ::File.read abs(path)
          updated = block.call path, content
          changes[path] = {content, updated} if updated != content
        end
        next if changes.empty?
        begin
          changes.each { |path, (_, updated)| ::File.write abs(path), updated }
          commit changes.keys, user, message
        rescue err
          changes.each { |path, (content, _)| ::File.write abs(path), content }
          unstage changes.keys
          raise err.is_a?(::File::Error) ? Error.new("Cannot write files: #{reason err}") : err
        end
      end
    end

    # Takes the files at *paths* out of the way for the duration of the
    # block, which gets their temporary places, and then deletes what is
    # left there. If the block raises, everything is put back, so that a
    # failed operation leaves no uncommitted changes behind.
    private def set_aside(paths : Array(String), &)
      dir = ::File.join @root, ".fluence-#{Random::Secure.hex 8}"
      aside = {} of String => String
      begin
        ::Dir.mkdir dir
        paths.each_with_index do |path, i|
          place = ::File.join dir, i.to_s
          ::File.rename abs(path), place
          aside[path] = place
        end
        paths.each { |path| prune_empty_dirs ::File.dirname(abs(path)) }
        yield aside
      rescue err
        aside.each do |path, place|
          ::Dir.mkdir_p ::File.dirname(abs(path))
          ::File.rename place, abs(path)
        end
        ::Dir.delete? dir
        unstage paths
        raise err.is_a?(::File::Error) ? Error.new("Cannot move files: #{reason err}") : err
      end
      aside.each_value { |place| ::File.delete? place }
      ::Dir.delete? dir
    end

    # Makes git forget what a failed operation has staged. If this fails too,
    # it does no harm: the wiki stages again whatever it commits.
    private def unstage(paths : Array(String))
      paths.each_slice(PATHS_AT_ONCE) { |slice| git ["reset", "--quiet", "--"] + slice }
    end

    private def reason(err : ::File::Error) : String?
      err.os_error.try(&.message) || err.message
    end

    protected def follow(path : String, limit : Int32, rev : String?) : String
      status, output = git log_args(path, limit, rev)
      status.success? ? output : ""
    end

    def read_at(path : String, rev : String) : String
      check_rev! rev
      status, output = git ["cat-file", "blob", "#{rev}:#{path}"]
      raise Error404.new "No such file: #{path} at #{rev}" unless status.success?
      output
    end

    def diff(path : String, rev : String) : String
      check_rev! rev
      status, output = git diff_args(path, rev)
      raise Error404.new "No such revision: #{rev}" unless status.success?
      output
    end

    def search(query : String, prefix : String) : Array(String)
      status, output = git GREP + ["-i", "-l", "--untracked", "--no-exclude-standard", "--fixed-strings", "-e", query, "--", prefix], env: GREP_ENV
      return [] of String unless status.success?
      output.split('\0', remove_empty: true)
    end

    def headings(prefix : String) : Hash(String, String)
      ret = {} of String => String
      # -z prints the path verbatim (non-ASCII names are not quoted), NUL-terminated.
      status, output = git GREP + ["-m1", "--untracked", "--no-exclude-standard", "--basic-regexp", "-e", "^# ", "--", prefix]
      return ret unless status.success?
      output.each_line do |line|
        path, sep, text = line.partition('\0')
        heading = text.scrub.lchop("# ").strip
        next if sep.empty? || heading.empty?
        ret[path] = heading
      end
      ret
    end

    # Runs git in the working tree; returns the status and its output.
    # Error output is included only on failure (a warning on stderr must not
    # end up in page content or paths).
    protected def git(args : Array(String), user : Fluence::User? = nil,
                      env : Hash(String, String)? = nil, input : IO = IO::Memory.new) : {Process::Status, String}
      full_env = git_env user
      full_env.merge! env if env
      output, error = IO::Memory.new, IO::Memory.new
      status = Process.run("git", args, env: full_env, chdir: @root,
        input: input, output: output, error: error)
      {status, status.success? ? output.to_s : "#{error}#{output}"}
    end

    protected def git!(args : Array(String), user : Fluence::User? = nil, input : IO = IO::Memory.new) : String
      status, output = git args, user: user, input: input
      raise Error.new "git #{args.first?} failed: #{output}" unless status.success?
      output
    end

    # Commits the current state of *paths* and nothing else, whatever other
    # uncommitted changes the checkout holds.
    private def commit(paths : Array(String), user : Fluence::User, message : String)
      # A path that is gone and was never committed (a file created directly
      # on disk, then renamed or deleted in the wiki) is unknown to git,
      # which would refuse it.
      tracked = paths.each_slice(PATHS_AT_ONCE).flat_map do |slice|
        git!(["ls-files", "-z", "--"] + slice).split('\0', remove_empty: true)
      end.to_set
      paths = paths.select { |path| tracked.includes?(path) || exists?(path) }
      return if paths.empty?
      # Forced, as a .gitignore must not stop the wiki from saving.
      paths.each_slice(PATHS_AT_ONCE) { |slice| git! ["add", "--force", "--"] + slice }
      # A no-op edit leaves nothing to commit; that is not an error.
      return if paths.each_slice(PATHS_AT_ONCE).all? { |slice| git!(["status", "--porcelain", "--"] + slice).empty? }
      file = ::File.tempfile "fluence-message", &.print(message)
      begin
        git! ["commit", "--no-gpg-sign", "-F", file.path, "--pathspec-from-file=-", "--pathspec-file-nul"],
          user: user, input: IO::Memory.new(paths.join('\0'))
      ensure
        file.delete
      end
    end

    # Removes now-empty directories left behind under the data root.
    private def prune_empty_dirs(dir : String)
      while dir.starts_with?(@root) && dir != @root && ::Dir.exists?(dir) && ::Dir.empty?(dir)
        ::Dir.delete dir
        dir = ::File.dirname dir
      end
    end

    # Whether *file*, which must exist, really lives in the checkout. A
    # pushed commit can contain symbolic links, and following one out of
    # the checkout (or into .git) would expose or overwrite files of the
    # host, such as meta/users.
    private def inside?(file : String) : Bool
      root = ::File.realpath @root
      real = ::File.realpath file
      return true if real == root
      real.starts_with?("#{root}/") && real != "#{root}/.git" && !real.starts_with?("#{root}/.git/")
    rescue ::File::Error
      false
    end

    # Raises `Error403` if writing *path* would follow a symbolic link out
    # of the checkout (see `#inside?`).
    private def check_writable!(path : String)
      existing = abs path
      until ::File.exists?(existing) || ::File.symlink?(existing)
        existing = ::File.dirname existing
      end
      raise Error403.new "Out of the wiki directory: #{path}" unless inside? existing
    end

    private def abs(path : String) : String
      ::File.join @root, path
    end
  end
end

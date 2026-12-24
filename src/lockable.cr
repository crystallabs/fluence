# Lockable is an abstract class that provides a function `#transaction!` that
# allows the class to execute some code that requires to do not conflict with
# other operations. It is usually linked with an IO (a file).
require "yaml"

abstract class Lockable
  abstract def load!
  abstract def save!

  @[YAML::Field(ignore: true)]
  @lock : Mutex = Mutex.new

  # Executes some operation on the object under the lock, then saves it.
  # The content is always reloaded first, so edits made to the file by hand
  # are never overwritten by the in-memory copy. When the block or saving
  # fails, the file is as it was, and is loaded again, so that nothing is
  # left of the operation in memory either.
  #
  # ```
  # someLockableObject.transaction! { |obj| obj.update_operation(...) }
  # ```
  def transaction!(&)
    @lock.synchronize do
      load!
      begin
        yield self
        save!
      rescue err
        load!
        raise err
      end
    end
    self
  end

  # Replaces the content of the file at *path* in one step: a crash or a
  # full disk in the middle of it leaves the old content in place, instead
  # of a truncated file that would load as empty. The permissions are
  # *perm*, else those the file has. A symbolic link is written through.
  protected def write_file(path : String, content : String, perm : Int32? = nil)
    path = File.realpath path if File.exists? path
    perm ||= File.info?(path).try(&.permissions.value.to_i32) || 0o644
    temp = "#{path}.tmp"
    File.open(temp, "w", perm: 0o600) do |file|
      file.print content
      file.fsync
    end
    File.chmod temp, perm
    File.rename temp, path
  end
end

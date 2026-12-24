require "digest/sha1"
require "./spec_helper"

# Simulates a concurrent `git push`: for the first *stale_reads* calls,
# `head` reports a stale commit, so the final compare-and-swap in commit
# loses against the repository's real HEAD.
private class StaleHeadRepo < Fluence::Storage::GitRepo
  property stale : String?
  property stale_reads = 0

  private def head : String?
    if (stale = @stale) && @stale_reads > 0
      @stale_reads -= 1
      return stale
    end
    super
  end
end

private def rev_parse_head(repo : String) : String
  output = IO::Memory.new
  Process.run("git", ["rev-parse", "HEAD"], env: {"GIT_DIR" => repo}, output: output)
  output.to_s.strip
end

describe Fluence::Storage do
  it "performs the full content lifecycle on each backend" do
    with_each_storage do |storage, _|
      storage.exists?("pages/home.md").should be_false
      storage.list("pages").should be_empty
      storage.size("pages/home.md").should be_nil

      storage.write "pages/home.md", "# Home\nBody text.", SPEC_USER, "create home"
      storage.exists?("pages/home.md").should be_true
      storage.read("pages/home.md").should eq "# Home\nBody text."
      storage.size("pages/home.md").should eq "# Home\nBody text.".bytesize
      storage.list("pages").should eq ["pages/home.md"]

      storage.write "pages/dir/sub.md", "# Sub\n", SPEC_USER, "create sub"
      storage.list("pages").should eq ["pages/dir/sub.md", "pages/home.md"]

      storage.headings("pages").should eq({
        "pages/home.md"    => "Home",
        "pages/dir/sub.md" => "Sub",
      })

      storage.search("body", "pages").should eq ["pages/home.md"]
      storage.search("nosuchtoken", "pages").should be_empty

      storage.rename "pages/home.md", "pages/start.md", SPEC_USER, "rename home"
      storage.exists?("pages/home.md").should be_false
      storage.read("pages/start.md").should eq "# Home\nBody text."

      storage.delete "pages/dir/sub.md", SPEC_USER, "delete sub"
      storage.exists?("pages/dir/sub.md").should be_false
      storage.list("pages").should eq ["pages/start.md"]

      expect_raises(Fluence::Error404) { storage.read "pages/none.md" }
    end
  end

  it "records commits attributed to the acting user" do
    with_each_storage do |storage, _|
      storage.write "pages/a.md", "# A\n", SPEC_USER, "create a"
      storage.write "pages/a.md", "# A, edited\n", SPEC_USER, "update a"
      log = git_log(storage)
      log.should contain "create a"
      log.should contain "update a"
      log.should contain "spec <spec@localhost>"
    end
  end

  it "stores binary content byte-for-byte" do
    with_each_storage do |storage, _|
      bytes = Bytes.new(256, &.to_u8)
      storage.write "media/p/file.bin", IO::Memory.new(bytes), SPEC_USER, "upload file.bin"
      storage.read("media/p/file.bin").to_slice.should eq bytes
      storage.size("media/p/file.bin").should eq 256
    end
  end

  it "does not create a commit for a no-op write" do
    with_each_storage do |storage, _|
      storage.write "pages/a.md", "same\n", SPEC_USER, "create a"
      storage.write "pages/a.md", "same\n", SPEC_USER, "identical write"
      git_log(storage).lines.size.should eq 1
    end
  end

  it "retries once when HEAD moves concurrently, and raises Error409 when it keeps moving" do
    dir = File.tempname("fluence-spec-cas")
    begin
      Fluence::Storage::GitRepo.init(dir)
      storage = StaleHeadRepo.new(dir)
      storage.write "pages/a.md", "# A\n", SPEC_USER, "create a"
      stale = rev_parse_head(storage.repo)

      # An external push lands after the wiki last saw HEAD...
      Fluence::Storage::GitRepo.new(dir).write "pages/b.md", "# B\n", SPEC_USER, "external push"

      # ...so the first commit attempt CAS-fails; the retry succeeds and
      # neither the pushed change nor the wiki write is lost.
      storage.stale = stale
      storage.stale_reads = 1
      storage.write "pages/c.md", "# C\n", SPEC_USER, "create c"
      storage.stale_reads.should eq 0
      storage.read("pages/b.md").should eq "# B\n"
      storage.read("pages/c.md").should eq "# C\n"

      # If HEAD is stale on the retry too, the conflict surfaces as Error409.
      storage.stale = stale
      storage.stale_reads = 99
      expect_raises(Fluence::Error409) do
        storage.write "pages/d.md", "# D\n", SPEC_USER, "create d"
      end
    ensure
      FileUtils.rm_rf dir
    end
  end
end

describe Fluence::Storage do
  it "reports history, past content, and diffs on each backend" do
    with_each_storage do |storage, _|
      storage.log("pages/h.md").should be_empty
      storage.write "pages/h.md", "# H\nfirst\n", SPEC_USER, "Create page h\n\nInitial text"
      storage.write "pages/h.md", "# H\nsecond\n", SPEC_USER, "Update page h"
      storage.rename "pages/h.md", "pages/moved.md", SPEC_USER, "Rename page h -> moved"

      log = storage.log("pages/moved.md")
      log.map(&.subject).should eq ["Rename page h -> moved", "Update page h", "Create page h"]
      log[2].body.should eq "Initial text"
      log[1].body.should eq ""
      log.each do |commit|
        commit.author.should eq "spec"
        commit.oid.size.should eq 40
        commit.short_oid.should eq commit.oid[0, 8]
        (Time.utc - commit.time).should be < 1.minute
      end
      storage.log("pages/moved.md", 2).map(&.subject).should eq ["Rename page h -> moved", "Update page h"]

      storage.read_at("pages/h.md", log[2].oid).should eq "# H\nfirst\n"
      storage.read_at("pages/h.md", log[1].short_oid).should eq "# H\nsecond\n"
      storage.read_at("pages/moved.md", log[0].oid).should eq "# H\nsecond\n"
      expect_raises(Fluence::Error404) { storage.read_at "pages/moved.md", log[1].oid }
      expect_raises(Fluence::Error404) { storage.read_at "pages/h.md", "HEAD" }

      diff = storage.diff("pages/h.md", log[1].oid)
      diff.should contain "-first"
      diff.should contain "+second"
      storage.diff("pages/h.md", log[2].oid).should contain "+first"
      storage.diff("pages/moved.md", log[1].oid).should eq ""
      expect_raises(Fluence::Error404) { storage.diff "pages/h.md", "--output=x" }
    end
  end

  it "renames several paths in one commit" do
    with_each_storage do |storage, _|
      storage.write "pages/p.md", "# P\n", SPEC_USER, "Create page p"
      storage.write "media/p/a.png", "A", SPEC_USER, "Upload media p/a.png"
      storage.write "media/p/sub/b.txt", "B", SPEC_USER, "Upload media p/sub/b.txt"

      storage.rename [{"pages/p.md", "pages/q.md"}, {"media/p/a.png", "media/q/a.png"},
                      {"media/p/sub/b.txt", "media/q/sub/b.txt"}], SPEC_USER, "Rename page p -> q"

      storage.list("pages").should eq ["pages/q.md"]
      storage.list("media").should eq ["media/q/a.png", "media/q/sub/b.txt"]
      storage.read("media/q/sub/b.txt").should eq "B"
      git_log(storage).lines.size.should eq 4
      storage.log("media/q/a.png").map(&.subject).should eq ["Rename page p -> q", "Upload media p/a.png"]
    end
  end
end

describe Fluence::Storage do
  it "reports the path a file had at each commit" do
    with_each_storage do |storage, _|
      storage.write "pages/h.md", "# H\nfirst\n", SPEC_USER, "Create page h"
      storage.rename "pages/h.md", "pages/moved.md", SPEC_USER, "Rename page h -> moved"

      log = storage.log("pages/moved.md")
      log.map(&.path).should eq ["pages/moved.md", "pages/h.md"]
      storage.read_at(log[1].path, log[1].oid).should eq "# H\nfirst\n"
    end
  end

  it "finds headings of files with non-ASCII names" do
    with_each_storage do |storage, _|
      storage.write "pages/straße-日本.md", "# Unicode Title\n", SPEC_USER, "create"
      storage.headings("pages").should eq({"pages/straße-日本.md" => "Unicode Title"})
    end
  end

  it "raises Error404 when renaming or deleting a missing path" do
    with_each_storage do |storage, _|
      expect_raises(Fluence::Error404) { storage.rename "pages/nope.md", "pages/x.md", SPEC_USER, "m" }
      expect_raises(Fluence::Error404) { storage.delete "pages/nope.md", SPEC_USER, "m" }
    end
  end
end

# Runs git plumbing *args* against the bare repository *repo* (with index
# file *index*), returning the stripped output.
private def plumbing(repo : String, index : String, args : Array(String), input : String? = nil) : String
  env = {"GIT_DIR" => repo, "GIT_INDEX_FILE" => index,
         "GIT_AUTHOR_NAME" => "ext", "GIT_AUTHOR_EMAIL" => "ext@localhost",
         "GIT_COMMITTER_NAME" => "ext", "GIT_COMMITTER_EMAIL" => "ext@localhost"}
  output = IO::Memory.new
  status = Process.run("git", args, env: env, output: output, error: Process::Redirect::Inherit,
    input: IO::Memory.new(input || ""))
  raise "git #{args.first} failed" unless status.success?
  output.to_s.strip
end

# Commits *content* at *path* straight into the bare repository *repo* with
# git plumbing, bypassing Fluence like a `git push` would.
private def external_commit(repo : String, path : String, content : String)
  index = File.tempname("fluence-spec-index")
  begin
    blob = plumbing repo, index, ["hash-object", "-w", "--stdin"], content
    plumbing repo, index, ["read-tree", "HEAD"]
    plumbing repo, index, ["update-index", "--add", "--cacheinfo", "100644,#{blob},#{path}"]
    tree = plumbing repo, index, ["write-tree"]
    commit = plumbing repo, index, ["commit-tree", tree, "-p", "HEAD", "-m", "external"]
    plumbing repo, index, ["update-ref", "HEAD", commit]
  ensure
    File.delete? index
  end
end

describe "Fluence::Storage#snapshot" do
  it "returns the block's value on each backend" do
    with_each_storage do |storage, _|
      storage.snapshot { 42 }.should eq 42
    end
  end

  it "keeps reads on the pinned commit while the repository moves on" do
    with_each_storage do |storage, _|
      next unless storage.is_a? Fluence::Storage::GitRepo
      storage.write "pages/a.md", "# Old\n", SPEC_USER, "create a"

      storage.snapshot do
        external_commit storage.repo, "pages/a.md", "# New\nfresh\n"
        external_commit storage.repo, "pages/b.md", "# B\n"

        storage.read("pages/a.md").should eq "# Old\n"
        storage.size("pages/a.md").should eq "# Old\n".bytesize
        storage.exists?("pages/b.md").should be_false
        storage.list("pages").should eq ["pages/a.md"]
        storage.headings("pages").should eq({"pages/a.md" => "Old"})
        storage.search("fresh", "pages").should be_empty
        storage.log("pages/a.md").map(&.subject).should eq ["create a"]

        # Another fiber (another request) is not pinned.
        channel = Channel(String).new
        spawn { channel.send storage.read("pages/a.md") }
        channel.receive.should eq "# New\nfresh\n"

        # A nested snapshot keeps the outer pin.
        storage.snapshot { storage.read("pages/a.md") }.should eq "# Old\n"
        storage.read("pages/a.md").should eq "# Old\n"
      end

      # Outside, and in a later snapshot, reads see the new HEAD.
      storage.read("pages/a.md").should eq "# New\nfresh\n"
      storage.snapshot { storage.list("pages") }.should eq ["pages/a.md", "pages/b.md"]
    end
  end

  it "sees its own writes, built on the live HEAD" do
    with_each_storage do |storage, _|
      next unless storage.is_a? Fluence::Storage::GitRepo
      storage.snapshot do
        # Pinned while HEAD is still unborn.
        storage.exists?("pages/a.md").should be_false
        storage.list("pages").should be_empty
        storage.write "pages/a.md", "# A\n", SPEC_USER, "create a"
        storage.read("pages/a.md").should eq "# A\n"

        external_commit storage.repo, "pages/b.md", "# B\n"
        storage.exists?("pages/b.md").should be_false
        storage.write "pages/c.md", "# C\n", SPEC_USER, "create c"
        # The write builds on, and so reveals, the external commit.
        storage.list("pages").should eq ["pages/a.md", "pages/b.md", "pages/c.md"]

        external_commit storage.repo, "pages/d.md", "# D\n"
        storage.delete "pages/b.md", SPEC_USER, "delete b"
        storage.list("pages").should eq ["pages/a.md", "pages/c.md", "pages/d.md"]
      end
      storage.read("pages/c.md").should eq "# C\n"
      git_log(storage).lines.size.should eq 5
    end
  end

  it "lets a request see its own write, as Save and continue does" do
    with_each_storage do |storage, _|
      next unless storage.is_a? Fluence::Storage::GitRepo
      client = SpecClient.login "editor", "sekrit123"
      headers = HTTP::Headers{"Content-Type" => "application/x-www-form-urlencoded", "Accept" => "application/json"}
      response = client.post "/pages/snap", headers, URI::Params.encode({"body" => "# Snap Title\n"})
      # The title is read back inside the request's snapshot, which was
      # pinned before the page existed.
      JSON.parse(response.body)["title"].should eq "Snap Title"
    end
  end
end

# A fresh working-tree storage with its root directory.
private def with_worktree(&)
  root = File.tempname("fluence-spec-worktree")
  begin
    yield Fluence::Storage::WorkTree.init(root), root
  ensure
    FileUtils.rm_rf root
  end
end

describe Fluence::Storage do
  it "keeps what git prints on stderr out of the results" do
    with_each_storage do |storage, _|
      storage.write "pages/a.md", "# A\n", SPEC_USER, "create a"
      ENV["GIT_TRACE"] = "1" # makes every git command write to stderr
      begin
        storage.search("A", "pages").should eq ["pages/a.md"]
        storage.write "pages/b.md", "# B\n", SPEC_USER, "create b"
        storage.read("pages/b.md").should eq "# B\n"
      ensure
        ENV.delete "GIT_TRACE"
      end
    end
  end
end

describe Fluence::Storage::WorkTree do
  it "accepts a no-op write while other files have uncommitted changes" do
    with_worktree do |storage, root|
      storage.write "pages/a.md", "a\n", SPEC_USER, "create a"
      storage.write "pages/b.md", "b\n", SPEC_USER, "create b"
      File.write File.join(root, "pages/b.md"), "edited on disk\n"

      storage.write "pages/a.md", "a\n", SPEC_USER, "identical write"
      git_log(storage).lines.size.should eq 2
    end
  end

  it "renames and deletes files that were created on disk and never committed" do
    with_worktree do |storage, root|
      Dir.mkdir_p File.join(root, "pages")
      File.write File.join(root, "pages/a.md"), "# A\n"
      File.write File.join(root, "pages/b.md"), "# B\n"

      storage.rename "pages/a.md", "pages/c.md", SPEC_USER, "rename a"
      storage.delete "pages/b.md", SPEC_USER, "delete b"
      storage.list("pages").should eq ["pages/c.md"]
      storage.log("pages/c.md").map(&.subject).should eq ["rename a"]
    end
  end
end

describe Fluence::Storage do
  it "does not depend on the git configuration of the host" do
    config = File.tempname("fluence-spec-gitconfig")
    File.write config, "[grep]\nlineNumber = true\ncolumn = true\npatternType = fixed\n[color]\nui = always\n[diff]\nexternal = false\n"
    ENV["GIT_CONFIG_GLOBAL"] = config
    begin
      with_each_storage do |storage, _|
        storage.write "pages/a.md", "# Title\n", SPEC_USER, "create a"
        storage.headings("pages").should eq({"pages/a.md" => "Title"})
        storage.search("title", "pages").should eq ["pages/a.md"]
        commit = storage.log("pages/a.md")[0]
        commit.path.should eq "pages/a.md"
        storage.diff("pages/a.md", commit.oid).lines.should contain "+# Title"
      end
    ensure
      ENV.delete "GIT_CONFIG_GLOBAL"
      File.delete? config
    end
  end
end

describe Fluence::Storage do
  it "does not take a directory for a file" do
    with_each_storage do |storage, _|
      storage.write "media/p/a.txt", "A", SPEC_USER, "upload"
      storage.exists?("media/p").should be_false
      storage.size("media/p").should be_nil
      expect_raises(Fluence::Error404) { storage.read "media/p" }
      expect_raises(Fluence::Error404) { storage.delete "media/p", SPEC_USER, "m" }
      expect_raises(Fluence::Error404) { storage.rename "media/p", "media/q", SPEC_USER, "m" }
      storage.list("media").should eq ["media/p/a.txt"]
    end
  end
end

describe Fluence::Storage::WorkTree do
  it "does not follow symbolic links out of the checkout" do
    with_worktree do |storage, root|
      outside = File.tempname("fluence-spec-outside")
      Dir.mkdir_p outside
      begin
        File.write File.join(outside, "secret.md"), "secret"
        storage.write "pages/a.md", "a", SPEC_USER, "create a"
        File.symlink File.join(outside, "secret.md"), File.join(root, "pages/file.md")
        File.symlink outside, File.join(root, "pages/dir")
        File.symlink File.join(root, ".git/config"), File.join(root, "pages/git.md")
        File.symlink "a.md", File.join(root, "pages/alias.md")

        {"pages/file.md", "pages/dir/secret.md", "pages/git.md"}.each do |path|
          storage.exists?(path).should be_false
          expect_raises(Fluence::Error404) { storage.read path }
          expect_raises(Fluence::Error403) { storage.write path, "x", SPEC_USER, "m" }
        end
        expect_raises(Fluence::Error403) { storage.write "pages/dir/new/b.md", "x", SPEC_USER, "m" }
        expect_raises(Fluence::Error403) { storage.rename "pages/a.md", "pages/dir/a.md", SPEC_USER, "m" }
        File.read(File.join(outside, "secret.md")).should eq "secret"
        Dir.children(outside).should eq ["secret.md"]

        storage.read("pages/alias.md").should eq "a"
        storage.list("pages").should eq ["pages/a.md", "pages/alias.md"]
      ensure
        FileUtils.rm_rf outside
      end
    end
  end
end

describe Fluence::Storage do
  it "reads the history of commits whose message contains control characters" do
    with_each_storage do |storage, _|
      storage.write "pages/a.md", "a", SPEC_USER, "one\n\nx\u001ey\u001fz"
      storage.write "pages/a.md", "b", SPEC_USER, "two"
      log = storage.log "pages/a.md"
      log.map(&.subject).should eq ["two", "one"]
      log.map(&.path).should eq ["pages/a.md", "pages/a.md"]

      Fluence::Page.new("a").update! SPEC_USER, "c", "sum\u0000\u001emary\r\nmore"
      storage.log("pages/a.md")[0].body.should eq "summary\nmore"
    end
  end
end

describe Fluence::Storage::WorkTree do
  it "lists hidden files, in a root whose name looks like a pattern" do
    base = File.tempname("fluence-spec-[x]*")
    begin
      storage = Fluence::Storage::WorkTree.init base
      storage.write "media/p/.hidden", "h", SPEC_USER, "m"
      storage.write "media/p/a.txt", "a", SPEC_USER, "m"
      storage.list("media").should eq ["media/p/.hidden", "media/p/a.txt"]
      storage.list("media/p/").should eq ["media/p/.hidden", "media/p/a.txt"]
    ensure
      FileUtils.rm_rf base
    end
  end

  it "saves files that a .gitignore covers, and reports impossible paths" do
    with_worktree do |storage, root|
      File.write File.join(root, ".gitignore"), "*.pdf\n"
      storage.write "media/p/a.pdf", "a", SPEC_USER, "upload a"
      git_log(storage).should contain "upload a"
      expect_raises(Fluence::Error, /Cannot write/) { storage.write "media/p/a.pdf/b.txt", "b", SPEC_USER, "m" }
    end
  end
end

describe Fluence::File do
  it "refuses names git reserves" do
    {".git/config", "p/.GIT/hooks/x"}.each do |name|
      expect_raises(Fluence::Error403) { Fluence::Media.new name }
    end
    Fluence::Media.new("p/.gitignore").name.should eq "p/.gitignore"
  end
end

describe Fluence::Storage do
  it "reads several files at once" do
    with_each_storage do |storage, _|
      storage.read_files(["pages/a.md"]).should be_empty
      contents = {"pages/a.md" => "a\n", "pages/b.md" => "", "pages/ü.md" => "x\u0000é", "media/c.bin" => "no newline"}
      contents.each { |path, content| storage.write path, content, SPEC_USER, "m" }
      storage.read_files(contents.keys + ["pages/none.md", "pages"]).should eq contents
    end
  end
end

describe Fluence::Storage::GitRepo do
  it "packs the objects of many edits" do
    dir = File.tempname("fluence-spec-gc")
    begin
      storage = Fluence::Storage::GitRepo.init dir
      {"gc.auto" => "1", "gc.autoDetach" => "false"}.each do |key, value|
        Process.run("git", ["--git-dir", dir, "config", key, value]).success?.should be_true
      end
      packs = -> { Dir.children(File.join(dir, "objects/pack")).count(&.ends_with?(".pack")) }

      # Git estimates the number of loose objects from those whose id
      # starts with 17, so a few such blobs pass for many.
      contents = (0..).each.map(&.to_s).select { |text| Digest::SHA1.hexdigest("blob #{text.bytesize}\0#{text}").starts_with? "17" }
      contents.first(3).each { |text| storage.write "pages/a.md", text, SPEC_USER, "m" }
      packs.call.should eq 0

      storage.maintenance_interval = 0.seconds
      storage.write "pages/a.md", "last", SPEC_USER, "m"
      storage.maintenance_interval = 1.hour
      100.times { packs.call > 0 ? break : sleep(50.milliseconds) }
      packs.call.should eq 1
      storage.read("pages/a.md").should eq "last"
      storage.log("pages/a.md").size.should eq 4
    ensure
      FileUtils.rm_rf dir
    end
  end
end

describe "the history of a page similar to another one" do
  it "does not continue into the other one's" do
    with_each_storage do |_, _|
      subjects = ->(name : String) { Fluence::Page.new(name).history.map(&.subject) }
      text = "# Plan\n\nIn spring.\nThe team is large.\nThe budget is 100.\n"
      Fluence::Page.new("copy").update! SPEC_USER, "first"
      Fluence::Page.new("copy").delete SPEC_USER
      Fluence::Page.new("original").update! SPEC_USER, text + "Password: hunter2\n"
      Fluence::Page.new("copy").update! SPEC_USER, text
      subjects.call("copy").should eq ["Create page copy", "Delete page copy", "Create page copy"]

      Fluence::Page.new("copy").rename! SPEC_USER, "moved"
      history = Fluence::Page.new("moved").history
      history.map(&.path).should eq %w[pages/moved.md pages/copy.md pages/copy.md pages/copy.md]
      Fluence::Page.new("moved").history(2).should eq history.first(2)
      Fluence::Page.new("moved").history(3).should eq history.first(3)

      # A copy in the first commit of the history has nothing before it.
      subjects.call("original").should eq ["Create page original"]
    end
  end
end

describe "a pushed file whose name is not UTF-8" do
  it "is ignored" do
    dir = File.tempname("fluence-spec-names")
    storage = Fluence::Storage::GitRepo.init dir
    Fluence::Storage.current = storage
    begin
      git = ->(args : Array(String), input : String) do
        output = IO::Memory.new
        env = {"GIT_DIR" => dir, "GIT_INDEX_FILE" => File.join(dir, "spec-index"), "GIT_AUTHOR_NAME" => "x", "GIT_AUTHOR_EMAIL" => "x",
               "GIT_COMMITTER_NAME" => "x", "GIT_COMMITTER_EMAIL" => "x"}
        Process.run("git", args, env: env, input: IO::Memory.new(input), output: output).success?.should be_true
        output.to_s.strip
      end
      blob = git.call(%w[hash-object -w --stdin], "# Coffee")
      names = ["pages/a.md", "pages/caf\xE9.md", "media/a/caf\xE9.png", "media/a/ok.png"]
      git.call(%w[update-index -z --index-info], names.join { |name| "100644 #{blob}\t#{name}\0" })
      git.call(["update-ref", "HEAD", git.call(["commit-tree", git.call(%w[write-tree], ""), "-m", "x"], "")], "")

      Fluence::PAGES.names.should eq %w[a]
      Fluence::MEDIA.names.should eq %w[a/ok.png]
      client = SpecClient.login "editor", "sekrit123"
      %w[/pages/a /sitemap /pages/search?q=coffee].each { |url| client.get(url).status_code.should eq 200 }
      client.post "/pages/a", {"delete" => "delete", "input-page-name" => "a"}
      storage.list("pages").should eq ["pages/caf\xE9.md"]
      storage.list("media").should be_empty
    ensure
      Fluence::Storage.current = nil
      FileUtils.rm_rf dir
    end
  end
end

describe "content search" do
  it "ignores the case of all letters" do
    with_each_storage do |_, _|
      Fluence::Page.new("tea").update! SPEC_USER, "# Tea\n\nČaj i Šećer\n"
      Fluence::PAGES.search("čAJ I šEĆER").should eq %w[tea]
    end
  end
end

describe "files covered by a .gitignore" do
  it "are found and have titles in a working tree too" do
    with_each_storage do |storage, _|
      storage.write ".gitignore", "build/\n", SPEC_USER, "m"
      Fluence::Page.new("build/howto").update! SPEC_USER, "# How To\n\nneedle\n"
      Fluence::PAGES.search("needle").should eq %w[build/howto]
      Fluence::PAGES.titles["build/howto"].should eq "How To"
    end
  end
end

describe "detecting the storage" do
  it "recognizes a linked worktree" do
    dir = File.tempname("fluence-spec-linked")
    begin
      main = Fluence::Storage::WorkTree.init File.join(dir, "main")
      main.write "pages/a.md", "a", SPEC_USER, "m"
      linked = File.join(dir, "linked")
      Process.run("git", ["worktree", "add", "-q", linked], chdir: main.root).success?.should be_true
      storage = Fluence::Storage.detect linked
      storage.should be_a Fluence::Storage::WorkTree
      storage.write "pages/b.md", "b", SPEC_USER, "m"
      storage.list("pages").should eq %w[pages/a.md pages/b.md]
      storage.log("pages/b.md").size.should eq 1
    ensure
      FileUtils.rm_rf dir
    end
  end
end

describe "a repository with SHA-256 object ids" do
  it "is supported" do
    ENV["GIT_DEFAULT_HASH"] = "sha256"
    begin
      with_each_storage do |storage, _|
        storage.write "pages/a.md", "one", SPEC_USER, "m"
        storage.write "pages/a.md", "two", SPEC_USER, "m"
        storage.rename "pages/a.md", "pages/b.md", SPEC_USER, "m"
        log = storage.log "pages/b.md"
        log.map(&.oid.size).should eq [64, 64, 64]
        storage.read_at("pages/a.md", log.last.oid).should eq "one"
        storage.diff("pages/a.md", log[1].oid).should contain "+two"
        storage.delete "pages/b.md", SPEC_USER, "m"
        storage.list("pages").should be_empty
      end
    ensure
      ENV.delete "GIT_DEFAULT_HASH"
    end
  end
end

describe Fluence::Storage do
  it "does not replace files or directories on rename" do
    with_each_storage do |storage, _|
      {"media/a", "media/b", "media/dir/c"}.each { |path| storage.write path, path, SPEC_USER, "Add" }
      expect_raises(Fluence::Error, "a file named media/b already") { storage.rename "media/a", "media/b", SPEC_USER, "Rename" }
      expect_raises(Fluence::Error, "a directory named media/dir already") { storage.rename "media/a", "media/dir", SPEC_USER, "Rename" }
      expect_raises(Fluence::Error, "a file named media/b already") { storage.rename "media/a", "media/b/a", SPEC_USER, "Rename" }
      storage.list("media").should eq %w[media/a media/b media/dir/c]

      storage.rename [{"media/a", "media/b"}, {"media/b", "media/a"}], SPEC_USER, "Swap"
      storage.read("media/a").should eq "media/b"
      storage.read("media/b").should eq "media/a"
    end
  end

  it "updates files in one commit, if there is anything to update" do
    with_each_storage do |storage, _|
      3.times { |i| storage.write "pages/#{i}.md", "old #{i}\r\n", SPEC_USER, "Add" }
      storage.update(%w[pages/0.md pages/1.md pages/2.md pages/none.md], SPEC_USER, "Update") do |path, content|
        path == "pages/1.md" ? content : content.sub("old", "new")
      end
      (0..2).map { |i| storage.read "pages/#{i}.md" }.should eq ["new 0\r\n", "old 1\r\n", "new 2\r\n"]
      storage.update(["pages/0.md"], SPEC_USER, "Nothing") { |_, content| content }
      git_log(storage).lines.size.should eq 4
    end
  end

  it "handles more paths than fit on a command line, and long messages" do
    with_each_storage do |storage, _|
      name = "x" * 200
      paths = (0...1200).map { |i| "media/#{name}/#{name}/#{i}" }
      if storage.is_a? Fluence::Storage::GitRepo
        import = "commit #{File.read(File.join(storage.repo, "HEAD")).lchop("ref: ")}committer a <a@a> 0 +0000\ndata 0\n" +
                 paths.join { |path| "M 100644 inline #{path}\ndata 1\nx\n" }
        Process.run("git", ["--git-dir", storage.repo, "fast-import", "--quiet"], input: IO::Memory.new(import)).success?.should be_true
      elsif storage.is_a? Fluence::Storage::WorkTree
        Dir.mkdir_p File.dirname(File.join(storage.root, paths[0]))
        paths.each { |path| File.write File.join(storage.root, path), "x" }
      end
      storage.rename paths.map { |path| {path, path.sub("media/", "media/y")} }, SPEC_USER, "Rename\n\n#{paths.join '\n'}"
      storage.list("media").size.should eq 1200
      storage.list("media/y#{name}").size.should eq 1200
      storage.update(storage.list("media"), SPEC_USER, "Update") { |_, content| "#{content}!" }
      storage.delete storage.list("media"), SPEC_USER, "Delete"
      storage.list("media").should be_empty
    end
  end

  it "leaves a working tree as it was when git refuses to commit" do
    with_each_storage do |storage, _|
      next unless storage.is_a? Fluence::Storage::WorkTree
      {"media/d/a", "media/d/b", "media/c"}.each { |path| storage.write path, path, SPEC_USER, "Add" }
      File.write File.join(storage.root, ".git/hooks/pre-commit"), "#!/bin/sh\necho refused >&2; exit 1\n", perm: 0o755

      expect_raises(Fluence::Error, "refused") { storage.delete ["media/d/a", "media/c"], SPEC_USER, "Delete" }
      expect_raises(Fluence::Error, "refused") { storage.rename [{"media/d/a", "media/d/b"}, {"media/d/b", "media/e/b"}], SPEC_USER, "Rename" }
      expect_raises(Fluence::Error, "refused") { storage.update(["media/c"], SPEC_USER, "Update") { "new" } }

      storage.list("media").should eq %w[media/c media/d/a media/d/b]
      storage.list("media").each { |path| storage.read(path).should eq path }
      status = IO::Memory.new
      Process.run "git", ["status", "--porcelain"], chdir: storage.root, output: status
      status.to_s.should be_empty
      Dir.children(storage.root).sort.should eq %w[.git media]
    end
  end
end

describe Fluence::Storage do
  it "checks a write against the content it is about to replace" do
    with_each_storage do |storage, _|
      seen = [] of String?
      check = ->(current : String?) { seen << current; nil }
      storage.write "pages/a.md", "1", SPEC_USER, "Add", check
      storage.snapshot do
        storage.read("pages/a.md").should eq "1"
        done = Channel(Nil).new
        spawn { storage.write "pages/a.md", "2", SPEC_USER, "Meanwhile"; done.send nil }
        done.receive
        storage.write "pages/a.md", "3", SPEC_USER, "Update", check
        expect_raises(Fluence::EditConflict) do
          storage.write "pages/a.md", "4", SPEC_USER, "Update", ->(current : String?) { raise Fluence::EditConflict.new if current == "3" }
        end
      end
      seen.should eq [nil, "2"]
      storage.read("pages/a.md").should eq "3"
      git_log(storage).lines.size.should eq 3
    end
  end
end

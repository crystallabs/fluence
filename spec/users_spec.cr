require "./spec_helper"

describe Fluence::Users do
  it "adds, finds, updates, and deletes users" do
    users = Fluence::Users.new File.tempname("fluence-spec-users")
    users.add Fluence::User.new("alice", "pw", %w[user])
    users["alice"].groups.should eq %w[user]
    expect_raises(Fluence::Users::AlreadyExists) { users.add Fluence::User.new("alice", "pw") }

    users.update "alice", Fluence::User.new("alice", "pw", %w[user admin])
    users["alice"].groups.should eq %w[user admin]

    users.update "alice", Fluence::User.new("alicia", "pw", %w[user])
    users["alice"]?.should be_nil
    users["alicia"].groups.should eq %w[user]
    expect_raises(Fluence::Users::NotExists) { users.update "nobody", Fluence::User.new("x", "pw") }

    users.delete "alicia"
    users["alicia"]?.should be_nil
    expect_raises(Fluence::Users::NotExists) { users.delete "alicia" }
  end

  it "loads an empty file as no users and refuses a malformed one" do
    file = File.tempname("fluence-spec-users")
    users = Fluence::Users.new file
    users.load!.list.should be_empty

    users.add Fluence::User.new("alice", "pw")
    users.save!
    Fluence::Users.new(file).load!["alice"]?.should_not be_nil

    File.write file, "list: [not a hash\n"
    expect_raises(YAML::ParseException) { Fluence::Users.new(file).load! }
  end

  it "does not save a transaction whose block raised" do
    file = File.tempname("fluence-spec-users")
    users = Fluence::Users.new file
    users.transaction! &.add(Fluence::User.new("alice", "pw"))
    expect_raises(Exception, "boom") do
      users.transaction! do |list|
        list.add Fluence::User.new("bob", "pw")
        raise "boom"
      end
    end
    reloaded = Fluence::Users.new(file).load!
    reloaded["alice"]?.should_not be_nil
    reloaded["bob"]?.should be_nil
  end

  it "reloads the file before every transaction" do
    file = File.tempname("fluence-spec-users")
    users = Fluence::Users.new file
    users.transaction! &.add(Fluence::User.new("alice", "pw"))

    # A hand edit made behind the back of the in-memory copy.
    other = Fluence::Users.new(file).load!
    other.add Fluence::User.new("bob", "pw")
    other.save!

    users.transaction! &.add(Fluence::User.new("carol", "pw"))
    reloaded = Fluence::Users.new(file).load!
    reloaded.list.keys.should eq %w[alice bob carol]
  end

  it "keeps the file readable by its owner only" do
    file = File.tempname("fluence-spec-users")
    File.write file, "", perm: 0o644
    users = Fluence::Users.new file
    (File.info(file).permissions.value & 0o777).should eq 0o600
    users.transaction! &.add(Fluence::User.new("alice", "pw"))
    (File.info(file).permissions.value & 0o777).should eq 0o600

    fresh = File.tempname("fluence-spec-users")
    Fluence::Users.new fresh
    (File.info(fresh).permissions.value & 0o777).should eq 0o600
  end

  it "authenticates by login token" do
    users = Fluence::Users.new File.tempname("fluence-spec-users")
    users.add Fluence::User.new("alice", "pw")
    users.auth_token?("alice", "anything").should be_nil
    token = users["alice"].issue_token!
    users.auth_token?("alice", token).should be users["alice"]
    users.auth_token?("alice", token.rchop).should be_nil
    users.auth_token?("alice", "").should be_nil
    users.auth_token?("nobody", token).should be_nil
  end

  it "keeps one token per browser, at most ten" do
    user = Fluence::User.new("alice", "pw")
    first = user.issue_token!
    second = user.issue_token!
    user.tokens.should eq [first, second]
    user.revoke_token first
    user.tokens.should eq [second]

    issued = Array.new(12) { user.issue_token! }
    user.tokens.size.should eq Fluence::User::MAX_TOKENS
    user.tokens.should eq issued.last(10)

    user.clear_tokens!
    user.tokens.should be_empty
  end

  it "changes the password, clearing the remember-me tokens" do
    user = Fluence::User.new("alice", "old", %w[user admin]).encrypt!
    user.issue_token!
    user.change_password! "new"
    user.password_encrypted.verify("new").should be_true
    user.password_encrypted.verify("old").should be_false
    user.tokens.should be_empty
    user.groups.should eq %w[user admin]
    expect_raises(Fluence::User::Invalid) { user.change_password! "" }
  end
end

describe Fluence::User do
  it "rejects names with a trailing newline" do
    expect_raises(Exception, /Invalid name/) { Fluence::User.new "admin\n", "password" }
    Fluence::User.new("admin", "password").name.should eq "admin"
  end
end

describe Fluence::Users do
  it "fails a login with an overlong password instead of raising" do
    users = Fluence::Users.new File.tempname("fluence-spec-users")
    users.register! "alice", "pw"
    users.auth?("alice", "x" * 100).should be_nil
    users.auth?("alice", "").should be_nil
    users.auth?("alice", "pw").should_not be_nil
  end

  it "does not register a user with an empty password" do
    users = Fluence::Users.new File.tempname("fluence-spec-users")
    expect_raises(Fluence::User::Invalid) { users.register! "alice", "" }
    users.load!.list.should be_empty
  end
end

describe Lockable do
  it "replaces the file in one step, keeping links and permissions" do
    dir = File.tempname("fluence-spec-meta")
    Dir.mkdir_p dir
    begin
      real, link = File.join(dir, "acl"), File.join(dir, "link")
      File.write real, "", perm: 0o640
      File.chmod real, 0o640
      File.symlink "acl", link
      Acl::Groups.new(link).transaction!(&.add("g"))

      File.symlink?(link).should be_true
      Acl::Groups.new(real).load!["g"]?.should_not be_nil
      (File.info(real).permissions.value & 0o777).should eq 0o640
      Dir.children(dir).sort!.should eq %w[acl link]
    ensure
      FileUtils.rm_rf dir
    end
  end
end

describe "user names" do
  it "are limited to what git keeps as it is, and in length" do
    ["alice", "J. R. Smith", "a", "x" * 64].each do |name|
      Fluence::User.new(name, "password").name.should eq name
    end
    ["", " ", "alice ", " alice", "alice.", ".alice", "x" * 65].each do |name|
      expect_raises(Exception, "Invalid name") { Fluence::User.new name, "password" }
    end
  end
end

describe "the first registration" do
  it "is decided when the user is added" do
    file = File.tempname "fluence-users"
    begin
      users = Fluence::Users.new file
      users.register!("a", "password", first: %w[user admin]).groups.should eq %w[user admin]
      users.register!("b", "password", first: %w[user admin]).groups.should eq %w[user]
      users.load!["a"].group?("admin").should be_true
    ensure
      File.delete? file
    end
  end
end

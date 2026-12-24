require "./spec_helper"

describe Fluence::Page do
  it "test basic" do
    page = Fluence::Page.new("home")
    page.name.should eq "home"
    page.url.should eq "/pages/home"
    page.path.should eq "pages/home.md"
  end

  it "slugifies every character that is not alphanumeric or a slash" do
    Fluence::Page.title_to_slug("Hello, World^2 /x").should eq "hello-world-2-/x"
    Fluence::Page.new("A^B/c d").name.should eq "a-b/c-d"
    Fluence::Media.title_to_slug("Shot^1.PNG").should eq "Shot-1.PNG"
    Fluence::Page.canonical_name?("a^b").should be_false
  end

  it "tells code lines from prose" do
    content = "# T\n```\n# c\n```\n    # i\n## U\r\n"
    lines = [] of {String, Bool}
    Fluence::Page::Lines.each(content) { |line, code| lines << {line, code} }
    lines.should eq [{"# T\n", false}, {"```\n", true}, {"# c\n", true}, {"```\n", true}, {"    # i\n", true}, {"## U\r\n", false}]
    lines.join(&.[0]).should eq content

    Fluence::Page::TableOfContent.toc(content).should eq [{1, "T"}, {2, "U"}]
  end

  it "derives title, toc, and intlinks from content" do
    with_each_storage do
      page = Fluence::Page.new("guide")
      page.update! SPEC_USER, "# The Guide\n## Part One\nSee [other](other).\n"
      page.title.should eq "The Guide"
      page.toc.should eq [{1, "The Guide"}, {2, "Part One"}]
      page.intlinks.size.should eq 1
      page.intlinks[0][1].should eq "other"
      page.size.should be > 0
    end
  end

  it "takes the title from the first level-1 heading outside code" do
    with_each_storage do
      page = Fluence::Page.new("script")
      page.update! SPEC_USER, "```sh\n# comment\n```\n    # indented\n## Intro\n# Real Title\n"
      page.title.should eq "Real Title"
      page.slug.should eq "real-title"

      page.update! SPEC_USER, "```\n# only in code\n```\n"
      page.title.should eq "script"

      page.update! SPEC_USER, "Setext *Title*\n===\n"
      page.title.should eq "Setext Title"
    end
  end
end

describe Fluence::Page do
  it "moves attachments along on rename and rewrites links to them" do
    with_each_storage do |storage, _|
      page = Fluence::Page.new("docs/guide")
      page.update! SPEC_USER, "# Guide\n![Shot](/media/docs/guide/shot.png) [pdf](/media/docs/guide/manual.pdf) [other](/media/docs/guidebook/x.png)\n"
      Fluence::Media.new("docs/guide/shot.png").write SPEC_USER, "PNG"
      Fluence::Media.new("docs/guide/manual.pdf").write SPEC_USER, "PDF"
      Fluence::Page.new("linker").update! SPEC_USER, "[g](/pages/docs/guide) ![s](/media/docs/guide/shot.png)\n"

      page.rename! SPEC_USER, "docs/handbook", intlinks: true

      Fluence::Media.new("docs/guide/shot.png").exists?.should be_false
      Fluence::Media.new("docs/handbook/shot.png").read.should eq "PNG"
      Fluence::Media.new("docs/handbook/manual.pdf").read.should eq "PDF"
      page.read.should eq "# Guide\n![Shot](/media/docs/handbook/shot.png) [pdf](/media/docs/handbook/manual.pdf) [other](/media/docs/guidebook/x.png)\n"
      Fluence::Page.new("linker").read.should eq "[g](/pages/docs/handbook) ![s](/media/docs/handbook/shot.png)\n"

      log = storage.log("pages/docs/handbook.md")
      log.map(&.subject).should eq ["Update links after renaming page docs/guide -> docs/handbook", "Rename page docs/guide -> docs/handbook", "Create page docs/guide"]
      log[1].body.should contain "media/docs/guide/shot.png -> media/docs/handbook/shot.png"
      storage.log("media/docs/handbook/shot.png")[0].subject.should eq "Rename page docs/guide -> docs/handbook"
      # Together with the links in other pages.
      storage.log("pages/linker.md")[0].subject.should eq "Update links after renaming page docs/guide -> docs/handbook"
    end
  end

  it "describes each write in the commit message" do
    with_each_storage do |storage, _|
      page = Fluence::Page.new("notes")
      page.update! SPEC_USER, "# Notes\n", "  Started the notes page  "
      page.update! SPEC_USER, "# Notes\nmore\n"
      page.delete SPEC_USER
      Fluence::Media.new("notes/f.txt").write SPEC_USER, "x"

      log = storage.log("pages/notes.md")
      log.map(&.subject).should eq ["Delete page notes", "Update page notes", "Create page notes"]
      log[2].body.should eq "Started the notes page"
      storage.log("media/notes/f.txt")[0].subject.should eq "Upload media notes/f.txt"
    end
  end
end

describe Fluence::Page do
  it "deletes its attachments, but not those of subpages, along with the page" do
    with_each_storage do |storage, _|
      Fluence::Page.new("a").update! SPEC_USER, "# A\n"
      Fluence::Page.new("a/b").update! SPEC_USER, "# B\n"
      Fluence::Media.new("a/own.png").write SPEC_USER, "OWN"
      Fluence::Media.new("a/nested/deep.txt").write SPEC_USER, "DEEP"
      Fluence::Media.new("a/b/pic.png").write SPEC_USER, "PIC"

      Fluence::Page.new("a").delete SPEC_USER

      Fluence::Page.new("a").exists?.should be_false
      Fluence::Page.new("a/b").read.should eq "# B\n"
      storage.list("media").should eq ["media/a/b/pic.png"]

      commit = storage.log("media/a/own.png")[0]
      commit.subject.should eq "Delete page a"
      commit.body.should eq "Removed along:\n  media/a/nested/deep.txt\n  media/a/own.png"
      storage.log("pages/a.md")[0].oid.should eq commit.oid
    end
  end

  it "leaves subpages' attachments and the links to them alone when the parent is renamed" do
    with_each_storage do |storage, _|
      Fluence::Page.new("a").update! SPEC_USER, "# A\n![own](/media/a/own.png) ![sub](/media/a/b/pic.png)\n"
      Fluence::Page.new("a/b").update! SPEC_USER, "# B\n![pic](/media/a/b/pic.png) ![up](/media/a/own.png)\n"
      Fluence::Media.new("a/own.png").write SPEC_USER, "OWN"
      Fluence::Media.new("a/b/pic.png").write SPEC_USER, "PIC"
      Fluence::Media.new("a/nested/deep.txt").write SPEC_USER, "DEEP"

      Fluence::Page.new("a").attachment_paths.should eq ["media/a/nested/deep.txt", "media/a/own.png"]

      Fluence::Page.new("a").process!.rename! SPEC_USER, "c", intlinks: true

      storage.list("media").should eq ["media/a/b/pic.png", "media/c/nested/deep.txt", "media/c/own.png"]
      Fluence::Page.new("c").read.should eq "# A\n![own](/media/c/own.png) ![sub](/media/a/b/pic.png)\n"
      Fluence::Page.new("a/b").read.should eq "# B\n![pic](/media/a/b/pic.png) ![up](/media/c/own.png)\n"
    end
  end
end

describe Fluence::Page::Lines do
  it "recognizes code fences like the markdown renderer does" do
    code = ->(content : String) do
      ret = [] of Bool
      Fluence::Page::Lines.each(content) { |_, is_code| ret << is_code }
      ret
    end
    code.call("```inline``` code\ntext\n").should eq [false, false]
    code.call("~~~ sh\n```\n~~~\ntext\n").should eq [true, true, true, false]
    code.call("````\n```\n````\r\ntext\n").should eq [true, true, true, false]
    code.call("  ```\n``` sh\n  ```\ntext\n").should eq [true, true, true, false]
  end
end

describe Fluence::Page do
  it "keeps its relative links and links to itself working on rename" do
    with_each_storage do
      page = Fluence::Page.new("docs/a").update! SPEC_USER, "[b](b?edit#x) [up](../home) [me](/pages/docs/a#top) [abs](/pages/docs/b)\n"
      page.rename! SPEC_USER, "docs/c"
      page.read.should eq "[b](b?edit#x) [up](../home) [me](/pages/docs/c#top) [abs](/pages/docs/b)\n"
      page.rename! SPEC_USER, "other/deep/c"
      page.read.should eq "[b](/pages/docs/b?edit#x) [up](/pages/home) [me](/pages/other/deep/c#top) [abs](/pages/docs/b)\n"
    end
  end

  it "keeps the links within a subtree renamed as a whole" do
    with_each_storage do
      Fluence::Page.new("t").update! SPEC_USER, "[a](t/a) [abs](/pages/t/b)\n"
      Fluence::Page.new("t/a").update! SPEC_USER, "[b](b) [top](../t) [out](../out)\n"
      Fluence::Page.new("t/b").update! SPEC_USER, "# B\n"
      client = SpecClient.login "editor", "sekrit123"
      client.post "/pages/t", {"rename" => "rename", "input-page-name" => "x/T2", "input-page-subtree" => "on"}

      Fluence::PAGES.names.should eq %w[x/t2 x/t2/a x/t2/b]
      Fluence::Page.new("x/t2").read.should eq "[a](/pages/x/t2/a) [abs](/pages/x/t2/b)\n"
      Fluence::Page.new("x/t2/a").read.should eq "[b](b) [top](/pages/x/t2) [out](/pages/out)\n"
    end
  end
end

describe "a page name taken by the wiki itself" do
  it "is refused" do
    with_each_storage do |_, _|
      expect_raises(Fluence::Error403, "reserved") { Fluence::Page.new("Search").update! SPEC_USER, "x" }
      page = Fluence::Page.new("a").update! SPEC_USER, "x"
      expect_raises(Fluence::Error403, "reserved") { page.rename! SPEC_USER, "search" }
      page.rename! SPEC_USER, "docs/search"
      Fluence::PAGES.names.should eq %w[docs/search]
    end
  end
end

describe "a page name with a capital dotted I" do
  it "is the same after another round" do
    name = Fluence::Page.new("İstanbul").name
    Fluence::Page.new(name).name.should eq name
  end
end

describe Fluence::Page::Renaming do
  it "moves a subtree in one commit, and updates all links in another one" do
    with_each_storage do |storage, _|
      Fluence::Page.new("t").update! SPEC_USER, "[a](t/a) ![i](/media/t/i.png) [out](out)\n"
      Fluence::Page.new("t/a").update! SPEC_USER, "[top](../t) [me](.) ![i](../../media/t/i.png) [new](not-yet)\n"
      Fluence::Media.new("t/i.png").write SPEC_USER, "I"
      Fluence::Media.new("t/a/j.png").write SPEC_USER, "J"
      Fluence::Page.new("other").update! SPEC_USER, "[a](/pages/T/A?edit#b) [f](/pages/t/future) [t2](/pages/t2) ![j](/media/t/a/j.png)\n"
      Fluence::Page.new("t/a/deep").update! SPEC_USER, "[up](..) [here](.)\n"
      commits = git_log(storage).lines.size

      renaming = Fluence::Page::Renaming.new Fluence::Page.new("t"), "x/new", subtree: true
      renaming.old_urls.should eq %w[/pages/t /pages/t/a /pages/t/a/deep /media/t/a/j.png /media/t/i.png]
      renaming.new_urls.should eq %w[/pages/x/new /pages/x/new/a /pages/x/new/a/deep /media/x/new/a/j.png /media/x/new/i.png]
      renaming.run! SPEC_USER, intlinks: true
      renaming.links_left?.should be_false

      git_log(storage).lines.size.should eq commits + 2
      Fluence::PAGES.names.should eq %w[other x/new x/new/a x/new/a/deep]
      storage.list("media").should eq %w[media/x/new/a/j.png media/x/new/i.png]
      Fluence::Page.new("x/new").read.should eq "[a](/pages/x/new/a) ![i](/media/x/new/i.png) [out](/pages/out)\n"
      Fluence::Page.new("x/new/a").read.should eq "[top](/pages/x/new) [me](.) ![i](/media/x/new/i.png) [new](not-yet)\n"
      Fluence::Page.new("x/new/a/deep").read.should eq "[up](..) [here](.)\n"
      Fluence::Page.new("other").read.should eq "[a](/pages/x/new/a?edit#b) [f](/pages/x/new/future) [t2](/pages/t2) ![j](/media/x/new/a/j.png)\n"
    end
  end

  it "finds links however they are written" do
    with_each_storage do
      Fluence::Page.new("caf\u{e9}-1").update! SPEC_USER, "x\n"
      Fluence::Page.new("a").update! SPEC_USER, "[1](/pages/caf%C3%A9%201?a=1&b#c) [2](/pages/caf&#233;-1#d) [3](</pages/Caf\u{e9} 1>)\n\n[4]: caf\u{e9}\\-1 't'\n"
      Fluence::Page.new("caf\u{e9}-1").rename! SPEC_USER, "tea", intlinks: true
      Fluence::Page.new("a").read.should eq "[1](/pages/tea?a=1&b#c) [2](/pages/tea#d) [3](</pages/tea>)\n\n[4]: /pages/tea 't'\n"
    end
  end

  it "leaves pages alone that are not valid UTF-8, and tells so" do
    with_each_storage do |storage, _|
      Fluence::Page.new("old").update! SPEC_USER, "x\n"
      bytes = String.new(Bytes[0xff, 0x20]) + "[x](/pages/old)\n"
      storage.write "pages/latin.md", bytes, SPEC_USER, "Add"
      renaming = Fluence::Page::Renaming.new Fluence::Page.new("old"), "new"
      renaming.run! SPEC_USER, intlinks: true
      renaming.links_left?.should be_true
      storage.read("pages/latin.md").to_slice.should eq bytes.to_slice
    end
  end

  it "does not replace attachments without being asked to" do
    with_each_storage do |storage, _|
      Fluence::Page.new("a").update! SPEC_USER, "A\n"
      Fluence::Media.new("a/f.txt").write SPEC_USER, "A"
      Fluence::Media.new("b/f.txt").write SPEC_USER, "B"
      expect_raises(Fluence::Error409, "media/b/f.txt") { Fluence::Page.new("a").rename! SPEC_USER, "b" }
      Fluence::PAGES.names.should eq ["a"]
      storage.read("media/b/f.txt").should eq "B"
    end
  end
end

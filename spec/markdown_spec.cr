require "./spec_helper"

describe Fluence::Markdown do
  it "renders GFM tables and strikethrough" do
    html = Fluence::Markdown.to_html("A | B\n--- | ---\n1 | 2\n\n~~gone~~\n")
    html.should contain "<table"
    html.should contain "<del>gone</del>"
  end

  it "renders standard links as-is" do
    Fluence::Markdown.to_html("[title](/pages/test)")
      .should contain %(<a href="/pages/test">title</a>)
    Fluence::Markdown.to_html("[not](http://itisnot/not)")
      .should contain %(<a href="http://itisnot/not">not</a>)
  end

  it "leaves [[wikilinks]] as literal text" do
    Fluence::Markdown.to_html("[[test]]").should contain "[[test]]"
  end

  it "gives headings ids matching the TOC anchors" do
    html = Fluence::Markdown.to_html("# My Heading\n## Sub Part\n")
    html.should contain %(<h1 id="my-heading">My Heading</h1>)
    html.should contain %(<h2 id="sub-part">Sub Part</h2>)
  end

  it "gives same-named headings distinct ids, GitHub-style" do
    html = Fluence::Markdown.to_html("# Notes\n## Notes\n### Notes\n# Notes 1\n")
    html.should contain %(<h1 id="notes">Notes</h1>)
    html.should contain %(<h2 id="notes-1">Notes</h2>)
    html.should contain %(<h3 id="notes-2">Notes</h3>)
    html.should contain %(<h1 id="notes-1-1">Notes 1</h1>)
    # Each document starts afresh.
    Fluence::Markdown.to_html("# Notes\n").should contain %(<h1 id="notes">)
  end

  it "hands out the same heading ids to the TOC as to the rendered page" do
    toc = [{1, "Notes"}, {2, "Notes"}, {2, "Notes 1"}, {2, "Notes"}]
    Fluence::Page::TableOfContent.anchors(toc).should eq ["notes", "notes-1", "notes-1-1", "notes-2"]
  end

  it "builds the TOC from the headings markd renders, with matching ids" do
    {
      "Title\n=====\n\nSub\n---\n"                      => [{1, "Title"}, {2, "Sub"}],
      "## **Bold** and `code` text\n"                   => [{2, "Bold and code text"}],
      "> ## Quoted\n\n- ### In a list\n"                => [{2, "Quoted"}, {3, "In a list"}],
      "   ## Indented ##\n```\n# comment\n```\n"        => [{2, "Indented"}],
      "# Notes\nNotes\n---\n> ## Notes\n## *Notes* 1\n" => [{1, "Notes"}, {2, "Notes"}, {2, "Notes"}, {2, "Notes 1"}],
    }.each do |content, expected|
      toc = Fluence::Page::TableOfContent.toc(content)
      toc.should eq expected
      ids = Fluence::Markdown.to_html(content).scan(/<h[1-6] id="([^"]*)">/).map(&.[1])
      Fluence::Page::TableOfContent.anchors(toc).should eq ids
    end
  end

  it "does not treat code block content as headings" do
    Fluence::Markdown.to_html("```\n# not a heading\n```\n").should_not contain "<h1"
  end

  it "omits raw HTML and script-capable link targets" do
    html = Fluence::Markdown.to_html("<img src=x onerror=alert(1)>\n\ntext <b onclick=alert(2)>bold</b>\n")
    html.should_not contain "onerror"
    html.should_not contain "onclick"
    html.should contain "text"

    html = Fluence::Markdown.to_html("[x](javascript:alert(1)) ![i](data:text/html,x) ![ok](data:image/png;base64,AA==)\n")
    html.should_not contain "javascript:"
    html.should_not contain "data:text/html"
    html.should contain %(src="data:image/png;base64,AA==")
  end
end

describe Fluence::WikilinkMigration do
  it "converts wikilinks to standard links, resolving titles" do
    with_each_storage do
      Fluence::Page.new("real-page").update! SPEC_USER, "# My Real Page\n"
      page = Fluence::Page.new("test")

      Fluence::WikilinkMigration.convert("See [[My Real Page]] and [[missing|Custom]].", page)
        .should eq "See [My Real Page](/pages/real-page) and [Custom](/pages/missing)."
      Fluence::WikilinkMigration.convert("[[test-empty|]]", page)
        .should eq "[test-empty](/pages/test-empty)"
    end
  end

  it "leaves code blocks and escaped brackets alone" do
    with_each_storage do
      page = Fluence::Page.new("test")

      Fluence::WikilinkMigration.convert("```\n[[test]]\n```\n[[test]]", page)
        .should eq "```\n[[test]]\n```\n[test](/pages/test)"
      Fluence::WikilinkMigration.convert("    [[test]]", page)
        .should eq "    [[test]]"
      Fluence::WikilinkMigration.convert("[\\[page]]", page)
        .should eq "[\\[page]]"
    end
  end

  it "rewrites and commits affected pages" do
    with_each_storage do
      Fluence::Page.new("target").update! SPEC_USER, "# Target\n"
      Fluence::Page.new("linker").update! SPEC_USER, "See [[Target]].\n"
      Fluence::Page.new("plain").update! SPEC_USER, "No links here.\n"

      Fluence::WikilinkMigration.run!(SPEC_USER).should eq 1
      Fluence::Page.new("linker").read.should eq "See [Target](/pages/target).\n"
    end
  end
end

describe Markd::Parser::Inline do
  it "is not slowed down by long paragraphs" do
    ["some words of plain text, and more\n", "some words, [and](/pages/more)\n", "words and a@b.cz\n"].each do |line|
      Time.measure { Fluence::Markdown.to_html line * 1500 }.should be < 1.5.seconds
    end
  end

  it "recognizes autolinks everywhere" do
    {
      "a http://a.cz/b c"  => %(a <a href="http://a.cz/b">http://a.cz/b</a> c),
      "(https://a.cz/é)"   => %q((<a href="https://a.cz/%C3%A9">https://a.cz/é</a>)),
      "*ftp://a.cz*"       => %(<em><a href="ftp://a.cz">ftp://a.cz</a></em>),
      "a www.a.cz b"       => %(a <a href="http://www.a.cz">www.a.cz</a> b),
      "a b+c@a.cz d"       => %(a <a href="mailto:b+c@a.cz">b+c@a.cz</a> d),
      "a <b@a.cz> c"       => %(a <a href="mailto:b@a.cz">b@a.cz</a> c),
      "é mailto:b@a.cz c"  => %(é <a href="mailto:b@a.cz">mailto:b@a.cz</a> c),
      "a <https://a.cz> b" => %(a <a href="https://a.cz">https://a.cz</a> b),
      "http, www, a@, @b"  => "http, www, a@, @b",
    }.each do |markdown, html|
      Fluence::Markdown.to_html(markdown).should eq "<p>#{html}</p>\n"
    end
  end
end

describe Markd::Parser::Inline do
  it "does not repeat the text after a URL" do
    {
      "see www.a.cz/b, and more"  => %(see <a href="http://www.a.cz/b">www.a.cz/b</a>, and more),
      "(http://a.cz/b) after"     => %q((<a href="http://a.cz/b">http://a.cz/b</a>) after),
      "(see www.a.cz/b_(c).) d"   => %q((see <a href="http://www.a.cz/b_(c)">www.a.cz/b_(c)</a>.) d),
      "www.a.cz/b, www.a.cz/b. c" => %(<a href="http://www.a.cz/b">www.a.cz/b</a>, <a href="http://www.a.cz/b">www.a.cz/b</a>. c),
      "www.a.cz/b&copy; **c**"    => %(<a href="http://www.a.cz/b">www.a.cz/b</a>© <strong>c</strong>),
    }.each do |markdown, html|
      Fluence::Markdown.to_html(markdown).should eq "<p>#{html}</p>\n"
    end
  end
end

describe Markd::Parser::Inline do
  it "links URLs with a port or a query as a whole" do
    {
      "a http://a.cz:8080/x_y, b"       => %(a <a href="http://a.cz:8080/x_y">http://a.cz:8080/x_y</a>, b),
      "www.a.cz:80"                     => %(<a href="http://www.a.cz:80">www.a.cz:80</a>),
      "http://a.cz?b=c&d#e f"           => %(<a href="http://a.cz?b=c&amp;d#e">http://a.cz?b=c&amp;d#e</a> f),
      "is it http://a.cz? yes"          => %(is it <a href="http://a.cz">http://a.cz</a>? yes),
      "http://a.cz:80; http://a.cz:80é" => %(<a href="http://a.cz:80">http://a.cz:80</a>; <a href="http://a.cz:80">http://a.cz:80</a>é),
      "www.a_b?&amp;c"                  => "www.a_b?&amp;c",
      "at http://a.cz: yes"             => %(at <a href="http://a.cz">http://a.cz</a>: yes),
    }.each do |markdown, html|
      Fluence::Markdown.to_html(markdown).should eq "<p>#{html}</p>\n"
    end
  end
end

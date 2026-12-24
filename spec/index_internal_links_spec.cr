require "./spec_helper"

# Rewrites links to the page or attachment *old* into links to *new*.
def rewrite_link(content : String, context : String, old : String, new : String) : String
  Fluence::Page::InternalLinks.rewrite(content, context) { |link| link.url == old ? link.copy_with(name: new) : link }
end

describe Fluence::Page::InternalLinks do
  it "lists standard markdown links to wiki pages" do
    str = "I [link](am-a-link) and [x](/pages/me-too), not [e](https://example.com) or ![img](pic.png)\n"
    links = Fluence::Page::InternalLinks.links_in_content str, "home"

    links.map(&.[1]).should eq ["am-a-link", "me-too"]
    links[0][0].should eq str.index("am-a-link")
  end

  it "resolves relative targets against the page directory" do
    str = "[s](sibling) [u](../up) [a](/pages/abs) [out](../../escape)"
    links = Fluence::Page::InternalLinks.links_in_content str, "dir/page"

    links.map(&.[1]).should eq ["dir/sibling", "up", "abs"]
  end

  it "skips code blocks, anchors, and non-page paths" do
    str = "```\n[x](y)\n```\n[a](#anchor)\n[m](/media/home/file.pdf)\n[b](real)\n"
    links = Fluence::Page::InternalLinks.links_in_content str, "home"

    links.map(&.[1]).should eq ["real"]
  end

  it "keeps fragments when rewriting links on rename" do
    content = "See [Old](/pages/old-page#part) and [rel](old-page), not [other](old-page-2)."
    updated = rewrite_link content, "home", "/pages/old-page", "new-page"

    updated.should eq "See [Old](/pages/new-page#part) and [rel](/pages/new-page), not [other](old-page-2)."
  end
end

describe Fluence::Page::InternalLinks do
  it "rewrites links to attachments, and images" do
    content = "![i](/media/old/a.png) [d](/media/old/sub/a.png) [p](/pages/old/a)\n```\n![i](/media/old/a.png)\n```\n"
    rewrite_link(content, "home", "/media/old/a.png", "new/a.png").should eq content.sub("old", "new")
    rewrite_link("plain", "home", "/media/old/a.png", "new/a.png").should eq "plain"
  end

  it "recognizes all forms of links, and only links" do
    {
      "[x](</pages/old>) [x](</pages/a b>)",
      "- a\n  - b\n    - [x](/pages/old)\n",
      "- ```\n  [c](/pages/old-code)\n  ```\n\n[x](/pages/old)",
      "[x](/pages/old 'title') [x](/pages/a_(b)) [x](https://example.com/pages/old)",
      "[![i](/media/a.png)](/pages/old)",
      "[two\nlines [nested]](/pages/old)",
      "[r]\n\n[r]: /pages/old \"title\"\n[^1]: note\n",
      "| a | b |\n|---|---|\n| `\\|` | [x](/pages/old) |\n",
      "é茶 [x](old) `[x](/pages/code)` <http://example.com/[x](old)> <a title=\"[x](old)\">",
      "1 <b and [x](old) > 2",
      "    [x](/pages/code)\n\n> ```\n> [x](/pages/code)\n> ```\n\n[x](./old#a)",
      "\\[x](/pages/code) \\![x](/pages/old) ` [x][y]",
    }.each do |content|
      rewritten = content.sub(/\/pages\/old(?!-)|(?<=\()(\.\/)?old/, "/pages/new")
      rewrite_link(content, "home", "/pages/old", "new").should eq rewritten
    end
  end

  it "is not slowed down by many links" do
    content = "é [x](/pages/old) `\n\n" * 20_000
    Time.measure { rewrite_link(content, "home", "/pages/old", "new").should eq content.gsub("old", "new") }.should be < 5.seconds
  end
end

describe Fluence::Page::InternalLinks do
  it "keeps the query when rewriting links on rename" do
    updated = rewrite_link "[h](/pages/old?history#top)", "home", "/pages/old", "new"
    updated.should eq "[h](/pages/new?history#top)"
  end

  it "resolves links to the canonical page name" do
    links = Fluence::Page::InternalLinks.links_in_content "[a](/pages/Old%20Page) [b](OLD-page) [c](%FF)", "home"
    links.map(&.[1]).first(2).should eq ["old-page", "old-page"]
    updated = rewrite_link "[a](/pages/Old%20Page)", "home", "/pages/old-page", "new"
    updated.should eq "[a](/pages/new)"
  end
end

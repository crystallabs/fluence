require "./spec_helper"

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
    updated = Fluence::Page::InternalLinks.rewrite_links content, "home", "old-page", "/pages/new-page"

    updated.should eq "See [Old](/pages/new-page#part) and [rel](/pages/new-page), not [other](old-page-2)."
  end
end

describe Fluence::Page::InternalLinks do
  it "rewrites link and image targets under a prefix" do
    content = "![i](/media/old/a.png) [d](/media/old/sub/b.pdf) [n](/media/older/c.png) [p](/pages/old)\n```\n![i](/media/old/a.png)\n```\n"
    updated = Fluence::Page::InternalLinks.rewrite_prefix content, "/media/old", "/media/new"

    updated.should eq "![i](/media/new/a.png) [d](/media/new/sub/b.pdf) [n](/media/older/c.png) [p](/pages/old)\n```\n![i](/media/old/a.png)\n```\n"
    Fluence::Page::InternalLinks.rewrite_prefix("plain", "/media/old", "/media/new").should eq "plain"
  end
end

describe Fluence::Page::InternalLinks do
  it "leaves excepted prefixes alone when rewriting" do
    content = "![a](/media/old/a.png) ![b](/media/old/sub/b.png)"
    updated = Fluence::Page::InternalLinks.rewrite_prefix content, "/media/old", "/media/new", except: ["/media/old/sub"]

    updated.should eq "![a](/media/new/a.png) ![b](/media/old/sub/b.png)"
  end
end

describe Fluence::Page::InternalLinks do
  it "keeps the query when rewriting links on rename" do
    updated = Fluence::Page::InternalLinks.rewrite_links "[h](/pages/old?history#top)", "home", "old", "/pages/new"
    updated.should eq "[h](/pages/new?history#top)"
  end

  it "resolves links to the canonical page name" do
    links = Fluence::Page::InternalLinks.links_in_content "[a](/pages/Old%20Page) [b](OLD-page) [c](%FF)", "home"
    links.map(&.[1]).first(2).should eq ["old-page", "old-page"]
    updated = Fluence::Page::InternalLinks.rewrite_links "[a](/pages/Old%20Page)", "home", "old-page", "/pages/new"
    updated.should eq "[a](/pages/new)"
  end
end

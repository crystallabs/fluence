require "markd"
require "./page"

# In a paragraph with an "@", markd tries to find an email address at every
# byte, and fails with an error at those inside a character. Such characters
# are plain text.
class Markd::Parser::Inline
  private def auto_link(node : Markd::Node)
    if (byte = @text.byte_at?(@pos)) && byte >= 0x80 && (char = unicode_char_at?(@pos))
      @pos += char.bytesize
      node.append_child text(char)
      return true
    end
    previous_def
  end
end

# Renders page content — GitHub Flavored Markdown — to HTML via markd.
# Internal links are plain markdown links ([title](/pages/name) or a
# relative target), so no preprocessing pass is needed; see
# `Page::InternalLinks` for how they are recognized and tracked.
#
# Rendering is `safe`: raw HTML in the content is omitted and link/image
# targets with script-capable schemes (javascript:, vbscript:, data:
# other than images) are dropped. Anyone allowed to edit a page would
# otherwise be able to run script in every reader's browser.
struct Fluence::Markdown
  MARKD_OPTIONS = Markd::Options.new(gfm: true, autolink: true, tagfilter: true, emoji: true, safe: true)

  # HTMLRenderer whose headings carry an id matching the anchors the
  # table-of-contents helper generates (see `Page::TableOfContent::Anchors`),
  # so TOC links actually land on their sections. Renders one document.
  class Renderer < Markd::HTMLRenderer
    @anchors = Fluence::Page::TableOfContent::Anchors.new

    def heading(node : Markd::Node, entering : Bool) : Nil
      tag_name = HEADINGS[node.data["level"].as(Int32) - 1]
      if entering
        newline
        tag(tag_name, {"id" => @anchors.next(Markdown.plain_text(node))})
      else
        tag(tag_name, end_tag: true)
        newline
      end
    end
  end

  # The text of *node* without markup: the literal text of every node
  # below it, concatenated ("## **Bold** text" -> "Bold text"). Heading
  # ids and the table of contents (`Page::TableOfContent.toc`) both use
  # it, so they agree on every heading.
  def self.plain_text(node : Markd::Node) : String
    String.build do |io|
      walker = node.walker
      while event = walker.next
        child, entering = event
        io << child.text if entering
      end
    end
  end

  # ```
  # Fluence::Markdown.to_html("**GFM** with [a link](/pages/home)")
  # ```
  #
  # Content that makes the parser fail is shown as it is.
  def self.to_html(input : String) : String
    return "" if input.empty?
    Renderer.new(MARKD_OPTIONS).render(parse!(input), nil)
  rescue err
    Log.error(exception: err) { "Cannot render a page" }
    "<pre>#{HTML.escape input}</pre>\n"
  end

  # The document tree of *input*. If the parser fails, the document is
  # empty, so that the page can still be opened, and corrected.
  def self.parse(input : String) : Markd::Node
    parse! input
  rescue
    parse! ""
  end

  private def self.parse!(input : String) : Markd::Node
    Markd::Parser.parse(input, MARKD_OPTIONS)
  end
end

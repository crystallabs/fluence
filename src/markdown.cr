require "markd"
require "./page"

class Markd::Parser::Inline
  # In a paragraph with an "@", markd tries to find an email address at every
  # byte, and fails with an error at those inside a character. Such characters
  # are plain text.
  private def auto_link(node : Markd::Node)
    if (byte = @text.byte_at?(@pos)) && byte >= 0x80 && (char = unicode_char_at?(@pos))
      @pos += char.bytesize
      node.append_child text(char)
      return true
    end
    return false unless char_at?(@pos) == '<' || autolink_at?(@text, @pos)
    previous_def
  end

  # markd copies all the text that follows, for every character and every
  # match, which takes seconds for a paragraph of some ten kilobytes. The
  # methods below give the same results without that.

  private def special_string?(full_text : String, pos : Int) : Int
    autolink_at?(full_text, pos) ? previous_def : 0
  end

  # Whether there may be an autolink at *pos*: a known prefix, or what can be
  # the name in an email address and an "@".
  private def autolink_at?(text : String, pos : Int) : Bool
    rest = text.to_slice + pos
    return true if AUTOLINK_PREFIXES.any? { |prefix| rest.size >= prefix.size && rest[0, prefix.size] == prefix }
    size = rest.index { |byte| !(byte.unsafe_chr.ascii_alphanumeric? || byte.in?(EMAIL_NAME_PUNCTUATION)) }
    !!size && size > 0 && rest[size] == '@'.ord
  end

  private AUTOLINK_PREFIXES      = %w[www. http:// https:// ftp:// xmpp: mailto:].map(&.to_slice)
  private EMAIL_NAME_PUNCTUATION = ".!#$%&'*+/=?^_`{|}~-".to_slice

  # The rules are anchored with "^" (in a group if it comes from a nested
  # rule), which only matches at the start of the text; "\\G" is the same for
  # the position where the matching starts.
  private def match(regex : Regex) : String?
    anchored = ANCHORED.put_if_absent(regex) { Regex.new(regex.source.sub(/\A(\(\?-imsx:)?\^/, "\\1\\\\G"), regex.options) }
    return unless match = anchored.match_at_byte_index(@text, @pos)
    text = match[0]
    text = without_trailing_punctuation(text) || return if regex.in?(URL_RULES)
    @pos = match.byte_begin + text.bytesize
    text
  end

  # What belongs to the sentence around a URL is not a part of it. markd would
  # remove that itself, but then show everything after the URL twice. Returns
  # nil if the domain is not valid: then it is text like any other.
  private def without_trailing_punctuation(url : String) : String?
    loop do
      shorter = autolink_cleanup url
      return if shorter.empty?
      return url if shorter == url
      url = shorter
    end
  end

  private URL_RULES = {Markd::Rule::WWW_AUTO_LINK, Markd::Rule::PROTOCOL_AUTO_LINK,
                       Markd::Rule::XMPP_AUTO_LINK, Markd::Rule::MAILTO_AUTO_LINK}

  # URLs can have a port, and a query without a path. With markd's own rule,
  # only what is before them would be linked, and so lead elsewhere.
  private URL = /(?:#{Markd::Rule::DOMAIN_NAME})(?::[0-9]{1,5}(?![0-9]))?(?:[\/?#][^\s<]*)?/

  private ANCHORED = {
    Markd::Rule::WWW_AUTO_LINK      => /\Gwww\.#{URL}/,
    Markd::Rule::PROTOCOL_AUTO_LINK => /\G(?:https?|ftp):\/\/#{URL}/,
  }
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
  #
  # Line breaks at the end are left out, since they make markd set the last
  # line of the last blocks (`Markd::Node#source_pos`) wrong.
  def self.parse(input : String) : Markd::Node
    parse! input.rstrip("\r\n")
  rescue
    parse! ""
  end

  private def self.parse!(input : String) : Markd::Node
    Markd::Parser.parse(input, MARKD_OPTIONS)
  end
end

require "uri"

class Fluence::Page < Fluence::File
  # The links between the pages of the wiki, and to attachments. They are
  # ordinary markdown links (see `LinkTargets`).
  module InternalLinks
    # {offset-of-link-target, page-name}, the offset in bytes
    alias Link = {Int32, String}
    alias LinkList = Array(Link)

    # What a link leads to: the page or attachment (`Fluence::Media`) *name*.
    record Destination, media : Bool, name : String do
      def url : String
        "#{media ? Fluence::OPTIONS.media_prefix : Fluence::OPTIONS.pages_prefix}/#{name}"
      end
    end

    # Lists the links to wiki pages found in markdown *content*.
    # *context_name* is the name of the page holding the content; relative
    # link targets resolve against its directory, like URLs in a browser.
    # The *document* is the parsed content, if there is one already.
    def self.links_in_content(content : String, context_name : String = "", document : Markd::Node? = nil) : LinkList
      LinkTargets.find(content, document).compact_map do |target|
        destination = resolve target.url, context_name
        {target.start, destination.name} if destination && !destination.media && !target.image
      end
    end

    # Changes the links in the content of a page: the block maps what a link
    # leads to, to what it is to lead to. If the page itself has been renamed,
    # from *old_context* to *new_context*, its relative links are changed too
    # if they would lead elsewhere now. All others stay as they are, and so do
    # queries and fragments. Returns the updated content.
    def self.rewrite(content : String, old_context : String, new_context : String = old_context, & : Destination -> Destination) : String
      result = String::Builder.new content.bytesize
      pos = 0
      LinkTargets.find(content).each do |target|
        next unless old = resolve target.url, old_context
        next if target.image && !old.media
        new = yield old
        next if new == resolve target.url, new_context
        result << content.byte_slice(pos, target.start - pos) << new.url << suffix(content, target)
        pos = target.finish
      end
      return content if pos == 0
      result << content.byte_slice(pos)
      result.to_s
    end

    # The query and fragment of a link target, as they are written there. If
    # there may be escapes or entities (such as &#233;) before them, they are
    # taken from the resolved target instead.
    private def self.suffix(content : String, target : LinkTargets::Target) : String
      written = content.byte_slice target.start, target.finish - target.start
      path = written[/\A[^?#]*/]
      return written.lchop path unless path.matches? /[\\&]/
      target.url[/[?#].*\z/m]?.to_s.gsub(/[&\\()<>\s]/) { |char| char == "&" ? "&amp;" : "%%%02X" % char.byte_at(0) }
    end

    # Resolves a link target in the page *context_name*; nil if it is neither
    # a wiki page nor an attachment (external URL, pure anchor...). The name
    # is the canonical one the link leads to: /pages/My%20Page is the page
    # "my-page".
    def self.resolve(url : String, context_name : String) : Destination?
      path = url.split('#', 2)[0].split('?', 2)[0]
      return if path.empty? || path.starts_with?("//") || path.matches?(/\A[A-Za-z][A-Za-z0-9+.-]*:/)
      path = URI.decode(path).scrub
      unless path.starts_with? '/'
        page = "#{Fluence::OPTIONS.pages_prefix}/#{context_name}"
        path = page[0..page.rindex!('/')] + path
      end
      path = Path.posix(path).normalize.to_s
      if name = path.lchop? "#{Fluence::OPTIONS.pages_prefix}/"
        name = Page.title_to_slug(name).strip '/'
        Destination.new false, name unless name.empty?
      elsif name = path.lchop? "#{Fluence::OPTIONS.media_prefix}/"
        name = Media.title_to_slug(name).strip '/'
        Destination.new true, name unless name.empty?
      end
    end
  end
end

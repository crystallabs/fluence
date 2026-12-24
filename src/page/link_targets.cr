require "html"

class Fluence::Page < Fluence::File
  # Finds the targets of the links and images in markdown content, with
  # their positions, which the parser does not tell. The rules are those of
  # CommonMark: https://spec.commonmark.org/0.31.2/#links
  module LinkTargets
    # A target at the bytes *start* to *finish* (exclusive) of the content;
    # *url* is the target with its escapes and entities resolved.
    record Target, start : Int32, finish : Int32, url : String, image : Bool

    # A link reference definition, [label]: target "title", perhaps in a
    # quote or list; not a footnote.
    private DEFINITION = /\A[ \t>]*(?:[-*+][ \t]+|\d{1,9}[.)][ \t]+)*\[(?!\^)(?:[^\[\]\\]|\\.)+\]:[ \t]*(?:<([^<>\n]*)>|([^\s<]\S*))[ \t]*(?:"[^"]*"|'[^']*'|\([^()]*\))?\s*\z/

    # The targets in *content*, which must be valid UTF-8, in order.
    def self.find(content : String, document : Markd::Node? = nil) : Array(Target)
      targets = [] of Target
      return targets unless (content.includes?("](") || content.includes?("]:")) && content.valid_encoding?
      Lines.each_text(content, document || Fluence::Markdown.parse(content)) do |start, finish|
        definitions content, start, finish, targets
        scan content, start, finish, targets
      end
      targets.sort_by! &.start
    end

    private def self.definitions(content : String, start : Int32, finish : Int32, targets : Array(Target))
      text = content.byte_slice start, finish - start
      return unless text.includes? "]:"
      text.each_line(chomp: false) do |line|
        if match = line.match DEFINITION
          group = match[1]? ? 1 : 2
          targets << target(content.to_slice, start + match.byte_begin(group), start + match.byte_end(group), false)
        end
        start += line.bytesize
      end
    end

    # Goes through the text once, keeping the brackets that are open.
    # ameba:disable Metrics/CyclomaticComplexity
    private def self.scan(content : String, pos : Int32, finish : Int32, targets : Array(Target))
      text = content.to_slice
      images = [] of Bool # of each open bracket, whether it is one of an image
      nested = 0          # so many of them have a link inside: no link can hold another one
      unclosed = Set(Int32).new
      while pos < finish
        case char(text, pos)
        when '\\'
          pos += 2
        when '`'
          pos = skip_code text, pos, finish, unclosed
        when '<'
          pos = skip_markup content, pos, finish
        when '!'
          pos += 1
          if pos < finish && char(text, pos) == '['
            images << true
            pos += 1
          end
        when '['
          images << false
          pos += 1
        when ']'
          pos += 1
          next if images.empty?
          image = images.pop
          link = image || images.size >= nested
          nested = images.size if nested > images.size
          next unless link && pos < finish && char(text, pos) == '('
          next unless found = destination text, pos + 1, finish
          start, stop, pos = found
          targets << target(text, start, stop, image)
          nested = images.size unless image
        else
          pos += 1
        end
      end
    end

    # The position after the code starting with the backticks at *pos*, or
    # after them if the same number never follows. The numbers looked for in
    # vain are kept in *unclosed*, so as not to go through the text again.
    private def self.skip_code(text : Bytes, pos : Int32, finish : Int32, unclosed : Set(Int32)) : Int32
      start = skip text, pos, finish, '`'
      size = start - pos
      return start if unclosed.includes? size
      pos = start
      while pos < finish
        if char(text, pos) == '`'
          stop = skip text, pos, finish, '`'
          return stop if stop - pos == size
          pos = stop
        else
          pos += 1
        end
      end
      unclosed << size
      start
    end

    private def self.skip(text : Bytes, pos : Int32, finish : Int32, marker : Char) : Int32
      while pos < finish && char(text, pos) == marker
        pos += 1
      end
      pos
    end

    # Autolinks such as <https://example.com/[a](b)>, HTML tags such as
    # <a title="[a](b)">, and comments.
    private MARKUP = %r{<(?:
      [A-Za-z][A-Za-z0-9.+-]{1,31}:[^\s<>]* |
      [A-Za-z][A-Za-z0-9-]*(?:\s+[A-Za-z_:][A-Za-z0-9_.:-]*(?:\s*=\s*(?:[^\s"'=<>`]+|'[^']*'|"[^"]*"))?)*\s*/? |
      /[A-Za-z][A-Za-z0-9-]*\s* |
      !--.*?--
    )>}mx

    # The position after what starts with the "<" at *pos*.
    private def self.skip_markup(content : String, pos : Int32, finish : Int32) : Int32
      # The encoding has been checked, and would be again for every match.
      match = MARKUP.match_at_byte_index content, pos, Regex::MatchOptions[ANCHORED, NO_UTF_CHECK]
      match && match.byte_end <= finish ? match.byte_end : pos + 1
    end

    # Parses what follows the "](" of a link: the target, a title perhaps,
    # and the ")". Returns where the target starts and ends, and the
    # position after the link; nil if it is not one.
    private def self.destination(text : Bytes, pos : Int32, finish : Int32) : {Int32, Int32, Int32}?
      start = skip_space text, pos, finish
      return if start >= finish
      if char(text, start) == '<'
        start += 1
        stop = skip_enclosed(text, start, finish) || return
        pos = stop + 1
      else
        stop = pos = skip_balanced(text, start, finish) || return
      end
      after = skip_space text, pos, finish
      after = skip_title text, after, finish if after > pos && after < finish
      return unless after && after < finish && char(text, after) == ')'
      {start, stop, after + 1}
    end

    # The position of the ">" that ends a target starting with "<".
    private def self.skip_enclosed(text : Bytes, pos : Int32, finish : Int32) : Int32?
      while pos < finish
        case char(text, pos)
        when '>'       then return pos
        when '<', '\n' then return
        when '\\'      then pos += 1
        end
        pos += 1
      end
    end

    # The end of a target without "<": a space, or a ")" that has no "(" in
    # it. More than 32 open ones are not a target, as in other parsers, for
    # which the specification permits a limit so that they are not slowed
    # down.
    private def self.skip_balanced(text : Bytes, pos : Int32, finish : Int32) : Int32?
      depth = 0
      while pos < finish && text[pos] > 0x20 && text[pos] != 0x7f
        case char(text, pos)
        when '\\' then pos += 1 if pos + 1 < finish && punctuation?(char(text, pos + 1))
        when '('  then return if (depth += 1) > 32
        when ')'
          break if depth == 0
          depth -= 1
        end
        pos += 1
      end
      pos if depth == 0
    end

    private def self.skip_space(text : Bytes, pos : Int32, finish : Int32) : Int32
      while pos < finish && char(text, pos).ascii_whitespace?
        pos += 1
      end
      pos
    end

    # The position after a title and the space behind it; *pos* itself if
    # there is no title, nil if it does not end.
    private def self.skip_title(text : Bytes, pos : Int32, finish : Int32) : Int32?
      quote = case char(text, pos)
              when '"'  then '"'
              when '\'' then '\''
              when '('  then ')'
              else           return pos
              end
      pos += 1
      while pos < finish && char(text, pos) != quote
        pos += char(text, pos) == '\\' ? 2 : 1
      end
      skip_space text, pos + 1, finish if pos < finish
    end

    # Outside ASCII this is not the real character, but none of those that
    # mean something here either.
    private def self.char(text : Bytes, pos : Int32) : Char
      text[pos].unsafe_chr
    end

    private def self.punctuation?(char : Char) : Bool
      char.ascii? && !char.ascii_alphanumeric? && !char.ascii_whitespace? && !char.ascii_control?
    end

    private def self.target(text : Bytes, start : Int32, finish : Int32, image : Bool) : Target
      url = String.new text[start...finish]
      url = HTML.unescape url.gsub(/\\([!-\/:-@\[-`{-~])/, "\\1") if url.matches? /[\\&]/
      Target.new start, finish, url, image
    end
  end
end

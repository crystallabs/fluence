class Fluence::Page < Fluence::File
  # Tells the lines of markdown content apart by the block they belong to,
  # as the renderer sees it.
  module Lines
    # Yields every line of *content* (with its line terminator, so the
    # lines joined reproduce the content) and whether it is code, that is,
    # belongs to a fenced or indented code block. Markdown constructs are
    # only recognized in prose lines.
    def self.each(content : String, document : Markd::Node = Fluence::Markdown.parse(content), &)
      blocks = blocks document
      number = 0
      content.each_line(chomp: false) do |line|
        number += 1
        yield line, blocks[number]? == CODE
      end
    end

    # Yields the byte range of each stretch of text in which markup such as
    # a link can go over several lines: a paragraph or heading, else a line.
    # Code is left out.
    def self.each_text(content : String, document : Markd::Node, &)
      blocks = blocks document
      number = start = pos = 0
      last = nil
      content.each_line(chomp: false) do |line|
        number += 1
        block = blocks[number]?
        if number > 1 && (block.nil? || block != last)
          yield start, pos unless last == CODE
          start = pos
        end
        last = block
        pos += line.bytesize
      end
      yield start, pos if pos > start && last != CODE
    end

    private CODE = 0

    # Line number => id of the paragraph or heading there, or CODE.
    private def self.blocks(document : Markd::Node) : Hash(Int32, Int32)
      ret = {} of Int32 => Int32
      id = CODE
      walker = document.walker
      while event = walker.next
        node, entering = event
        next unless entering
        if node.type.code_block?
          block = CODE
        elsif node.type.paragraph? || node.type.heading?
          block = id += 1
        else
          next
        end
        (node.source_pos[0][0]..node.source_pos[1][0]).each { |line| ret[line] = block }
      end
      ret
    end
  end
end

class Fluence::Page < Fluence::File
  # Walks markdown content line by line, telling code from prose.
  module Lines
    # The opening of a fenced code block: three or more backticks (with none
    # in the rest of the line, or it is inline code) or tildes.
    private FENCE = /\A {0,3}(`{3,}(?=[^`]*\z)|~{3,})/

    # Yields every line of *content* (with its line terminator, so the
    # lines joined reproduce the content) and whether it is code: a line
    # inside a fenced (``` or ~~~) block, the fences themselves, and indented
    # code (four leading spaces). Markdown constructs are only recognized
    # in prose lines.
    def self.each(content : String, &)
      fence = nil
      content.each_line(chomp: false) do |line|
        indented = line.starts_with? "    "
        if fence
          fence = nil if !indented && closes?(line, fence)
          yield line, true
        else
          fence = line.match(FENCE).try &.[1] unless indented
          yield line, indented || !fence.nil?
        end
      end
    end

    # A block is closed by a line of nothing but the character it was
    # opened with, at least as many times.
    private def self.closes?(line : String, fence : String) : Bool
      marker = line.strip
      marker.size >= fence.size && marker.each_char.all?(fence[0])
    end
  end
end

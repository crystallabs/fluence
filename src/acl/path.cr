require "yaml"

class Acl::Path
  include YAML::Serializable

  getter value : String

  @[YAML::Field(ignore: true)]
  getter regex : Regex?

  # The pattern language is just "*" matching anything; every other
  # character, including regex metacharacters such as "." or "(", is
  # taken literally.
  def self.value_to_regex(value : String)
    value_regex = Regex.escape(value).gsub "\\*", ".*"
    Regex.new "\\A#{value_regex}\\z"
  end

  def initialize(@value : String)
    @regex = Acl::Path.value_to_regex @value
  end

  def acl_match?(other_path : String) : Bool
    @regex ||= Acl::Path.value_to_regex @value
    !!@regex.as(Regex).match other_path
  end

  def to_s(io : IO) : Nil
    io << @value
  end

  def size
    # +3 = ".md".size
    @value.includes?("*") ? @value.size : @value.size + 3
  end

  def ==(rhs)
    to_s == rhs.to_s
  end

  {% for op in [">", "<", ">=", "<="] %}
  def {{op.id}}(rhs : Path)
    self.size {{op.id}} rhs.size
  end
  {% end %}
end

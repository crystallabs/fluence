require "./storage"

module Fluence
  # Catalog answers collection-level questions about wiki content — listings,
  # hierarchy, titles, internal-link resolution, and search — by asking the
  # `Storage` directly. It holds no state of its own: there is no cache or
  # index to build, persist, or go stale.
  class Catalog(T)
    getter prefix : String

    def initialize(@prefix : String)
    end

    private def storage : Fluence::Storage
      Fluence::Storage.current
    end

    # All entry names under this catalog's prefix, e.g. ["home", "dir/sub"],
    # or only those below the entry or directory *parent*.
    def names(parent : String = "") : Array(String)
      storage.list(storage_dir(parent)).compact_map { |path| T.storage_path_to_name path }
    end

    private def storage_dir(parent : String) : String
      parent.empty? ? @prefix : "#{@prefix}/#{parent}/"
    end

    # Map of name => display title. For titled content (pages) the title is
    # the first level-1 heading, obtained from storage in one pass; content
    # without one falls back to the last component of its name.
    def titles : Hash(String, String)
      titles names
    end

    # Titles of the given *names* (see `#titles`), for callers that have
    # listed them already; *parent* is the one they were listed with.
    def titles(names : Array(String), parent : String = "") : Hash(String, String)
      heads = T.titled? ? storage.headings(storage_dir(parent)) : {} of String => String
      ret = {} of String => String
      names.each do |name|
        ret[name] = heads[T.new(name).path]? || ::File.basename(name)
      end
      ret
    end

    def [](name : String) : T
      self[name]? || raise Exception.new "Missing: '#{name}'"
    end

    def []?(name : String) : T?
      entry = T.new name
      entry.exists? ? entry.process! : nil
    end

    def [](entry : T) : T
      self[entry.name]
    end

    def []?(entry : T) : T?
      self[entry.name]?
    end

    def children1(page : T)
      children1 page.name
    end

    # Returns the immediate children of *name* ("" for the top level) as
    # `{key => {display_key, entry_or_nil}}`; nil marks a subdirectory level.
    def children1(name : String = "")
      ret = {} of String => {String, T?}
      all = names name
      titles_map = titles all, name
      base = name.empty? ? "" : "#{name}/"
      all.each do |entry|
        key, below, _ = entry.lchop(base).partition('/')
        child = base + key
        if below.empty?
          ret[child] = {key, entry_with_title(entry, titles_map)}
        else
          ret[child] ||= {key, nil}
        end
      end
      ret
    end

    # Resolves an internal link *text* to `{title, url}`: prefers an entry
    # whose title slugifies to the same value, breaking ties by URL closeness
    # to *context*; otherwise links to the not-yet-existing top-level entry.
    def find(text : String, context : T) : {String, String}
      slug = T.title_to_slug text
      titles_map = titles
      matches = titles_map.keys.select { |entry| T.title_to_slug(titles_map[entry]) == slug }
      unless matches.empty?
        best = matches.map { |entry| T.new entry }.reduce do |lhs, rhs|
          Catalog.url_closeness(context.url, lhs.url) >= Catalog.url_closeness(context.url, rhs.url) ? lhs : rhs
        end
        return {titles_map[best.name], best.url}
      end
      {text, "#{context.url_prefix}/#{slug}"}
    end

    # Entries whose title, or the last component of whose name, slugifies
    # to *slug*, ordered by name and carrying their titles.
    def with_slug(slug : String) : Array(T)
      titles_map = titles
      names = titles_map.keys.select do |entry|
        T.title_to_slug(titles_map[entry]) == slug || T.title_to_slug(::File.basename(entry)) == slug
      end
      names.sort.map { |entry| entry_with_title entry, titles_map }
    end

    # Returns names matching *query* (case-insensitive) in their name,
    # title, or content.
    def search(query : String) : Array(String)
      search_entries(query).map &.name
    end

    # Like `#search`, but returns the entries, carrying their titles.
    def search_entries(query : String) : Array(T)
      q = query.downcase
      titles_map = titles
      name_hits = titles_map.keys.select do |entry|
        entry.downcase.includes?(q) || titles_map[entry].downcase.includes?(q)
      end
      content_hits = storage.search(query, @prefix).compact_map { |path| T.storage_path_to_name path }
      (name_hits | content_hits).sort!.map { |name| entry_with_title name, titles_map }
    end

    # Computes the amount of common chars at the beginning of each string
    def self.url_closeness(from : String, to : String)
      from.size.times do |i|
        return i if i >= to.size || from[i] != to[i]
      end
      from.size
    end

    private def entry_with_title(name : String, titles_map : Hash(String, String)) : T
      entry = T.new name
      entry.title = titles_map[name]? || entry.title
      entry
    end
  end
end

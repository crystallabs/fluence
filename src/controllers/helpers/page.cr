module Fluence::Helpers::Page
  # A node of the tree of pages (page menu, sitemap) or of media (sitemap):
  # an entry, a directory level without an entry of its own, or both.
  class TreeNode
    getter name : String
    property title : String
    property? page : Bool
    getter children = [] of TreeNode

    def initialize(@name, @title, @page, @url_prefix : String = Fluence::OPTIONS.pages_prefix)
    end

    def directory? : Bool
      !@children.empty?
    end

    def url : String
      "#{@url_prefix}/#{@name}"
    end

    # Id of the collapsible element holding the children, unique per name
    # (page names contain no "_").
    def dom_id : String
      "tree-" + @name.gsub('/', '_')
    end
  end

  # Builds the tree of the pages the current user may read from the catalog
  # in one pass, siblings ordered by name.
  def page_tree : Array(TreeNode)
    catalog_tree Fluence::PAGES, Fluence::OPTIONS.pages_prefix
  end

  # Likewise for media.
  def media_tree : Array(TreeNode)
    catalog_tree Fluence::MEDIA, Fluence::OPTIONS.media_prefix
  end

  private def catalog_tree(catalog, url_prefix : String) : Array(TreeNode)
    roots = [] of TreeNode
    index = {} of String => TreeNode
    titles = catalog.titles
    user = current_user
    titles.keys.sort!.each do |name|
      next unless Fluence::ACL.permitted?(user, "#{url_prefix}/#{name}", Acl::Perm::Read)
      siblings = roots
      path = ""
      parts = name.split '/'
      parts.each_with_index do |part, i|
        path = i == 0 ? part : "#{path}/#{part}"
        node = index[path]? || begin
          new_node = TreeNode.new path, part, false, url_prefix
          index[path] = new_node
          siblings << new_node
          new_node
        end
        if i == parts.size - 1
          node.page = true
          node.title = titles[name]
        end
        siblings = node.children
      end
    end
    roots
  end

  # Pages of *nodes* in menu order (depth first).
  def flatten_tree(nodes : Array(TreeNode), into = [] of TreeNode) : Array(TreeNode)
    nodes.each do |node|
      into << node if node.page?
      flatten_tree node.children, into
    end
    into
  end

  # The previous page, parent page, and next page of *current* in menu
  # order; nil where there is none.
  def page_neighbours(tree : Array(TreeNode), current : String) : {TreeNode?, TreeNode?, TreeNode?}
    pages = flatten_tree tree
    i = pages.index &.name.==(current)
    prev_page = i && i > 0 ? pages[i - 1] : nil
    next_page = i && i < pages.size - 1 ? pages[i + 1] : nil
    parent = ::File.dirname current
    up_page = parent == "." ? nil : pages.find &.name.==(parent)
    {prev_page, up_page, next_page}
  end

  # Renders *nodes* as a collapsible tree. Branches containing *current*
  # start expanded; with *current* nil (the sitemap) every branch does.
  def add_page_tree(nodes : Array(TreeNode), current : String?)
    String.build do |str| # ameba:disable Lint/UnusedArgument
      Slang.embed("src/views/pages/page_tree.slang", "str")
    end
  end

  # Renders *nodes* (from `media_tree`) as a nested list.
  def add_media(nodes : Array(TreeNode))
    String.build do |str| # ameba:disable Lint/UnusedArgument
      Slang.embed("src/views/pages/media_tree.slang", "str")
    end
  end

  # Renders a unified diff as HTML lines classed by their role
  # (diff-add, diff-del, diff-hunk, diff-meta) for styling in base.css.
  def diff_html(diff : String) : String
    String.build do |b|
      in_hunk = false # past the file headers, where +++ and --- are content
      diff.each_line do |line|
        in_hunk = line.starts_with?("@@") || (in_hunk && !line.starts_with?("diff "))
        css = case
              when !in_hunk && (line.starts_with?("+++") || line.starts_with?("---")) then "diff-meta"
              when line.starts_with?('+')                                             then "diff-add"
              when line.starts_with?('-')                                             then "diff-del"
              when line.starts_with?("@@")                                            then "diff-hunk"
              when line.starts_with?("diff "), line.starts_with?("index ")            then "diff-meta"
              else                                                                         ""
              end
        b << (css.empty? ? "<span>" : %(<span class="#{css}">))
        HTML.escape line, b
        b << "</span>\n"
      end
    end
  end

  # Renders a table of contents (`Fluence::Page::TableOfContent::Toc`) as
  # nested lists of links to the headings' anchors (see
  # `Fluence::Page::TableOfContent::Anchors`). Heading text comes from page
  # content, so it is escaped.
  def add_toc(entries) : String
    anchors = Fluence::Page::TableOfContent.anchors entries
    String.build do |b|
      levels = [] of Int32 # heading levels of the lists currently open
      entries.each_with_index do |(level, text), i|
        if levels.empty? || level > levels.last
          b << "<ol>\n"
          levels << level
        else
          b << "</li>\n"
          while (outer = levels[-2]?) && outer >= level
            b << "</ol></li>\n"
            levels.pop
          end
          levels[-1] = level if level < levels.last
        end
        b << "<li><a href=\"##{anchors[i]}\">" << HTML.escape(text) << "</a>\n"
      end
      levels.each { b << "</li>\n</ol>\n" }
    end
  end
end

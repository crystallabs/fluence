class Fluence::Page < Fluence::File
  # The renaming of a page, alone or with its subpages. The pages and their
  # attachments move in one commit; links are updated in another one, since
  # git recognizes a renamed file by its unchanged content.
  class Renaming
    # Old name => new name.
    getter pages : Hash(String, String)

    # Old name => new name; of attachments. Those of subpages belong to the
    # subpages (see `Page#attachment_paths`).
    getter attachments : Hash(String, String)

    # Whether links to an old name were left in other pages: the user may not
    # write to them, or they are not valid UTF-8.
    getter? links_left = false

    def initialize(page : Page, new_name : String, @subtree : Bool = false)
      @old_name = page.name
      @new_name = Page.new(new_name).name
      names = [@old_name]
      names += Fluence::PAGES.names(@old_name) if @subtree
      @pages = names.to_h { |name| {name, moved(name)} }
      paths = @subtree ? storage.list("media/#{@old_name}/") : page.attachment_paths
      @attachments = paths.map(&.lchop("media/")).to_h { |name| {name, moved(name)} }
    end

    # URLs of everything that is moved, and of where it is moved to.
    def old_urls : Array(String)
      urls pages.keys, attachments.keys
    end

    # :ditto:
    def new_urls : Array(String)
      urls pages.values, attachments.values
    end

    # Moves everything, or raises: `AlreadyExists` if there is something at
    # one of the new names, unless it is to be overwritten. Links in the
    # moved pages are updated so that they lead where they did before; with
    # *intlinks*, those in all other pages the user may write to as well.
    def run!(user : Fluence::User, overwrite = false, intlinks = false)
      check! overwrite
      moves = paths(pages.keys, attachments.keys).zip paths(pages.values, attachments.values)
      along = moves[1..].join { |old_path, new_path| "\n  #{old_path} -> #{new_path}" }
      storage.rename moves, user, "Rename page #{@old_name} -> #{@new_name}#{"\n\nMoved along:#{along}" unless along.empty?}", overwrite
      update_links user, intlinks
    end

    private def storage : Fluence::Storage
      Fluence::Storage.current
    end

    # The new name of a page or attachment.
    private def moved(name : String) : String
      @new_name + name.lchop(@old_name)
    end

    private def paths(page_names : Array(String), attachment_names : Array(String)) : Array(String)
      page_names.map { |name| "pages/#{name}.md" } + attachment_names.map { |name| "media/#{name}" }
    end

    private def urls(page_names : Array(String), attachment_names : Array(String)) : Array(String)
      page_names.map { |name| "#{Fluence::OPTIONS.pages_prefix}/#{name}" } +
        attachment_names.map { |name| "#{Fluence::OPTIONS.media_prefix}/#{name.scrub}" }
    end

    private def check!(overwrite : Bool)
      if @old_name == @new_name
        raise AlreadyExists.new "Old and new name are the same, renaming not possible."
      end
      new_page = Page.new @new_name
      new_page.check_reserved!
      return if overwrite
      taken = pages.values - pages.keys
      taken &= Fluence::PAGES.names(@new_name) + (new_page.exists? ? [@new_name] : [] of String)
      if name = taken.first?
        raise AlreadyExists.new %Q(Destination exists and overwriting was not requested. Do you want to visit the page #{name} instead?)
      end
    end

    private def update_links(user : Fluence::User, intlinks : Bool)
      old_names = pages.invert
      names = pages.values
      names |= Fluence::PAGES.names if intlinks
      @links_left = false
      storage.update names.map { |name| "pages/#{name}.md" }, user, "Update links after renaming page #{@old_name} -> #{@new_name}" do |path, content|
        name = path.lchop("pages/").chomp(".md")
        old_name = old_names[name]?
        text = content.scrub
        next content unless old_name || mentioned? name, text
        updated = InternalLinks.rewrite(text, old_name || name, name) { |link| destination link }
        next content if updated == text
        # A page that is not valid UTF-8 would lose the characters that are not.
        if content.valid_encoding? && (old_name || Fluence::ACL.permitted?(user, "#{Fluence::OPTIONS.pages_prefix}/#{name}", Acl::Perm::Write))
          updated
        else
          @links_left = true
          content
        end
      end
    end

    # Where a link is to lead: links to pages that do not exist yet move
    # along with a subtree.
    private def destination(link : InternalLinks::Destination) : InternalLinks::Destination
      if link.media
        new_name = attachments[link.name]?
      else
        new_name = pages[link.name]?
        new_name ||= moved(link.name) if @subtree && link.name.starts_with?("#{@old_name}/")
      end
      new_name ? link.copy_with(name: new_name) : link
    end

    # Whether the page *name* may have a link to update, without parsing it.
    # All such links contain the last part of the old name in some form,
    # except those of subpages, for which it can be just ".".
    private def mentioned?(name : String, content : String) : Bool
      return true if name.starts_with? "#{@old_name}/"
      content = HTML.unescape content.delete('\\') if content.matches? /[\\&]/
      Page.title_to_slug(URI.decode(content).scrub).includes? ::File.basename(@old_name)
    end
  end
end

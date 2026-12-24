class MediaController < ApplicationController
  # get /media/*path
  def show
    page = Fluence::Media.new params.url["path"]
    acl_permit! :read, page.url
    show_show(page)
  end

  private def show_show(page)
    raise Fluence::Error404.new "Not found: #{page.name}" unless page.exists?

    content = page.read
    type = MIME.from_filename?(page.name) || "application/octet-stream"
    # Without a charset, browsers take text for windows-1252.
    if type.starts_with?("text/") && !type.includes?("charset") && content.valid_encoding?
      type += "; charset=utf-8"
    end
    @env.response.content_type = type
    # Attachments are user-supplied. Anything a browser could execute in
    # the wiki's origin (HTML, SVG, XML, scripts...) must be downloaded
    # rather than displayed, and the declared type must not be sniffed
    # into something else. Browsers still render an attachment-disposed
    # image in an <img> tag, so embedding SVGs in pages keeps working.
    @env.response.headers["X-Content-Type-Options"] = "nosniff"
    unless inline_type? type
      @env.response.headers["Content-Disposition"] = "attachment; filename=\"#{page.title.gsub(/["\\]/, "")}\""
    end
    @env.response.write content.to_slice
  end

  # Media types that browsers display inline without running script
  # from the file.
  INLINE_TYPES = %w[image/png image/jpeg image/gif image/webp image/avif image/bmp
    text/plain application/pdf]

  private def inline_type?(type : String) : Bool
    base = type.split(';')[0].strip.downcase
    INLINE_TYPES.includes?(base) || base.starts_with?("audio/") || base.starts_with?("video/")
  end

  # post /media/*path
  def update
    page = Fluence::Media.new params.url["path"]
    acl_permit! :write, page.url
    if params.body["rename"]?
      update_rename(page)
    elsif params.body["delete"]?
      update_delete(page)
    else
      update_edit(page)
    end
  end

  private def update_rename(main_page)
    new_main_name = params.body["input-page-name"]?.to_s.strip
    unless new_main_name.empty?
      old_name = main_page.name
      old_url = main_page.url
      begin
        # The user must be permitted to write at the destination too.
        new_url = Fluence::Media.new(new_main_name).url
        unless Fluence::ACL.permitted?(current_user, new_url, Acl::Perm::Write)
          flash["danger"] = "You are not permitted to write to '#{new_url}'."
          redirect_to old_url
          return
        end

        main_page.rename! current_user, new_main_name, !!params.body["input-page-overwrite"]?
        flash["success success-#{old_name}"] = "Media #{old_name} has been renamed to #{main_page.name}"
      rescue e : Fluence::Media::AlreadyExists | Fluence::Error
        flash["danger danger-#{main_page.name}"] = e.to_s
        redirect_to old_url
        return
      end
    end
    redirect_to main_page.url
  end

  # Deletes the attachment. Answers JSON ({success} or {success, error})
  # when the client asks for it (Accept: application/json), as the
  # attachment list on a page does; otherwise redirects back to the page
  # the attachment belongs to.
  private def update_delete(media)
    error = nil
    begin
      raise "Missing form field: media-name" if params.body["media-name"]?.to_s.blank?
      media.delete current_user if media.exists?
    rescue e
      error = e.message
    end

    if wants_json?
      @env.response.content_type = "application/json"
      return (error ? {success: false, error: error} : {success: true}).to_json
    end
    if error
      flash["danger danger-#{media.name}"] = error
    else
      flash["success success-#{media.name}"] = "Media #{media.name} has been deleted"
    end
    redirect_to owner_page_url(media)
  end

  # URL of the page an attachment ("<page name>/<file name>") belongs to.
  private def owner_page_url(media) : String
    dir = ::File.dirname media.name
    dir == "." ? Fluence::OPTIONS.homepage : "#{Fluence::OPTIONS.pages_prefix}/#{dir}"
  end

  private def update_edit(page)
    action = page.exists? ? "updated" : "created"
    page.update! current_user, params.body["body"]
    flash["success"] = %Q(Media #{page.name} has been #{action})
    redirect_to page.url
  rescue err
    flash["danger"] = "Error: cannot update #{page.name}, #{err.message}"
    redirect_to page.url
  end

  # post /media/upload
  #
  # Multipart body with a "pagename" field (the page the attachment belongs
  # to) followed by a "file" part. Returns JSON: {success, name, url} or
  # {success, error}. Bodies larger than `Fluence::Options#max_upload_size`
  # are refused with 413: up front when the Content-Length says so, else
  # once that much has been read. The file is stored only after the whole
  # body has been received, so a refused upload leaves nothing behind.
  def upload
    @env.response.content_type = "application/json"
    limit = Fluence::OPTIONS.max_upload_size
    if (length = request.headers["Content-Length"]?.try(&.to_i64?)) && length > limit
      return upload_too_large
    end
    boundary = request.headers["Content-Type"]?.try { |type| MIME::Multipart.parse_boundary type }
    body = request.body
    unless boundary && body
      return {success: false, error: "The upload is not a multipart form."}.to_json
    end

    uses_login_cookies
    tempfile = ::File.tempfile("fluence-upload")
    begin
      body = Fluence::LimitedIO.new(body, limit)
      media, error = receive_upload body, boundary, tempfile
      body.skip_to_end # the epilogue counts towards the limit too
      error ||= store_upload media, tempfile.rewind if media
    ensure
      tempfile.close
      tempfile.delete
    end

    if error
      {success: false, error: error}.to_json
    elsif media
      {success: true, name: media.title, url: media.url}.to_json
    else
      {success: false, error: "No file was uploaded."}.to_json
    end
  rescue Fluence::LimitedIO::TooLarge
    upload_too_large
  rescue HTTP::FormData::Error | MIME::Multipart::Error
    @env.response.status_code = 400
    {success: false, error: "The upload is incomplete or malformed."}.to_json
  end

  # Reads the parts of an upload, copying the (first) file into
  # *tempfile*: the attachment it is to be stored as, or the error that
  # prevents it.
  private def receive_upload(body : IO, boundary : String, tempfile : IO) : {Fluence::Media?, String?}
    pagename = ""
    media = nil
    error = nil
    HTTP::FormData.parse(body, boundary) do |part|
      case part.name
      when "pagename"
        # The page's canonical name and URL are what the permission and
        # the storage location are based on, not the name as typed.
        begin
          page = Fluence::Page.new part.body.gets_to_end
        rescue Fluence::Error403
          error = "Invalid page name."
          next
        end
        pagename = page.name
        unless Fluence::ACL.permitted?(current_user, page.url, Acl::Perm::Write)
          error = "You are not permitted to access this resource (#{page.url}, write)."
        end
      when "file"
        next if error || media
        filename = Fluence::Media.sanitize(part.filename.to_s).strip "/"
        if pagename.empty? || filename.empty?
          error = "Upload is missing the page name or file name."
          next
        end
        begin
          media = Fluence::Media.new "#{pagename}/#{filename}"
          unless Fluence::ACL.permitted?(current_user, media.url, Acl::Perm::Write)
            error = "You are not permitted to access this resource (#{media.url}, write)."
            next
          end
          IO.copy part.body, tempfile
        rescue e : Fluence::Error403
          error = e.message
        end
      end
    end
    error ? {nil, error} : {media, nil}
  end

  # Commits the received file; the error message if that fails.
  private def store_upload(media : Fluence::Media, content : IO) : String?
    media.write current_user, content
    nil
  rescue e : Fluence::Error
    e.message
  end

  private def upload_too_large : String
    @env.response.status_code = 413
    limit = Fluence::OPTIONS.max_upload_size
    {success: false, error: "The upload is larger than the limit of #{limit.humanize_bytes}."}.to_json
  end
end

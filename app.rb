# frozen_string_literal: true

require "digest/sha2"
require "rack/files"
require "roda"
require "securerandom"
require "time"

# Resumable Uploads for HTTP, draft 16 (interop version 11).
# https://www.ietf.org/archive/id/draft-ietf-httpbis-resumable-upload-16.html
class App < Roda
  require_relative "app/http1_no_content"
  require_relative "app/upload_fields"
  require_relative "app/upload_inbox"
  private_constant :HTTP1NoContent

  INBOX = UploadInbox.new(ENV.fetch("UPLOAD_DIR", File.join(__dir__, "uploads")),
    limit: ENV["UPLOAD_MAX_TOTAL_BYTES"]&.then { |value| Integer(value, 10) })
  CHUNK_SIZE = 64 * 1024
  INTEROP_VERSION = "11"
  PROGRESS_INTERVAL_BYTES = 4 * 1024 * 1024
  private_constant :INBOX, :CHUNK_SIZE, :INTEROP_VERSION, :PROGRESS_INTERVAL_BYTES

  # MAX_AGE counts seconds since the last write. MAX_BYTES applies per file.
  MAX_AGE = Integer(ENV.fetch("UPLOAD_MAX_AGE", "86400"), 10)
  MAX_BYTES = ENV["UPLOAD_MAX_BYTES"]&.then { |value| Integer(value, 10) }
  concurrency = Integer(ENV.fetch("UPLOAD_CONCURRENCY", "16"), 10)
  MAX_FIELD_INTEGER = 999_999_999_999_999
  raise ArgumentError, "Invalid UPLOAD_MAX_AGE" unless MAX_AGE.between?(1, MAX_FIELD_INTEGER)
  raise ArgumentError, "Invalid UPLOAD_MAX_BYTES" if MAX_BYTES && !MAX_BYTES.between?(1, MAX_FIELD_INTEGER)
  raise ArgumentError, "UPLOAD_CONCURRENCY must be positive" unless concurrency.positive?
  PATCH_MEDIA_TYPE = "application/partial-upload"
  OFFSET_MISMATCH_TYPE = "https://iana.org/assignments/http-problem-types#mismatching-upload-offset"
  private_constant :MAX_FIELD_INTEGER, :MAX_AGE, :MAX_BYTES, :PATCH_MEDIA_TYPE, :OFFSET_MISMATCH_TYPE

  plugin :render, escape: true, assume_fixed_locals: true, template_opts: {
    scope_class: self, freeze: true, chain_appends: true,
    extract_fixed_locals: true, default_fixed_locals: "()",
    skip_compiled_encoding_detection: true
  }

  plugin :plain_hash_response_headers
  headers = {"x-content-type-options" => "nosniff", "x-frame-options" => "DENY"}.freeze
  # Rack::Files bypasses Roda's default headers.
  public_files = Rack::Files.new("public", headers)

  # Hash the same CSS we embed so the first paint needs no stylesheet request.
  stylesheet = File.read("public/css/app.css", universal_newline: true).freeze
  # A shared prefix also versions relative imports between ES modules.
  digest = Digest::SHA256.new << stylesheet
  Dir["public/{images/*.svg,js/*.js}"].each { |path| digest << path << File.binread(path) }
  asset_version = digest.hexdigest[0, 16].freeze
  asset_root = "/assets/#{asset_version}".freeze
  cached_files = Rack::Files.new("public", headers.merge("cache-control" => "public, max-age=31536000, immutable"))

  policy = [
    "default-src 'none'", "script-src 'self'", "style-src 'sha256-#{Digest::SHA256.base64digest(stylesheet)}'",
    "img-src 'self'", "connect-src 'self'", "form-action 'self'", "base-uri 'none'",
    "frame-ancestors 'none'", "require-trusted-types-for 'script'"
  ].join("; ").freeze
  plugin :default_headers, headers.merge(
    "content-security-policy" => policy,
    "cross-origin-opener-policy" => "same-origin"
  )

  plugin :not_allowed
  plugin :head
  plugin :halt
  plugin :hooks
  plugin :json
  plugin :request_headers
  plugin :symbol_matchers

  symbol_matcher :upload_id, UploadInbox::UPLOAD_ID, segment: true

  after do |result|
    next unless result
    result[1]["date"] = Time.now.httpdate
    next unless result[0] == 204 || result[0] == 304

    incoming = request.env["protocol.http.request"]
    if defined?(Async::HTTP::Protocol::HTTP1::Request) && incoming.is_a?(Async::HTTP::Protocol::HTTP1::Request)
      incoming.connection.extend(HTTP1NoContent)
    end
  end

  route do |request|
    request.halt(501) unless %w[GET HEAD POST PUT PATCH DELETE OPTIONS TRACE CONNECT].include?(request.request_method)
    if request.options? && request.path_info == "*"
      response["allow"] = "GET, HEAD, OPTIONS, POST, PATCH, DELETE"
      request.halt(204)
    end

    request.root do
      check_preconditions
      @page_title = "Ravel"
      @asset_root = asset_root
      @stylesheet = stylesheet
      @max_bytes = MAX_BYTES
      @concurrency = concurrency
      view "index"
    end

    request.on "upload" do
      response["cache-control"] = "no-store"
      INBOX.check_staging_directory
      request.is do
        response["upload-limit"] = upload_limits
        request.options do
          response["allow"] = "OPTIONS, POST"
          request.halt(204)
        end

        request.post do
          response["upload-complete"] = "?0"
          create_upload
        end
      end

      # Another tab may have finished the upload.
      request.is :upload_id, "partial" do |id|
        request.options do
          response["allow"] = "OPTIONS, DELETE"
          request.halt(204)
        end
        request.delete do
          with_upload(id) do |_file, state|
            check_preconditions(exists: !state.complete, modified: state.modified_at)
            INBOX.discard_partial(id) unless state.complete
            request.halt(204)
          end
        end
      end

      request.is :upload_id do |id|
        response["upload-complete"] = "?0" if request.patch?
        with_upload(id) do |file, state|
          request.options do
            response["allow"] = "GET, HEAD, OPTIONS, PATCH, DELETE"
            response["accept-patch"] = PATCH_MEDIA_TYPE
            request.halt(204)
          end
          request.get { show_upload(state) }
          request.patch { append_upload(file, id:, state:) }
          request.delete do
            check_preconditions(modified: state.modified_at)
            state.complete ? INBOX.delete_completed(id, file) : INBOX.discard_partial(id)
            request.halt(204)
          end
        end
      end
    rescue UploadInbox::InvalidPath, Errno::ENAMETOOLONG, Errno::ELOOP, Errno::ENOTDIR
      request.halt(422)
    rescue UploadInbox::Full, Errno::ENOSPC, Errno::EDQUOT
      request.halt(507)
    end

    request.on("assets", asset_version) { serve_asset(cached_files) }
    serve_asset(public_files)
  end

  private

  # Evaluate preconditions before Rack selects a byte range.
  def serve_asset(files)
    path = Rack::Utils.unescape_path(request.remaining_path)
    request.halt(400) unless Rack::Utils.valid_path?(path)
    path = File.join(files.root, Rack::Utils.clean_path_info(path))
    info = begin
      File.stat(path)
    rescue SystemCallError
      request.halt(404)
    end
    request.halt(404) unless info.file? && File.readable?(path)
    unless request.get? || request.head?
      response["allow"] = "GET, HEAD, OPTIONS"
      request.halt(request.options? ? 204 : 405)
    end

    modified = info.mtime
    check_preconditions(modified:)
    request.delete_header("HTTP_IF_MODIFIED_SINCE")
    check_range(modified) if request.headers["Range"]
    request.halt(files.serving(request, path))
  end

  # Rack treats nonnumeric range bounds as zero.
  def check_range(modified)
    range = request.headers["Range"]
    if request.head? || (request.headers["If-Range"] && http_date("If-Range") != modified.to_i)
      request.delete_header("HTTP_RANGE")
    elsif /\Abytes=(?:\d+-\d*|-\d+)(?:[ \t]*,[ \t]*(?:\d+-\d*|-\d+))*\z/i.match?(range)
      request.set_header("HTTP_RANGE", range.downcase)
    else
      request.delete_header("HTTP_RANGE")
    end
  end

  # max-age is the time left in seconds.
  def upload_limits(age: MAX_AGE)
    limits = MAX_BYTES ? "max-size=#{MAX_BYTES}" : "min-size=0"
    "#{limits}, max-age=#{age}"
  end

  # POST can carry none, part or all of the file.
  def create_upload
    complete = upload_complete?
    length = upload_length(offset: 0, complete:)
    check_preconditions(exists: false)
    id = SecureRandom.uuid
    relative_path = INBOX.upload_path(request.headers["Upload-Path"], id)
    INBOX.sweep_expired(max_age: MAX_AGE)
    INBOX.create_partial(id, length:, relative_path:) do |file|
      append_body(file, id:, length:, complete:, relative_path:)
    end
  end

  def show_upload(state)
    check_preconditions(modified: state.modified_at)
    response["accept-patch"] = PATCH_MEDIA_TYPE
    response["upload-length"] = state.length.to_s if state.length
    upload_response(204, complete: state.complete, offset: state.offset)
  end

  def append_upload(file, id:, state:)
    if request.headers["Content-Encoding"]
      response["accept-encoding"] = "identity"
      request.halt(415)
    end
    response["accept-patch"] = PATCH_MEDIA_TYPE
    request.halt(415) unless request.content_type.to_s.partition(";").first.strip.casecmp?(PATCH_MEDIA_TYPE)
    offset = requested_offset
    complete = upload_complete?
    return offset_mismatch(expected: state.offset, provided: offset) unless state.offset == offset
    return replay_upload(state, id:, complete:) if state.complete

    length = upload_length(offset:, complete:, id:, saved: state.length)
    check_preconditions(modified: state.modified_at)
    relative_path = state.relative_path
    additional = (length && !state.length) ? length - offset : 0
    INBOX.reserve(additional) do
      INBOX.write_checkpoint(id, length:, offset:, relative_path:) if length && !state.length
    end
    append_body(file, id:, length:, offset:, complete:, relative_path:)
  end

  # An empty final PATCH replays a lost response.
  def replay_upload(state, id:, complete:)
    check_preconditions(modified: state.modified_at)
    send_continue unless request.content_length
    if request.content_length.to_i.positive? || request.body&.read(1)
      INBOX.retire_completed(id)
      request.halt(400)
    end
    length = upload_integer("Upload-Length")
    request.halt(400) if length && length != state.offset
    request.halt(409) unless complete
    created_upload(id, complete: true, offset: state.offset)
  end

  UploadState = Data.define(:offset, :length, :complete, :relative_path, :modified_at)
  private_constant :UploadState

  # Return 503 for busy or moved files to avoid blocking Falcon's event loop.
  def with_upload(id)
    file = open_upload(id)
    begin
      upload_busy unless file.flock(File::LOCK_EX | File::LOCK_NB) && File.identical?(file, file.path)
      yield file, upload_state(id, file)
    ensure
      file.close
    end
  end

  def upload_busy
    response["retry-after"] = "1"
    request.halt(503)
  end

  def upload_state(id, file)
    info = file.stat
    offset = info.size
    modified_at = info.mtime
    if file.path != INBOX.part_path(id)
      # A concurrent request may have retired just the URL before we locked.
      missing_upload unless INBOX.completed?(id)
      INBOX.recover_publication(id, file) if info.nlink > 1
      return UploadState.new(offset:, length: offset, complete: true, relative_path: nil, modified_at:)
    end

    # Another process may have published between opening and locking the file.
    upload_busy if info.nlink > 1
    remaining = (modified_at + MAX_AGE - Time.now).ceil
    if remaining <= 0
      INBOX.discard_partial(id)
      missing_upload
    end
    response["upload-limit"] = upload_limits(age: remaining) unless request.options?
    unless request.delete?
      length, relative_path = INBOX.restore_checkpoint(id, offset:)
      unless relative_path
        INBOX.discard_partial(id)
        missing_upload
      end
    end
    UploadState.new(offset:, length:, complete: false, relative_path:, modified_at:)
  end

  def open_upload(id)
    begin
      file = File.open(INBOX.part_path(id), File::WRONLY | File::APPEND | File::NOFOLLOW, binmode: true)
      return file if file.stat.nlink == 1
      # A crash between publication and unlinking the staging name must
      # never leave a published file open for further appends.
      file.close
    rescue Errno::ENOENT
      # Only the receipt remains after successful publication.
    end
    INBOX.open_completed(id)
  rescue Errno::ENOENT
    missing_upload
  end

  def missing_upload
    check_preconditions(exists: false) if request.delete?
    request.halt(request.delete? ? 204 : 404)
  end

  # Without ETags, only "*" matches an existing resource (RFC 9110 §13.2).
  def check_preconditions(exists: true, modified: nil)
    if_match = request.headers["If-Match"]
    request.halt(412) if if_match && !(exists && if_match.strip == "*")
    return unless exists

    unless if_match
      since = http_date("If-Unmodified-Since")
      request.halt(412) if modified && since && modified.to_i > since
    end

    if (if_none_match = request.headers["If-None-Match"])
      request.halt((request.get? || request.head?) ? 304 : 412) if if_none_match.strip == "*"
    elsif modified && (request.get? || request.head?)
      since = http_date("If-Modified-Since")
      request.halt(304) if since && modified.to_i <= since
    end
  end

  def http_date(name)
    value = request.headers[name]
    Time.httpdate(value).to_i if value
  rescue ArgumentError
    nil
  end

  # Saved, declared and final lengths must agree.
  def upload_length(offset:, complete:, id: nil, saved: nil)
    declared = upload_integer("Upload-Length")
    end_offset = offset + request.content_length.to_i if request.content_length
    length = saved || declared || (end_offset if complete)
    check_size(size: end_offset || offset, length:, id:)
    request.halt(413) if MAX_BYTES && length && length > MAX_BYTES
    request.halt(400) if saved && declared && saved != declared
    request.halt(400) if complete && end_offset && end_offset != length
    length
  end

  # Discard uploads that exceed the size limit or declared length.
  def check_size(size:, length:, id:)
    if size > (MAX_BYTES || MAX_FIELD_INTEGER)
      INBOX.discard_partial(id) if id
      request.halt(413)
    end
    if length && size > length
      INBOX.discard_partial(id) if id
      request.halt(400)
    end
  end

  # Falcon can yield available bytes immediately. Other Rack inputs can
  # enumerate by line, so use bounded reads into a reusable binary string.
  def each_chunk
    input = request.body
    return unless input
    if input.respond_to?(:read_partial)
      while (chunk = input.read_partial(CHUNK_SIZE))
        yield chunk
      end
    else
      buffer = "".b
      while (chunk = input.read(CHUNK_SIZE, buffer))
        yield chunk
      end
    end
  end

  # Check the running total even without Content-Length.
  def append_body(file, id:, length:, complete:, relative_path:, offset: 0)
    start_offset = offset
    saved_offset = offset
    counter = INBOX.open_counter unless length
    send_continue
    progress = progress_request
    send_progress(progress, field: "location", value: "/upload/#{id}") if progress && request.post?
    each_chunk do |chunk|
      offset += chunk.bytesize
      check_size(size: offset, length:, id:)
      INBOX.write(file, chunk, counter:)
      if progress && offset - saved_offset >= PROGRESS_INTERVAL_BYTES
        file.flush
        INBOX.write_checkpoint(id, length:, offset:, relative_path:)
        send_progress(progress, field: "upload-offset", value: offset.to_s)
        saved_offset = offset
      end
    end
    if request.content_length && offset - start_offset != request.content_length.to_i
      request.halt(400)
    end
    file.flush if offset > saved_offset
    if complete
      request.halt(400) if length && offset != length
      # A streamed final request can reveal the length only at EOF.
      INBOX.write_checkpoint(id, length: offset, offset:, relative_path:) unless length
      INBOX.publish(file, id, relative_path)
    elsif offset > start_offset
      INBOX.write_checkpoint(id, length:, offset:, relative_path:) if offset > saved_offset
      response["upload-limit"] = upload_limits
    end
    return created_upload(id, complete:, offset:) if request.post? || complete
    upload_response(204, complete:, offset:)
  ensure
    counter&.close
  end

  # A final PATCH returns the original POST result (draft 16 §8.2).
  def created_upload(id, complete:, offset:)
    response["location"] = "/upload/#{id}"
    upload_response(201, complete:, offset:)
  end

  def upload_integer(name) = UploadFields.integer(request.headers[name])

  def requested_offset = upload_integer("Upload-Offset") || request.halt(400)

  def upload_complete?
    complete = UploadFields.boolean(request.headers["Upload-Complete"])
    request.halt(400) if complete.nil?
    complete
  end

  # Return nil so Roda leaves the response body empty.
  def upload_response(status, complete:, offset:)
    response.status = status
    response["upload-complete"] = complete ? "?1" : "?0"
    response["upload-offset"] = offset.to_s
    nil
  end

  def offset_mismatch(expected:, provided:)
    response.status = 409
    response["upload-offset"] = expected.to_s
    response["content-type"] = "application/problem+json"
    {type: OFFSET_MISMATCH_TYPE, title: "Upload offset mismatch", status: 409,
     "expected-offset": expected, "provided-offset": provided}
  end

  # A 104 does not satisfy Expect: 100-continue (draft 16 §12).
  def send_continue
    return if request.env["SERVER_PROTOCOL"] == "HTTP/1.0"
    return unless request.headers["Expect"]&.split(",")&.any? { |value| value.strip.casecmp?("100-continue") }
    return if request.content_length == "0"

    request.env["protocol.http.request"]&.send_interim_response(100, [])
  end

  def progress_request
    return if request.env["SERVER_PROTOCOL"] == "HTTP/1.0"
    return unless upload_integer("Upload-Draft-Interop-Version") == INTEROP_VERSION.to_i
    request.env["protocol.http.request"]
  end

  # The first 104 on POST gives the upload URL. Later 104s report progress.
  def send_progress(progress_request, field:, value:)
    headers = [[field, value], ["upload-draft-interop-version", INTEROP_VERSION], ["upload-limit", upload_limits]]
    progress_request.send_interim_response(104, headers)
  end
end

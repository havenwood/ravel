# frozen_string_literal: true

require "async/http/protocol/http1"
require "protocol/http/request"
require "protocol/rack/input"
require "rack"
require "rack/lint"
require "rack/mock"
require "stringio"
require "tmpdir"
require_relative "helper"

class AppTest < Minitest::Test
  UPLOAD_METHODS = %w[DELETE GET HEAD OPTIONS PATCH].freeze
  PATCH_MEDIA_TYPE = "application/partial-upload"

  UPLOAD_DIR = ENV.fetch("UPLOAD_DIR")
  RAW_APP = Rack::Builder.parse_file(File.expand_path("../config.ru", __dir__))
  APP = Rack::Lint.new(RAW_APP)

  def setup
    @client = Rack::MockRequest.new(APP)
  end

  def test_upload_page
    page = @client.get("/")
    assert_equal 200, page.status
    assert_includes page.body, "<title>Ravel · Upload files</title>"
    assert_includes page.body, "<h1>Ravel</h1>"
    assert_match %r{<p id="upload-fallback">[^<]+JavaScript}, page.body
    assert_match %r{<form\b[^>]*aria-label="Upload files"[^>]*inert}, page.body
    assert_match %r{<form\b[^>]*action="/upload"}, page.body
    assert_match %r{<fieldset id="queue">\s*<legend [^>]+>Selected files</legend>}, page.body
    assert_includes page.body, 'data-concurrency="16"'
    stylesheet = page.body[%r{<style>(.+?)</style>}m, 1]
    assert_equal File.read("public/css/app.css", universal_newline: true), stylesheet
    assert_includes page["content-security-policy"], "style-src 'sha256-#{Digest::SHA256.base64digest(stylesheet)}'"
    assert_includes page["content-security-policy"], "require-trusted-types-for 'script'"
    assert_equal "same-origin", page["cross-origin-opener-policy"]
    assert_includes page["content-security-policy"], "connect-src 'self'"
    assert_includes page["content-security-policy"], "frame-ancestors 'none'"
  end

  def test_the_page_and_relative_imports_share_one_versioned_asset_path
    html = @client.get("/").body
    prefix = html[%r{src="(/assets/\h{16})/js/app\.js"}, 1]
    refute_nil prefix
    assert_includes html, %(src="#{prefix}/images/folder.svg")
    assert_includes html, %(href="#{prefix}/images/folder.svg")
    assert_includes html, %(srcset="#{prefix}/images/folder.svg#moving")
    %w[app files uploads upload-fields].each do |name|
      assert_includes html, %(rel="modulepreload" href="#{prefix}/js/#{name}.js")
    end
    %w[/images/folder.svg /js/app.js /js/files.js /js/uploads.js /js/upload-fields.js].each do |path|
      versioned = @client.get("#{prefix}#{path}")
      assert_equal 200, versioned.status
      assert_equal "public, max-age=31536000, immutable", versioned["cache-control"]
      assert_equal File.binread("public#{path}"), versioned.body.b
      assert_nil @client.get(path)["cache-control"]
    end
    assert_equal 404, @client.get("/assets/old/js/app.js").status
  end

  def test_head_matches_get_without_sending_the_body
    %w[/ /js/app.js /css/app.css /images/folder.svg].each do |path|
      get = @client.get(path)
      head = @client.head(path)
      assert_equal 200, get.status, path
      assert_equal 200, head.status, path
      assert_empty head.body, path
      assert_equal get.body.bytesize.to_s, head["content-length"], path
      assert_equal get["content-type"], head["content-type"], path
      assert_equal "nosniff", head["x-content-type-options"], path
    end
  end

  def test_method_matching_distinguishes_uploads_from_unknown_paths
    assert_allowed @client.get("/upload"), %w[OPTIONS POST], status: 405
    assert_allowed @client.post(create_upload), UPLOAD_METHODS, status: 405
    assert_allowed @client.post("/js/app.js"), %w[GET HEAD OPTIONS], status: 405
    assert_allowed @client.options("/js/app.js"), %w[GET HEAD OPTIONS], status: 204
    assert_equal 405, @client.put("/").status
    assert_equal 404, @client.get("/upload/invalid").status
    assert_equal 404, @client.put("/missing").status
    assert_equal 501, @client.request("UNKNOWN", "/upload").status
  end

  def test_conditional_page_and_asset_requests
    %w[/ /js/app.js].each do |path|
      response = @client.get(path, "HTTP_IF_NONE_MATCH" => "*")
      assert_equal 304, response.status
      assert_empty response.body
      assert_nil response["content-length"]
      assert_equal 412, @client.head(path, "HTTP_IF_MATCH" => '"unknown"').status
    end
    asset = "/js/app.js"
    since = {"HTTP_IF_MODIFIED_SINCE" => @client.get(asset)["last-modified"]}
    assert_equal 304, @client.get(asset, since).status
    assert_equal 200, @client.get(asset, since.merge("HTTP_IF_NONE_MATCH" => '"other"')).status
  end

  def test_only_get_serves_matching_byte_ranges
    asset = "/js/app.js"
    range = {"HTTP_RANGE" => "bytes=0-1"}
    partial = @client.get(asset, range)
    assert_equal 206, partial.status
    assert_equal File.binread("public#{asset}", 2), partial.body
    assert_equal 206, @client.get(asset, "HTTP_RANGE" => "Bytes=0-1").status
    assert_equal 200, @client.get(asset, "HTTP_RANGE" => "bytes=bad-range").status
    assert_equal 200, @client.head(asset, range).status
    assert_equal 200, @client.get(asset, range.merge("HTTP_IF_RANGE" => '"unknown"')).status
    assert_equal 416, @client.get(asset, "HTTP_RANGE" => "bytes=99999999-").status
  end

  def test_allowed_methods_follow_the_upload_state
    url = create_upload(body: "abc", complete: "?1")
    options = @client.options(url)
    assert_allowed options, UPLOAD_METHODS, status: 204
    assert_equal PATCH_MEDIA_TYPE, options["accept-patch"]
    assert_allowed @client.put(url), UPLOAD_METHODS, status: 405
    assert_equal 415, @client.patch(url).status
    assert_equal 204, @client.delete(url).status
    assert_equal 404, @client.put(url).status
    assert_equal 404, @client.patch(url).status
    assert_equal 404, @client.options(url).status
  end

  def test_limits_are_advertised_before_uploading
    server = @client.options("/", "PATH_INFO" => "*")
    assert_equal 204, server.status
    assert_nil server["upload-limit"]
    response = @client.options("/upload")
    assert_allowed response, %w[OPTIONS POST], status: 204
    assert_equal %w[max-age=3600 max-size=16], response["upload-limit"].split(", ").sort
  end

  def test_discovery_and_get_match_the_upload_resource
    url = create_upload(body: "abc", length: 5)
    options = @client.options(url)
    assert_allowed options, UPLOAD_METHODS, status: 204
    assert_equal PATCH_MEDIA_TYPE, options["accept-patch"]
    assert_nil options["upload-limit"]
    %w[GET HEAD].each do |method|
      response = assert_state(url, method:, offset: 3, complete: "?0")
      assert_equal "5", response["upload-length"], method
    end
  end

  def test_structured_items_ignore_valid_parameters
    url = create_upload(complete: "?0; future", length: '03;note="a,b;c"')
    assert_equal "3", @client.head(url)["upload-length"]
    offset = '-0;flag=?1;binary=:YQ==:;text=%"%c3%a9";date=@0;scale=0.5;token=a/b'
    assert_equal 201, append(url, body: "abc", offset:, complete: "?1;ok").status
    assert_state url, offset: 3, complete: "?1"
  end

  def test_malformed_length_is_ignored_but_malformed_offsets_are_rejected
    url = create_upload(body: "ab", length: "1, 2")
    assert_nil @client.head(url)["upload-length"]
    ["2,", "2;bad=", "2;q=:a:", '2;x="unfinished', '2;x=%"%ff"', "0" * 16].each do |offset|
      assert_equal 400, append(url, body: "cd", offset:).status, offset
    end
    assert_state url, offset: 2, complete: "?0"
  end

  def test_unsupported_patch_responses_distinguish_encoding_and_media_type
    url = create_upload
    ["text/plain", "#{PATCH_MEDIA_TYPE}, text/plain"].each do |type|
      media = append(url, body: "a", offset: 0, headers: {"CONTENT_TYPE" => type})
      assert_equal 415, media.status, type
      assert_equal PATCH_MEDIA_TYPE, media["accept-patch"]
      assert_nil media["accept-encoding"]
    end
    encoded = append(url, body: "a", offset: 0, headers: {"HTTP_CONTENT_ENCODING" => "gzip"})
    assert_equal 415, encoded.status
    assert_equal "identity", encoded["accept-encoding"]
    assert_state url, offset: 0, complete: "?0"
  end

  def test_preconditions_protect_existing_uploads
    url = create_upload(body: "a")
    assert_equal 304, @client.head(url, "HTTP_IF_NONE_MATCH" => "*").status
    assert_equal 412, append(url, body: "b", offset: 1, headers: {"HTTP_IF_NONE_MATCH" => "*"}).status
    assert_equal 412, @client.delete(url, "HTTP_IF_MATCH" => '"unknown"').status
    assert_state url, offset: 1, complete: "?0"
    assert_equal 204, @client.delete(url, "HTTP_IF_MATCH" => "*").status
    assert_equal 412, @client.delete(url, "HTTP_IF_MATCH" => "*").status
  end

  def test_normal_request_errors_take_precedence_over_conditions
    url = create_upload(body: "a")
    headers = {"HTTP_IF_MATCH" => '"unknown"'}
    assert_equal 204, @client.options(url, headers).status
    assert_equal 409, append(url, body: "b", offset: 0, headers:).status
    assert_equal 400, append(url, body: "b", offset: 1, length: 3, headers:).status
    assert_equal 413, append(url, body: "b", offset: 1, complete: "?0", length: 17, headers:).status
    assert_equal 412, append(url, body: "b", offset: 1, headers:).status
    state = assert_state(url, offset: 1, complete: "?0")
    assert_nil state["upload-length"]
  end

  def test_conditional_delete_treats_expired_uploads_as_absent
    url = create_upload
    old = Time.now - 7200
    File.utime(old, old, "#{staging_prefix(url)}.part")
    assert_equal 412, @client.delete(url, "HTTP_IF_MATCH" => "*").status
    assert_equal 204, @client.delete(url).status
  end

  def test_modification_dates_and_entity_tag_precedence
    url = create_upload(body: "a")
    old = {"HTTP_IF_UNMODIFIED_SINCE" => Time.at(0).httpdate}
    assert_equal 412, append(url, body: "b", offset: 1, headers: old).status
    assert_equal 412, @client.delete(url, old).status
    assert_equal 204, @client.head(url, old.merge("HTTP_IF_MATCH" => "*")).status
    assert_state url, offset: 1, complete: "?0"
  end

  def test_lost_state_never_reports_an_earlier_offset
    url = create_upload(body: "abc")
    File.truncate("#{staging_prefix(url)}.part", 1)
    assert_removed url
    assert_equal 404, append(url, body: "def", offset: 1).status
    other = create_upload(body: "a", length: 5)
    File.write("#{staging_prefix(other)}.length", "corrupt")
    assert_removed other
    missing = create_upload(body: "a", length: 5)
    File.delete("#{staging_prefix(missing)}.length")
    assert_removed missing
  end

  def test_changed_completed_size_retires_the_url_without_removing_the_file
    url = create_upload(body: "abc", complete: "?1")
    File.truncate(published_path(url), 1)
    assert_equal 404, @client.head(url).status
    File.write(published_path(url), "abc")
    assert_equal 404, @client.head(url).status
    assert_equal 204, @client.delete(url).status
    assert_equal "abc", File.read(published_path(url))
  end

  def test_folder_upload_publishes_only_after_resume_and_keeps_the_url
    name = "trip%20photos%2Fcaf%C3%A9%2B%25.jpg"
    url = create_upload(body: "ab", length: 4, headers: {"HTTP_UPLOAD_PATH" => name})
    target = File.join(UPLOAD_DIR, "trip photos", "café+%.jpg")
    refute_path_exists target
    assert_equal 201, append(url, offset: 2, body: "cd", headers: {"HTTP_UPLOAD_PATH" => "changed"}).status
    assert_equal "abcd", File.binread(target)
    assert_state url, method: "GET", offset: 4, complete: "?1"
    assert_equal 404, @client.get("/uploads/#{name}").status
    assert_equal 201, append(url, offset: 4).status
    assert_equal 204, @client.delete("#{url}/partial").status
    assert_path_exists target
    assert_equal 204, @client.delete(url).status
    refute_path_exists target
    assert_removed url
  end

  def test_duplicate_names_keep_both_files_and_delete_only_the_original
    headers = {"HTTP_UPLOAD_PATH" => "doc.txt"}
    original = create_upload(body: "one", complete: "?1", headers:)
    other = create_upload(body: "two", complete: "?1", headers:)
    target = File.join(UPLOAD_DIR, "doc.txt")
    duplicate = File.join(UPLOAD_DIR, "doc (2).txt")
    assert_equal "one", File.binread(target)
    assert_equal "two", File.binread(duplicate)
    File.rename(duplicate, target)
    assert_equal 204, @client.delete(original).status
    assert_equal "two", File.binread(target)
    assert_equal 404, @client.head(other).status
  end

  def test_full_disk_during_receipt_write_leaves_one_resumable_upload
    url = create_upload(length: 3, headers: {"HTTP_UPLOAD_PATH" => "retry.txt"})
    destination = File.join(UPLOAD_DIR, "retry.txt")
    disk_full = TracePoint.new(:c_call) do |call|
      raise Errno::ENOSPC if call.self == File && call.method_id == :write
    end
    result = disk_full.enable(target_thread: Thread.current) { append(url, body: "abc", offset: 0) }
    assert_equal 507, result.status
    refute_path_exists destination
    assert_state url, offset: 3, complete: "?0"
    assert_equal 201, append(url, offset: 3).status
    assert_equal "abc", File.binread(destination)
    refute_path_exists File.join(UPLOAD_DIR, "retry (2).txt")
  end

  def test_interrupted_publication_recovers_without_resurrecting_a_deleted_file
    url = create_upload(body: "abc", complete: "?1")
    # Recreate the window between linking the destination and removing staging.
    File.link(published_path(url), "#{staging_prefix(url)}.part")
    File.write("#{staging_prefix(url)}.length", "3:3")
    assert_state url, offset: 3, complete: "?1"
    assert_equal 201, append(url, offset: 3).status
    assert_equal 204, @client.delete("#{url}/partial").status
    assert_equal "abc", File.binread(published_path(url))
    assert_equal 204, @client.delete(url).status
    assert_removed url
  end

  def test_invalid_paths_are_rejected_before_upload
    names = ["", "/abs", "%2Fabs", "..%2Ffile", "a/./file", "a//file", "a/", "%00", "%FF",
      "a%5Cb", ".PARTIAL/id", "C%3A/file", "%2", "a/%0Afile"]
    names.each do |name|
      response = @client.post("/upload", "HTTP_UPLOAD_COMPLETE" => "?0", "HTTP_UPLOAD_PATH" => name)
      assert_equal 422, response.status, name
      assert_nil response["location"]
    end
  end

  def test_symlinks_added_while_uploading_cannot_redirect_publication
    url = create_upload(headers: {"HTTP_UPLOAD_PATH" => "swapped/file"})
    Dir.mktmpdir do |outside|
      File.symlink(outside, File.join(UPLOAD_DIR, "swapped"))
      assert_equal 422, append(url, body: "a", offset: 0).status
      refute_path_exists File.join(outside, "file")
    end
    assert_equal 204, @client.delete("#{url}/partial").status
  end

  def test_dangling_symlink_reserves_its_name_without_redirecting_the_upload
    target = File.join(UPLOAD_DIR, "taken.txt")
    File.symlink("absent.txt", target)
    url = create_upload(body: "abc", complete: "?1", headers: {"HTTP_UPLOAD_PATH" => "taken.txt"})
    assert_equal "absent.txt", File.readlink(target)
    refute_path_exists target
    assert_equal "abc", File.read(File.join(UPLOAD_DIR, "taken (2).txt"))
    assert_state url, offset: 3, complete: "?1"
  end

  def test_empty_post_then_binary_patch
    url = create_upload(length: 4)
    assert_state url, offset: 0, complete: "?0"
    bytes = "\x00\xff\r\n".b
    result = append(url, body: bytes, offset: 0)
    assert_equal 201, result.status
    assert_equal url, result["location"]
    assert_equal "?1", result["upload-complete"]
    assert_equal "4", result["upload-offset"]
    assert_state url, offset: 4, complete: "?1"
    assert_equal bytes, File.binread(published_path(url))
    refute_path_exists "#{staging_prefix(url)}.part"
  end

  def test_declared_length_survives_partial_requests
    url = create_upload(body: "ab", length: 6)
    assert_equal 204, append(url, body: "cd", offset: 2, complete: "?0").status
    assert_equal 400, append(url, body: "e", offset: 4).status
    assert_state url, offset: 4, complete: "?0"
    assert_equal 201, append(url, body: "ef", offset: 4).status
    assert_equal "abcdef", File.binread(published_path(url))
  end

  def test_a_final_stream_records_its_length_even_if_publication_fails
    url = create_upload(body: "a", headers: {"HTTP_UPLOAD_PATH" => "blocked/file"})
    File.symlink(UPLOAD_DIR, File.join(UPLOAD_DIR, "blocked"))
    assert_equal 422, append_stream(url, body: "bc", offset: 1).status
    state = assert_state url, offset: 3, complete: "?0"
    assert_equal "3", state["upload-length"]
    assert_equal 400, append(url, offset: 3, body: "d").status
    assert_removed url
  end

  def test_conflicting_length_does_not_replace_the_original
    url = create_upload(body: "abc", length: 5)
    response = append(url, body: "d", offset: 3, length: 4)
    assert_equal 400, response.status
    assert_equal "?0", response["upload-complete"]
    assert_state url, offset: 3, complete: "?0"
    assert_equal 201, append(url, body: "de", offset: 3).status
    refute_path_exists "#{staging_prefix(url)}.length"
  end

  def test_overrun_deactivates_the_upload_even_without_content_length
    url = create_upload(body: "ab", length: 3)
    response = append_stream(url, body: "cd", offset: 2, complete: "?0")
    assert_equal 400, response.status
    assert_equal "?0", response["upload-complete"]
    assert_removed url
  end

  def test_size_limit_applies_to_declared_and_streamed_bytes
    response = @client.post("/upload", "HTTP_UPLOAD_COMPLETE" => "?0", "HTTP_UPLOAD_LENGTH" => "17")
    assert_equal 413, response.status
    assert_nil response["location"]
    assert_equal 413, @client.post("/upload", "HTTP_UPLOAD_COMPLETE" => "?1", :input => "a" * 17).status

    url = create_upload(body: "a" * 16)
    assert_equal 413, append_stream(url, body: "b", offset: 16).status
    assert_removed url
  end

  def test_expiration_only_removes_partial_uploads
    partial = create_upload(body: "a", length: 3)
    finished = create_upload(body: "abc", complete: "?1")
    old = Time.now - 7200
    File.utime(old, old, "#{staging_prefix(partial)}.part", published_path(finished))
    assert_removed partial
    assert_state finished, offset: 3, complete: "?1"
  end

  def test_complete_post_including_empty_file
    ["", "whole file"].each do |body|
      url = create_upload(body:, complete: "?1")
      assert_state url, offset: body.bytesize, complete: "?1"
      assert_equal 400, append(url, body: "extra", offset: body.bytesize).status
      assert_equal 404, @client.head(url).status
      assert_equal body, File.binread(published_path(url))
    end
  end

  def test_short_body_keeps_only_the_bytes_received
    url = create_upload
    response = append(url, offset: 0, body: "ab", headers: {"CONTENT_LENGTH" => "3"})
    assert_equal 400, response.status
    assert_state url, offset: 2, complete: "?0"
    assert_equal 201, append(url, offset: 2, body: "c").status
    assert_equal "abc", File.binread(published_path(url))
  end

  def test_falcon_streams_available_chunks_without_waiting_for_a_full_read
    body = Protocol::HTTP::Body::Readable.new
    def body.read
      @chunks ||= ["abc".b, "def".b]
      @chunks.shift
    end
    input = Protocol::Rack::Input.new(body)
    def input.read(*) = raise("unexpected full read")
    def input.each(*) = raise("unbounded chunk")

    def input.read_partial(size)
      raise "unbounded read" unless size.between?(1, 65_536)
      super
    end

    # Rack::Lint hides Socketry's read_partial extension.
    client = Rack::MockRequest.new(RAW_APP)
    result = client.post("/upload", "rack.input" => input, "HTTP_UPLOAD_COMPLETE" => "?1")
    assert_equal 201, result.status
    assert_equal "abcdef", File.binread(published_path(result["location"]))
  end

  def test_rack_reads_are_bounded_and_reuse_the_same_buffer
    input = StringIO.new("abcdefgh")
    def input.read(length, buffer)
      raise "unbounded read" unless length.between?(1, 65_536)
      @buffer ||= buffer
      raise "new buffer" unless @buffer.equal?(buffer)
      super(2, buffer)
    end

    def input.each = raise("line iteration")

    url = create_upload(body: input, complete: "?1")
    assert_equal "abcdefgh", File.binread(published_path(url))
  end

  def test_interrupted_append_resumes_from_bytes_already_written
    url = create_upload(body: "abc")
    input = StringIO.new("defghi")
    def input.read(_length, buffer)
      raise EOFError unless pos.zero?
      super(3, buffer)
    end

    assert_raises(EOFError) { append(url, body: input, offset: 3) }
    assert_state url, offset: 6, complete: "?0"
    assert_equal "abcdef", File.binread("#{staging_prefix(url)}.part")
    assert_equal 201, append(url, body: "ghi", offset: 6).status
    assert_equal "abcdefghi", File.binread(published_path(url))
  end

  def test_stale_offset_returns_a_recoverable_problem
    url = create_upload(body: "abc")
    result = append(url, body: "duplicate", offset: 0)
    assert_equal 409, result.status
    assert_equal "3", result["upload-offset"]
    assert_equal "?0", result["upload-complete"]
    assert_equal "application/problem+json", result["content-type"]
    problem = JSON.parse(result.body)
    assert_equal "https://iana.org/assignments/http-problem-types#mismatching-upload-offset", problem["type"]
    assert_equal 409, problem["status"]
    assert_equal 3, problem["expected-offset"]
    assert_equal 0, problem["provided-offset"]
    assert_equal 201, append(url, body: "def", offset: 3).status
    assert_equal "abcdef", File.binread(published_path(url))
  end

  def test_busy_upload_asks_clients_to_retry_without_changing_the_file
    url = create_upload(body: "abc")
    File.open("#{staging_prefix(url)}.part", "ab") do |file|
      file.flock(File::LOCK_EX)
      [@client.head(url), append(url, body: "other", offset: 3), @client.delete(url)].each do |response|
        assert_equal 503, response.status
        assert_equal "1", response["retry-after"]
        assert_nil response["upload-offset"]
      end
    end
    assert_state url, offset: 3, complete: "?0"
  end

  def test_invalid_headers_leave_the_upload_unchanged
    assert_equal 400, @client.post("/upload").status
    url = create_upload
    missing_offset = @client.patch(url, "CONTENT_TYPE" => PATCH_MEDIA_TYPE, "HTTP_UPLOAD_COMPLETE" => "?1")
    assert_equal 400, missing_offset.status
    assert_equal 400, append(url, body: "bad", offset: -1).status
    assert_equal 400, append(url, body: "bad", offset: 0, complete: "true").status
    assert_state url, offset: 0, complete: "?0"
  end

  def test_delete_is_idempotent_for_partial_and_completed_files
    %w[?0 ?1].each do |complete|
      url = create_upload(body: "abc", complete:, length: 3)
      2.times { assert_equal 204, @client.delete(url).status }
      assert_removed url
      assert_equal 404, append(url, body: "def", offset: 3).status
    end
  end

  def test_clearing_the_queue_discards_only_unfinished_uploads
    url = create_upload(body: "abc")
    partial = "#{url}/partial"
    assert_allowed @client.options(partial), %w[DELETE OPTIONS], status: 204
    assert_allowed @client.get(partial), %w[DELETE OPTIONS], status: 405
    assert_equal 412, @client.delete(partial, "HTTP_IF_NONE_MATCH" => "*").status
    2.times { assert_equal 204, @client.delete(partial).status }
    assert_removed url
  end

  def test_cancellation_retry_preserves_a_file_completed_in_another_tab
    url = create_upload(body: "abc")
    partial = "#{url}/partial"
    File.open("#{staging_prefix(url)}.part", "ab") do |file|
      file.flock(File::LOCK_EX)
      assert_equal 503, @client.delete(partial).status
    end
    assert_equal 201, append(url, body: "def", offset: 3).status
    assert_equal 412, @client.delete(partial, "HTTP_IF_MATCH" => "*").status
    assert_equal 204, @client.delete(partial).status
    assert_equal "abcdef", File.binread(published_path(url))
  end

  def test_uploads_and_state_are_private
    url = create_upload(body: "abc")
    assert_equal 0o700, File.stat(File.dirname(published_path(url))).mode & 0o777
    assert_equal 0o600, File.stat("#{staging_prefix(url)}.part").mode & 0o777
    assert_equal 0o600, File.stat("#{staging_prefix(url)}.length").mode & 0o777
    assert_equal 201, append(url, body: "def", offset: 3).status
    assert_equal 0o600, File.stat(published_path(url)).mode & 0o777
  end

  def test_interim_response_announces_the_location_before_reading_the_body
    input = StringIO.new("abc")
    responses = []
    headers = interim_headers do |status, fields|
      assert_equal 0, input.pos
      responses << [status, fields.to_h]
    end
    url = create_upload(body: input, headers:)
    assert_equal [104], responses.map(&:first)
    fields = responses.first.last
    assert_equal url, fields["location"]
    assert_equal "11", fields["upload-draft-interop-version"]
    assert_includes fields["upload-limit"], "max-size=16"
  end

  def test_continue_precedes_announcement_and_skips_rejected_requests
    statuses = []
    headers = interim_headers { |status| statuses << status }
    headers["HTTP_EXPECT"] = "100-Continue"
    url = create_upload(body: "abc", headers:)
    assert_equal [100, 104], statuses

    assert_equal 409, append(url, body: "abc", offset: 0, headers:).status
    assert_equal [100, 104], statuses
    response = append(url, body: "d", offset: 3, complete: "?0", headers:)
    assert_equal 204, response.status
    assert_empty response.body
    assert_equal [100, 104, 100], statuses

    headers["HTTP_EXPECT"] = "100-continue"
    assert_equal 201, append(url, body: "ef", offset: 4, headers:).status
    assert_equal [100, 104, 100, 100], statuses
  end

  def test_http1_framing_on_a_reused_connection
    wire = StringIO.new
    connection = Async::HTTP::Protocol::HTTP1::Connection.new(wire, "HTTP/1.1")
    [["OPTIONS", "/upload", 204], ["GET", "/", 304], ["GET", "/missing", 404]].each do |method, path, status|
      connection.open!
      connection.receive_end_stream!
      incoming = Async::HTTP::Protocol::HTTP1::Request.new(connection, "http", "localhost",
        method, path, "HTTP/1.1", Protocol::HTTP::Headers.new, nil)
      result = @client.request(method, path, "protocol.http.request" => incoming, "HTTP_IF_NONE_MATCH" => "*")
      assert_equal status, result.status
      assert_equal result["date"], Time.httpdate(result["date"]).httpdate
      connection.write_response(incoming.version, result.status, {})
      connection.write_body(incoming.version, nil)
      assert_predicate connection, :idle?
    end
    assert_equal ["HTTP/1.1 204 No Content", "HTTP/1.1 304 Not Modified", "HTTP/1.1 404 Not Found\r\ncontent-length: 0"],
      wire.string.split("\r\n\r\n")
  end

  def test_replaying_an_empty_final_patch_never_appends_again
    url = create_upload(body: "abc", complete: "?1")
    assert_equal 409, append(url, offset: 2).status
    assert_equal 409, append(url, offset: 3, complete: "?0").status
    assert_equal 400, append(url, offset: 3, length: 4).status
    assert_equal 201, append(url, offset: 3, body: nil).status
    response = append(url, offset: 3, body: "")
    assert_equal 201, response.status
    assert_equal url, response["location"]
    assert_equal "?1", response["upload-complete"]
    assert_equal "abc", File.binread(published_path(url))
  end

  def test_overrun_after_completion_retires_only_the_upload_url
    [true, false].each do |stream|
      url = create_upload(body: "abc", complete: "?1")
      response = if stream
        append_stream(url, offset: 3, body: "extra")
      else
        append(url, offset: 3, body: "extra", length: 8, complete: "?0")
      end
      assert_equal 400, response.status
      assert_equal "?0", response["upload-complete"]
      assert_equal 404, @client.head(url).status
      assert_equal 404, append(url, offset: 3).status
      assert_equal "abc", File.read(published_path(url))
    end
  end

  def test_interim_responses_require_compatible_versions
    headers = interim_headers { flunk "Unexpected interim response" }
    version = "HTTP_UPLOAD_DRAFT_INTEROP_VERSION"
    create_upload(body: "abc", headers: headers.except(version))
    create_upload(body: "abc", headers: headers.merge(version => "10"))
    legacy = headers.merge("HTTP_EXPECT" => "100-continue", :http_version => "HTTP/1.0")
    create_upload(body: "abc", headers: legacy)
  end

  private

  def interim_headers(&block)
    request = Protocol::HTTP::Request.new
    request.on_interim_response(&block)
    {"protocol.http.request" => request, "HTTP_UPLOAD_DRAFT_INTEROP_VERSION" => "11"}
  end

  def create_upload(body: "", length: nil, complete: "?0", headers: {})
    headers = headers.merge("HTTP_UPLOAD_LENGTH" => length.to_s) if length
    response = @client.post("/upload", "HTTP_UPLOAD_COMPLETE" => complete, :input => body, **headers)
    assert_equal 201, response.status
    assert_match %r{\A/upload/\h{8}(-\h{4}){3}-\h{12}\z}, response["location"]
    response["location"]
  end

  def append(url, offset:, body: "", length: nil, complete: "?1", headers: {})
    headers = headers.merge("HTTP_UPLOAD_LENGTH" => length.to_s) if length
    @client.patch(url, "CONTENT_TYPE" => PATCH_MEDIA_TYPE,
      "HTTP_UPLOAD_OFFSET" => offset.to_s, "HTTP_UPLOAD_COMPLETE" => complete, :input => body, **headers)
  end

  # Use a pipe so Rack can't infer Content-Length.
  def append_stream(url, body:, **options)
    IO.pipe do |reader, writer|
      writer.write(body)
      writer.close
      append(url, body: reader.binmode, **options)
    end
  end

  def assert_removed(url)
    assert_equal 404, @client.head(url).status
    refute_path_exists published_path(url)
    refute_path_exists "#{staging_prefix(url)}.part"
    refute_path_exists "#{staging_prefix(url)}.length"
  end

  def assert_allowed(response, methods, status:)
    assert_equal status, response.status
    assert_equal methods, response["allow"].split(", ").sort
  end

  def assert_state(url, offset:, complete:, method: "HEAD")
    response = @client.request(method, url)
    assert_equal 204, response.status, method
    assert_empty response.body, method
    assert_nil response["content-length"], method
    assert_equal "no-store", response["cache-control"]
    assert_equal offset.to_s, response["upload-offset"]
    assert_equal complete, response["upload-complete"]
    response
  end

  def published_path(url) = File.join(UPLOAD_DIR, File.basename(url))
  def staging_prefix(url) = File.join(UPLOAD_DIR, ".partial", File.basename(url))
end

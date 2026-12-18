# frozen_string_literal: true

# protocol-http1 0.41.1 adds Content-Length: 0 to empty responses.
# Falcon reuses connections, so suppress it per response for 204 and 304 (RFC 9110 §8.6).
module App::HTTP1NoContent
  def write_response(version, status, ...)
    @omit_content_length = status == 204 || status == 304
    super
  end

  def write_empty_body(body = nil)
    return super unless @omit_content_length

    write_stream("\r\n")
    flush_stream
    body&.close
    send_end_stream!
  end
end

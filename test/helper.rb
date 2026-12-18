# frozen_string_literal: true

require "fileutils"
require "minitest/autorun"
require "minitest/hell"
require "minitest/pride"
require "minitest/proveit"
require "tmpdir"

Minitest::Test.prove_it!

inbox = Dir.mktmpdir("ravel-uploads")
settings = {
  "UPLOAD_DIR" => inbox,
  "UPLOAD_MAX_BYTES" => "16",
  "UPLOAD_MAX_AGE" => "3600",
  "UPLOAD_MAX_TOTAL_BYTES" => nil,
  "UPLOAD_CONCURRENCY" => nil
}
previous = settings.keys.to_h { |key| [key, ENV[key]] }
Minitest.after_run do
  ENV.update(previous)
  FileUtils.remove_entry(inbox)
end
ENV.update(settings)

require_relative "../app"

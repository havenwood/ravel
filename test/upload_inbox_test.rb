# frozen_string_literal: true

require "securerandom"
require "tmpdir"
require_relative "helper"

class UploadInboxTest < Minitest::Test
  def test_upload_path_decodes_the_header_or_defaults_to_the_id
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root)
      assert_equal "trip/café.jpg", inbox.upload_path("trip%2Fcaf%C3%A9.jpg", "photo")
      assert_equal "photo", inbox.upload_path(nil, "photo")
    end
  end

  def test_unreadable_receipts_behave_like_missing_uploads
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root)
      ["", "1:2", "1:2\n", "1:2\n\xff".b].each do |record|
        File.binwrite(File.join(inbox.partial, "photo.done"), record)
        assert_raises(Errno::ENOENT) { inbox.open_completed("photo") }
      end
    end
  end

  def test_restoring_a_checkpoint_advances_only_to_bytes_on_disk
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root)
      inbox.write_checkpoint("photo", length: 6, offset: 2, relative_path: "trip/café.jpg")
      assert_equal [6, "trip/café.jpg"], inbox.restore_checkpoint("photo", offset: 4)
      assert_nil inbox.restore_checkpoint("photo", offset: 3)
      assert_nil inbox.restore_checkpoint("photo", offset: 7)
      assert_nil inbox.restore_checkpoint("missing", offset: 0)
    end
  end

  def test_failed_initial_checkpoint_does_not_leave_an_unreachable_partial
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root)
      checkpoint = File.join(inbox.partial, "photo.length")
      Dir.mkdir(checkpoint)
      assert_raises(Errno::EISDIR) do
        inbox.create_partial("photo", length: 3, relative_path: "photo.jpg") { flunk }
      end
      refute_path_exists inbox.part_path("photo")
      refute_path_exists "#{checkpoint}.new"
    end
  end

  def test_legacy_checkpoints_without_a_path_keep_the_upload_id
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root)
      path = File.join(inbox.partial, "legacy.length")
      File.write(path, "8")
      assert_equal [8, "legacy"], inbox.restore_checkpoint("legacy", offset: 2)
      assert_equal "8:2\nlegacy", File.read(path)
      File.write(path, ":3")
      assert_equal [nil, "legacy"], inbox.restore_checkpoint("legacy", offset: 3)
    end
  end

  def test_unreadable_checkpoint_data_is_never_treated_as_a_fresh_upload
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root)
      ["", "\nfile", "\xff".b, ":", "4:", "-1:0", "4:5", "1" * 16].each do |record|
        File.binwrite(File.join(inbox.partial, "corrupt.length"), record)
        assert_nil inbox.restore_checkpoint("corrupt", offset: 0), record.inspect
      end
    end
  end

  def test_interrupted_publication_counts_only_the_published_bytes
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root, limit: 5)
      File.write(inbox.part_path("photo"), "abc")
      inbox.write_checkpoint("photo", length: 3, offset: 3, relative_path: "photo.jpg")
      File.open(inbox.part_path("photo"), "rb") { |file| inbox.publish(file, "photo", "photo.jpg") }
      File.link(File.join(root, "photo.jpg"), inbox.part_path("photo"))
      assert_equal 2, inbox.reserve(2) { 2 }
      assert_raises(App::UploadInbox::Full) { inbox.reserve(3) { flunk } }
    end
  end

  def test_quota_counts_files_reservations_and_unknown_length_streams
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root, limit: 10)
      Dir.mkdir(File.join(root, "album"))
      File.write(File.join(root, "album", "old"), "abc")
      File.write(inbox.part_path("known"), "d")
      inbox.reserve(4) { inbox.write_checkpoint("known", length: 5, offset: 1, relative_path: "known") }

      with_stream(inbox) do |file, counter|
        inbox.write(file, "ef", counter:)
        assert_raises(App::UploadInbox::Full) { inbox.write(file, "g", counter:) }
        assert_equal 2, file.size
        inbox.discard_partial("known")
        assert_equal 5, inbox.reserve(5) { 5 }
      end
    end
  end

  def test_quota_counts_partial_bytes_even_without_a_checkpoint
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root, limit: 5)
      File.write(inbox.part_path("orphan"), "abcd")
      assert_equal 1, inbox.reserve(1) { 1 }
      assert_raises(App::UploadInbox::Full) { inbox.reserve(2) { flunk } }
    end
  end

  def test_concurrent_reservations_cannot_overbook_the_inbox
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root, limit: 8)
      workers = 8.times.map do |index|
        Thread.new do
          id = index.to_s
          File.write(inbox.part_path(id), "")
          inbox.reserve(4) { inbox.write_checkpoint(id, length: 4, offset: 0, relative_path: id) }
          true
        rescue App::UploadInbox::Full
          false
        end
      end
      assert_equal 2, workers.map(&:value).count(true)
    end
  end

  def test_streams_share_quota_with_declared_uploads_and_reclaim_released_space
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root, limit: 10)
      other = App::UploadInbox.new(root, limit: 10)
      with_stream(inbox) do |file, counter|
        inbox.reserve(0) { inbox.write_checkpoint("stream", length: nil, offset: 0, relative_path: "stream") }
        inbox.write(file, "abc", counter:)
        File.write(other.part_path("declared"), "")
        other.reserve(5) { other.write_checkpoint("declared", length: 5, offset: 0, relative_path: "declared") }
        inbox.write(file, "de", counter:)
        assert_equal "10\n", File.read(counter.path)
        assert_raises(App::UploadInbox::Full) { inbox.write(file, "f", counter:) }
        other.discard_partial("declared")
        inbox.write(file, "fghij", counter:)
        assert_equal 10, file.size
      end
    end
  end

  def test_streams_recount_after_an_interrupted_quota_update
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root, limit: 5)
      File.write(File.join(root, "old"), "abcd")
      with_stream(inbox) do |file, counter|
        assert_raises(App::UploadInbox::Full) { inbox.write(file, "xy", counter:) }
        File.write(counter.path, "0")
        assert_raises(App::UploadInbox::Full) { inbox.write(file, "xy", counter:) }
        assert_equal 0, file.size
      end
    end
  end

  def test_each_request_rechecks_files_added_outside_ravel
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root, limit: 4)
      inbox.reserve(0) { nil }
      File.write(File.join(root, "added"), "abc")
      assert_raises(App::UploadInbox::Full) { inbox.reserve(2) { flunk } }
    end
  end

  def test_inbox_cannot_be_public_or_use_symlinks_for_staging
    assert_raises(ArgumentError) { App::UploadInbox.new("public") }
    Dir.mktmpdir do |root|
      File.symlink(root, File.join(root, ".partial"))
      assert_raises(App::UploadInbox::InvalidPath) { App::UploadInbox.new(root) }
    end
  end

  def test_sweep_removes_expired_files_and_skips_busy_uploads
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root)
      expired = SecureRandom.uuid
      active = SecureRandom.uuid
      inbox.create_partial(expired, length: 1, relative_path: "old") { nil }
      inbox.create_partial(active, length: 1, relative_path: "busy") do |file|
        File.utime(0, 0, file.path, inbox.part_path(expired))
        assert inbox.sweep_expired(max_age: 3600)
        refute_path_exists inbox.part_path(expired)
        refute_path_exists File.join(inbox.partial, "#{expired}.length")
        assert_path_exists file.path
      end
      refute inbox.sweep_expired(max_age: 3600)
      assert_path_exists inbox.part_path(active)
    end
  end

  def test_workers_claim_each_sweep_once
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root)
      2.times do
        workers = 8.times.map { Thread.new { inbox.sweep_expired(max_age: 3600) } }
        assert_equal 1, workers.map(&:value).count(true)
        File.utime(0, 0, File.join(inbox.partial, ".sweep"))
      end
    end
  end

  def test_long_duplicate_names_keep_the_extension_and_valid_utf8
    Dir.mktmpdir do |root|
      inbox = App::UploadInbox.new(root)
      name = "#{"é" * 125}.txt"
      File.write(File.join(root, name), "one")
      File.open(inbox.part_path("second"), "wb") do |file|
        file.write("two")
        file.flush
        inbox.publish(file, "second", name)
      end
      duplicate = Dir.children(root).find { |entry| entry.end_with?(" (2).txt") }
      assert_predicate duplicate, :valid_encoding?
      assert_operator duplicate.bytesize, :<=, 255
      assert_equal "two", File.binread(File.join(root, duplicate))
    end
  end

  private

  def with_stream(inbox)
    inbox.open_counter do |counter|
      File.open(inbox.part_path("stream"), "wb") { |file| yield file, counter }
    end
  end
end

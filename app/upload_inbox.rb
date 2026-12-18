# frozen_string_literal: true

require "fileutils"
require "rack/utils"

class App::UploadInbox
  class InvalidPath < StandardError; end
  class Full < StandardError; end

  UPLOAD_ID = /\h{8}-\h{4}-\h{4}-\h{4}-\h{12}/
  RECORD_WRITE_MODE = File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW
  private_constant :RECORD_WRITE_MODE

  attr_reader :partial

  def initialize(root, limit: nil)
    @limit = limit
    raise ArgumentError, "Invalid UPLOAD_MAX_TOTAL_BYTES" if limit && !limit.positive?
    raise ArgumentError, "Invalid UPLOAD_DIR" if root.empty? || File.symlink?(File.expand_path(root))

    FileUtils.mkdir_p(root, mode: 0o700)
    @root = File.realpath(root)
    public_dir = File.realpath("public")
    if inside?(@root, public_dir) || inside?(public_dir, @root)
      raise ArgumentError, "UPLOAD_DIR must be separate from public/"
    end

    @partial = File.join(@root, ".partial")
    @staging_stat = directory_stat(@partial, create: true)
    @usage_path = File.join(@partial, ".usage")
    @sweep_path = File.join(@partial, ".sweep")
    File.open(@partial, File::RDONLY | File::NOFOLLOW) { |directory| directory.chmod(0o700) }
  end

  def check_staging_directory
    info = File.lstat(@partial)
    raise InvalidPath unless info.directory? && staging_directory?(info)
  rescue Errno::ENOENT
    raise InvalidPath
  end

  def upload_path(header, id)
    return id unless header
    raise InvalidPath if !header.ascii_only? || header.match?(/%(?!\h{2})/)
    relative_path = Rack::Utils.unescape_path(header).force_encoding(Encoding::UTF_8)
    destination(relative_path)
    relative_path
  end

  def part_path(id) = File.join(@partial, "#{id}.part")

  # Scan at most once a minute and recheck expired files under lock.
  def sweep_expired(max_age:)
    now = Time.now
    return false unless claim_sweep(before: now - 60)

    cutoff = now - max_age
    Dir.each_child(@partial) do |name|
      next unless /\A#{UPLOAD_ID}\.part\z/o.match?(name)
      path = File.join(@partial, name)
      info = File.lstat(path)
      next unless info.file? && info.mtime <= cutoff

      File.open(path, File::RDONLY | File::NOFOLLOW) do |file|
        next unless file.flock(File::LOCK_EX | File::LOCK_NB) && file.mtime <= cutoff
        discard_partial(name.delete_suffix(".part")) if File.identical?(file, path)
      end
    rescue Errno::ENOENT
      next
    end
    true
  end

  def create_partial(id, length:, relative_path:)
    File.open(part_path(id), "wbx", 0o600) do |file|
      begin
        file.flock(File::LOCK_EX)
        reserve(length || 0) { write_checkpoint(id, length:, offset: 0, relative_path:) }
      rescue SystemCallError
        # Only the initial checkpoint is required to make the upload resumable.
        File.unlink(file.path)
        raise
      end
      yield file
    rescue Full
      discard_partial(id)
      raise
    end
  end

  def discard_partial(id)
    # A failed link may have left a receipt. A published link still needs it.
    FileUtils.rm_f(receipt_path(id)) if File.lstat(part_path(id)).nlink == 1
    remove_staging_files(id)
  end

  # An atomic rename keeps readers from seeing partial records.
  def write_checkpoint(id, length:, offset:, relative_path:)
    path = checkpoint_path(id)
    temporary = "#{path}.new"
    File.write(temporary, "#{length}:#{offset}\n#{relative_path}", mode: RECORD_WRITE_MODE, perm: 0o600)
    File.rename(temporary, path)
  rescue SystemCallError
    FileUtils.rm_f(temporary)
    raise
  end

  # Never roll back an acknowledged offset. Older records store only the length.
  def restore_checkpoint(id, offset:)
    record = read_record(checkpoint_path(id))
    return unless record.valid_encoding?
    sizes, relative_path = record.split("\n", 2)
    return if sizes.nil? || sizes.empty?
    match = /\A(?<length>\d{1,15})?(?::(?<offset>\d{1,15}))?\z/.match(sizes)
    return unless match

    length = match[:length]&.to_i
    saved_offset = match[:offset].to_i
    return if offset < saved_offset || (length && offset > length)

    relative_path ||= id
    write_checkpoint(id, length:, offset:, relative_path:) if offset > saved_offset
    [length, relative_path]
  rescue Errno::ENOENT
    nil
  end

  # Each stream owns its descriptor. Only hold the lock while charging and writing.
  def open_counter(&block)
    File.open(@usage_path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600, &block) if @limit
  end

  # Start each request with a fresh count. During streaming the locked
  # counter includes other writers' reservations. Recount before refusing
  # space so deletions and interrupted writes never strand capacity.
  def reserve(bytes, counter: nil)
    return yield unless @limit

    with_quota_lock(counter) do |usage|
      used = cached_bytes(usage) if counter
      used = stored_bytes(@root) + pending_bytes if !used || used + bytes > @limit
      raise Full if used + bytes > @limit

      # Charge before writing. An interrupted record lacks its terminator.
      usage.rewind
      usage.truncate(0)
      usage.write("#{used + bytes}\n")
      usage.flush
      yield
    end
  end

  def write(file, chunk, counter:)
    return file.write(chunk) unless counter

    reserve(chunk.bytesize, counter:) do
      file.write(chunk)
      file.flush
    end
  end

  # Prepare the receipt first so running out of space cannot expose a file
  # that is still open for appends. link never overwrites an existing name.
  def publish(file, id, relative_path)
    with_quota_lock do
      check_staging_directory
      raise InvalidPath unless File.identical?(file, part_path(id))
      link_upload(file, id, destination(relative_path, create: true))
      remove_staging_files(id)
    end
  end

  # The receipt and destination survived a crash before staging was removed.
  def recover_publication(id, file)
    remove_staging_files(id) if File.identical?(file, part_path(id))
  end

  def open_completed(id)
    receipt = read_record(receipt_path(id))
    raise Errno::ENOENT unless receipt.valid_encoding?
    signature, relative_path = receipt.split("\n", 2)
    raise Errno::ENOENT if relative_path.nil? || relative_path.empty?

    path = destination(relative_path)
    info = File.lstat(path)
    unless info.file? && signature == file_signature(info)
      retire_completed(id)
      raise Errno::ENOENT
    end

    file = File.open(path, File::RDONLY | File::NOFOLLOW, binmode: true)
    return file if signature == file_signature(file.stat)

    file.close
    raise Errno::ENOENT
  end

  # An overrun invalidates the URL, even when the file is already published.
  def retire_completed(id) = File.unlink(receipt_path(id))

  def completed?(id) = File.exist?(receipt_path(id))

  def delete_completed(id, file)
    raise InvalidPath unless File.identical?(file, file.path) && File.lstat(file.path).file?
    File.unlink(file.path)
    retire_completed(id)
  end

  private

  def claim_sweep(before:)
    begin
      return false if File.lstat(@sweep_path).mtime > before
    rescue Errno::ENOENT
      File.write(@sweep_path, "", mode: "wx", perm: 0o600)
      return true
    end

    File.open(@sweep_path, File::WRONLY | File::NOFOLLOW) do |marker|
      return false unless marker.flock(File::LOCK_EX | File::LOCK_NB) && marker.mtime <= before
      marker.truncate(0)
      true
    end
  rescue Errno::EEXIST
    false
  end

  def checkpoint_path(id) = File.join(@partial, "#{id}.length")

  def remove_staging_files(id)
    File.unlink(part_path(id))
    FileUtils.rm_f(checkpoint_path(id))
  end

  def read_record(path, bytes: 8192)
    File.open(path, File::RDONLY | File::NOFOLLOW) do |file|
      (file.read(bytes) || "".b).force_encoding(Encoding::UTF_8)
    end
  end

  # Compare actual directories, including case aliases on macOS.
  def inside?(directory, parent)
    loop do
      return true if File.identical?(directory, parent)
      return false if directory == "/"
      directory = File.dirname(directory)
    end
  end

  def link_upload(file, id, path)
    number = 1
    loop do
      candidate = (number == 1) ? path : numbered_path(path, number)
      number += 1
      next if File.exist?(candidate)
      relative_path = candidate.delete_prefix("#{@root}/")
      receipt = "#{file_signature(file.stat)}\n#{relative_path}"
      File.write(receipt_path(id), receipt, mode: RECORD_WRITE_MODE, perm: 0o600)
      File.link(file.path, candidate)
      break
    rescue Errno::EEXIST
      next
    end
  end

  def numbered_path(path, number)
    name = File.basename(path)
    extension = File.extname(name)
    suffix = " (#{number})"
    extension = "" if extension.bytesize + suffix.bytesize >= 255
    stem = name.delete_suffix(extension)
    stem = stem.byteslice(0, 255 - suffix.bytesize - extension.bytesize).scrub("")
    File.join(File.dirname(path), "#{stem}#{suffix}#{extension}")
  end

  def receipt_path(id) = File.join(@partial, "#{id}.done")

  def file_signature(info) = "#{info.dev}:#{info.ino}:#{info.size}"

  def staging_directory?(info)
    info.ino == @staging_stat.ino && info.dev == @staging_stat.dev
  end

  def directory_stat(path, create:)
    info = begin
      File.lstat(path)
    rescue Errno::ENOENT
      return unless create
      begin
        Dir.mkdir(path, 0o700)
      rescue Errno::EEXIST
        # A concurrent upload created this entry. Validate it below.
      end
      File.lstat(path)
    end
    raise InvalidPath unless info.directory?
    info
  end

  def destination(relative_path, create: false)
    raise InvalidPath unless relative_path&.valid_encoding? && !relative_path.empty?
    raise InvalidPath if relative_path.bytesize > 4096 || relative_path.match?(/[\\:[:cntrl:]]/)
    parts = relative_path.split("/", -1)
    raise InvalidPath if parts.length > 128 || parts.first.casecmp?(".partial")
    raise InvalidPath if parts.any? { |part| part.empty? || part == "." || part == ".." || part.bytesize > 255 }

    parts.pop
    directory = @root
    parts.each do |part|
      directory = File.join(directory, part)
      info = directory_stat(directory, create:)
      break unless info
      raise InvalidPath if staging_directory?(info)
    end
    File.join(@root, relative_path)
  end

  def cached_bytes(usage)
    record = usage.pread(32, 0)
    record.to_i if record.match?(/\A\d+\n\z/)
  rescue EOFError
    nil
  end

  # Serialize quota accounting with publication across Falcon processes.
  # Never wait on the network while holding this lock.
  def with_quota_lock(counter = nil)
    usage = counter || open_counter
    return yield unless usage

    sleep(0.001) until usage.flock(File::LOCK_EX | File::LOCK_NB)
    yield usage
  ensure
    counter ? counter.flock(File::LOCK_UN) : usage&.close
  end

  def stored_bytes(directory)
    total = 0
    Dir.each_child(directory) do |name|
      path = File.join(directory, name)
      info = File.lstat(path)
      if info.directory?
        total += stored_bytes(path) unless staging_directory?(info)
      elsif info.file?
        total += info.size
      end
    rescue Errno::ENOENT
      next
    end
    total
  end

  def pending_bytes
    total = 0
    Dir.each_child(@partial) do |name|
      next unless name.end_with?(".part")
      path = File.join(@partial, name)
      info = File.lstat(path)
      next if info.nlink > 1 # Already counted at the published path.
      checkpoint = checkpoint_path(name.delete_suffix(".part"))
      total += [info.size, reserved_length(checkpoint)].max
    rescue Errno::ENOENT
      next
    end
    total
  end

  def reserved_length(checkpoint)
    read_record(checkpoint, bytes: 15).to_i
  rescue Errno::ENOENT
    0
  end
end

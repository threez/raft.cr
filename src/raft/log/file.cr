require "digest/crc32"
require "./disk_worker"

# On-disk log storage backend with crash recovery.
#
# Stores log entries in an append-only binary file (`log.bin`), metadata in
# `metadata.bin`, and snapshots in `snapshot.bin`. All multi-byte integers
# use big-endian encoding. Metadata and snapshot files are written atomically
# via tmp+rename.
#
# Entry record format: `[CRC32:4B][Index:8B][Term:8B][Type:1B][DataLen:4B][Data:NB]`
#
# On open, an incomplete record at the end of the file (from a crash mid-write)
# is cut off. Damage anywhere else raises `Error::LogCorrupted`, because
# dropping the entries behind it could lose committed data. Files written by
# versions up to 0.2.3 are upgraded in place; older versions cannot read the
# result.
#
# By default every write is followed by an `fsync(2)` syscall so that entries
# are durable against power loss or kernel panics. Pass `fsync: false` to skip
# the syscall and rely on OS page-cache writeback instead — acceptable when an
# external restore path exists (replicated block storage, periodic backups, or
# a peer that always holds the full log).
#
# With `fsync`, disk operations run on a separate thread. Only the calling fiber
# waits for them, see `DiskWorker`.
#
# ```
# log = Raft::Log::File.new("/var/lib/raft/node-1")               # fsync on (default)
# log = Raft::Log::File.new("/var/lib/raft/node-1", fsync: false) # page-cache only
# ```
class Raft::Log::File < Raft::Log
  # Opens (or creates) a log in *data_dir*.
  #
  # See the class-level documentation for the file format and the *fsync* trade-off.
  def initialize(data_dir : String, fsync : Bool = true)
    Dir.mkdir_p(data_dir)
    @worker = DiskWorker.new
    # Writers wait for the disk, so another fiber could get in between
    @write_lock = Mutex.new(:reentrant)
    @log_store = LogStore.new(::File.join(data_dir, "log.bin"), data_dir, fsync, @worker)
    @meta_store = MetaStore.new(::File.join(data_dir, "metadata.bin"), data_dir, fsync, @worker)
    @snap_store = SnapStore.new(::File.join(data_dir, "snapshot.bin"), data_dir, fsync, @worker)
    @log_store.open(@snap_store.load_header)
  end

  def append(entry : Entry) : Nil
    @write_lock.synchronize { @log_store.append(entry) }
  end

  def append(entries : Array(Entry)) : Nil
    @write_lock.synchronize { @log_store.append(entries) }
  end

  def get(index : UInt64) : Entry?
    @log_store.get(index)
  end

  def first_index : UInt64
    @log_store.first_index
  end

  def last_index : UInt64
    @log_store.last_index
  end

  def last_term : UInt64
    @log_store.last_term
  end

  def term_at(index : UInt64) : UInt64?
    @log_store.term_at(index)
  end

  def truncate_from(index : UInt64) : Nil
    @write_lock.synchronize { @log_store.truncate_from(index) }
  end

  def slice(from : UInt64, to : UInt64) : Array(Entry)
    @log_store.slice(from, to)
  end

  def each_in_range(from : UInt64, to : UInt64, & : Entry ->) : Nil
    @log_store.each_in_range(from, to) { |entry| yield entry }
  end

  def save_metadata(meta : Metadata) : Nil
    @write_lock.synchronize { @meta_store.save(meta) }
  end

  def load_metadata : Metadata
    @meta_store.load
  end

  def save_snapshot(last_index : UInt64, last_term : UInt64, data : Bytes,
                    compact_to : UInt64 = last_index) : Nil
    @write_lock.synchronize do
      return if last_index < @log_store.first_index - 1
      @snap_store.save(last_index, last_term, data)
      @log_store.snapshot_saved(last_index, last_term, compact_to)
    end
  end

  def load_snapshot : {UInt64, UInt64, Bytes}?
    @snap_store.load
  end

  def close : Nil
    @write_lock.synchronize do
      @log_store.close
      @worker.close
    end
  end

  # --- Internal: Log entry storage ---

  # :nodoc:
  private class LogStore
    LOGGER = ::Log.for("raft.log")
    FORMAT = IO::ByteFormat::BigEndian

    # File header: magic, then index and term of the last compacted entry.
    # Read as the index of a pre-0.3 record the magic would be absurdly large,
    # so the two formats cannot be confused.
    MAGIC              = "RAFTLOG2".to_slice
    FILE_HEADER_SIZE   = 24
    RECORD_HEADER_SIZE = 25
    LEGACY_HEADER_SIZE = 21

    # Location and term of one entry.
    record Slot, offset : Int64, term : UInt64

    @writer : ::File
    @reader : ::File

    def initialize(@path : String, @data_dir : String, @fsync : Bool, @worker : DiskWorker)
      # `@slots[i]` always describes the entry with index `@base_index + 1 + i`.
      @slots = Array(Slot).new
      @base_index = 0_u64
      @base_term = 0_u64
      @header_buf = Bytes.new(RECORD_HEADER_SIZE)
      # Readers share `@reader`. The caller makes sure that there is one writer
      # at a time. This lock is never held while waiting for the disk.
      @lock = Mutex.new
      ::File.touch(@path) unless ::File.exists?(@path)
      @writer = ::File.open(@path, "r+b")
      @reader = ::File.open(@path, "rb")
    end

    # Loads the file and reconciles it with the *snapshot* `{index, term}`,
    # since a crash can happen between saving a snapshot and compacting the log.
    def open(snapshot : {UInt64, UInt64}?) : Nil
      if current_format?
        load_records
        reconcile(snapshot)
      else
        load_legacy(snapshot)
      end
      @writer.seek(0, IO::Seek::End)
    end

    def first_index : UInt64
      @lock.synchronize { @base_index + 1 }
    end

    def last_index : UInt64
      @lock.synchronize { unlocked_last_index }
    end

    def last_term : UInt64
      @lock.synchronize { @slots.empty? ? @base_term : @slots.last.term }
    end

    def append(entry : Entry) : Nil
      append([entry])
    end

    # The entries become visible to other fibers when they are durable.
    def append(entries : Array(Entry)) : Nil
      added = Array(Entry).new(entries.size)
      entries.each do |entry|
        next if entry.index <= @base_index # already compacted, hence committed
        if slot = slot_at(entry.index)
          next if slot.term == entry.term
          truncate_from(entry.index)
        end
        expected = last_index + added.size + 1
        unless entry.index == expected
          raise Error::LogCorrupted.new("Cannot append entry #{entry.index} after #{expected - 1}")
        end
        added << entry
      end
      return if added.empty?

      slots = Array(Slot).new(added.size)
      run_on_disk do
        added.each do |entry|
          slots << Slot.new(@writer.pos.to_i64, entry.term)
          write_record(@writer, entry)
        end
        sync(@writer)
      end
      @lock.synchronize { @slots.concat(slots) }
    end

    def get(index : UInt64) : Entry?
      @lock.synchronize do
        slot_at(index).try { |slot| read_entry_at(slot.offset) }
      end
    end

    def term_at(index : UInt64) : UInt64?
      @lock.synchronize do
        if index == @base_index && index > 0
          @base_term
        else
          slot_at(index).try(&.term)
        end
      end
    end

    def slice(from : UInt64, to : UInt64) : Array(Entry)
      result = Array(Entry).new
      each_in_range(from, to) { |entry| result << entry }
      result
    end

    def each_in_range(from : UInt64, to : UInt64, & : Entry ->) : Nil
      from.upto(to) do |idx|
        entry = get(idx)
        break unless entry
        yield entry
      end
    end

    def truncate_from(index : UInt64) : Nil
      index = Math.max(index, first_index)
      slot = slot_at(index)
      return unless slot
      @lock.synchronize { @slots.truncate(0, (index - @base_index - 1).to_i) }
      run_on_disk do
        @writer.flush
        @writer.truncate(slot.offset)
        sync(@writer)
        @writer.seek(slot.offset)
      end
    end

    # Compacts the log after a snapshot of *index* has been saved.
    def snapshot_saved(index : UInt64, term : UInt64, compact_to : UInt64) : Nil
      if term_at(index) == term
        compact(Math.min(compact_to, index))
      else
        # The log ends before the snapshot or diverges from it
        rewrite(index, term, [] of Entry)
      end
    end

    def close : Nil
      @reader.close
      @writer.close
    end

    # The caller waits until the file is rewritten, so no append can slip in
    # between.
    private def compact(up_to : UInt64) : Nil
      return if up_to <= @base_index
      base_term = term_at(up_to) || raise Error::LogCorrupted.new("No entry #{up_to} to compact to")
      rewrite(up_to, base_term, slice(up_to + 1, last_index))
    end

    private def unlocked_last_index : UInt64
      @base_index + @slots.size
    end

    # Only for the writer, or while holding `@lock`.
    private def slot_at(index : UInt64) : Slot?
      return if index <= @base_index || index > unlocked_last_index
      @slots[index - @base_index - 1]
    end

    # Atomically replaces the file with one holding only *entries*.
    private def rewrite(base_index : UInt64, base_term : UInt64, entries : Array(Entry)) : Nil
      tmp_path = @path + ".compact"
      slots = Array(Slot).new(entries.size)
      files = [] of ::File
      run_on_disk do
        ::File.open(tmp_path, "wb") do |file|
          file.write(MAGIC)
          file.write_bytes(base_index, FORMAT)
          file.write_bytes(base_term, FORMAT)
          entries.each do |entry|
            slots << Slot.new(file.pos.to_i64, entry.term)
            write_record(file, entry)
          end
          sync(file)
        end
        ::File.rename(tmp_path, @path)
        fsync_dir if @fsync
        files << ::File.open(@path, "r+b") << ::File.open(@path, "rb")
        files.first.seek(0, IO::Seek::End)
      end

      @lock.synchronize do
        @writer.close
        @reader.close
        @writer, @reader = files
        @base_index = base_index
        @base_term = base_term
        @slots = slots
      end
    end

    private def run_on_disk(&block : -> Nil) : Nil
      @fsync ? @worker.run(&block) : block.call
    end

    private def write_record(io : IO, entry : Entry) : Nil
      header = @header_buf
      FORMAT.encode(entry.index, header[4, 8])
      FORMAT.encode(entry.term, header[12, 8])
      header[20] = entry.entry_type.value
      FORMAT.encode(entry.data.size.to_u32, header[21, 4])
      FORMAT.encode(checksum(header, entry.data), header[0, 4])
      io.write(header)
      io.write(entry.data)
    end

    private def checksum(header : Bytes, data : Bytes) : UInt32
      crc = Digest::CRC32.update(header[4..], Digest::CRC32.initial)
      data.empty? ? crc : Digest::CRC32.update(data, crc)
    end

    private def sync(file : ::File) : Nil
      @fsync ? file.fsync : file.flush
    end

    private def read_entry_at(offset : Int64) : Entry
      @reader.seek(offset + 4)
      read_entry(@reader)
    end

    # Reads the part of a record that both file formats share.
    private def read_entry(io : IO) : Entry
      index = io.read_bytes(UInt64, FORMAT)
      term = io.read_bytes(UInt64, FORMAT)
      type_byte = io.read_byte || raise Error::LogCorrupted.new("Unexpected EOF reading entry type")
      data = Bytes.new(io.read_bytes(UInt32, FORMAT))
      io.read_fully(data) unless data.empty?
      Entry.new(index: index, term: term, entry_type: EntryType.new(type_byte), data: data)
    end

    private def current_format? : Bool
      return false if ::File.size(@path) < FILE_HEADER_SIZE
      magic = Bytes.new(MAGIC.size)
      @reader.seek(0)
      @reader.read_fully(magic)
      magic == MAGIC
    end

    private def load_records : Nil
      @reader.seek(MAGIC.size)
      @base_index = @reader.read_bytes(UInt64, FORMAT)
      @base_term = @reader.read_bytes(UInt64, FORMAT)

      size = ::File.size(@path)
      offset = FILE_HEADER_SIZE.to_i64
      header = Bytes.new(RECORD_HEADER_SIZE)
      while offset < size
        return cut_torn_tail(offset, size) if size - offset < RECORD_HEADER_SIZE
        @reader.seek(offset)
        @reader.read_fully(header)
        record_end = offset + RECORD_HEADER_SIZE + FORMAT.decode(UInt32, header[21, 4])
        return cut_torn_tail(offset, size) if record_end > size

        data = Bytes.new(record_end - offset - RECORD_HEADER_SIZE)
        @reader.read_fully(data)
        unless FORMAT.decode(UInt32, header[0, 4]) == checksum(header, data)
          return cut_torn_tail(offset, size) if zeros_until_eof?
          raise Error::LogCorrupted.new("#{@path}: checksum mismatch at offset #{offset}")
        end

        index = FORMAT.decode(UInt64, header[4, 8])
        unless index == last_index + 1
          raise Error::LogCorrupted.new("#{@path}: entry #{index} follows #{last_index} at offset #{offset}")
        end
        @slots << Slot.new(offset, FORMAT.decode(UInt64, header[12, 8]))
        offset = record_end
      end
    end

    private def cut_torn_tail(offset : Int64, size : Int64) : Nil
      LOGGER.warn { "#{@path}: cutting off #{size - offset} bytes of an incomplete write after entry #{last_index}" }
      @writer.truncate(offset)
      sync(@writer)
    end

    # After a crash the file can already have its new size while the blocks were
    # never written, which reads as zeros. True as well at the end of the file.
    private def zeros_until_eof? : Bool
      buf = Bytes.new(4096)
      while (count = @reader.read(buf)) > 0
        return false unless buf[0, count].all?(&.zero?)
      end
      true
    end

    private def reconcile(snapshot : {UInt64, UInt64}?) : Nil
      snap_index, snap_term = snapshot || {0_u64, 0_u64}
      if snap_index < @base_index
        raise Error::LogCorrupted.new("#{@path} starts after entry #{@base_index}, but the snapshot ends at #{snap_index}")
      end
      # At the base itself there is nothing to compare: the log was already
      # compacted to this snapshot. The base term is then the reliable one, as
      # snapshots from old versions can carry a wrong term.
      return if snap_index == @base_index || term_at(snap_index) == snap_term
      rewrite(snap_index, snap_term, [] of Entry)
    end

    # Reads a file without header and checksums (up to version 0.2.3) and
    # converts it. A new, empty file takes the same path.
    private def load_legacy(snapshot : {UInt64, UInt64}?) : Nil
      base_index, base_term = snapshot || {0_u64, 0_u64}
      entries = Array(Entry).new
      size = ::File.size(@path)
      @reader.seek(0)
      while size - @reader.pos >= LEGACY_HEADER_SIZE
        entry = begin
          read_legacy_entry(size) || break
        rescue IO::EOFError
          break
        end
        if entry.index <= base_index
          # Old versions could store the wrong term in the snapshot
          base_term = entry.term if entry.index == base_index
          next
        end
        expected = base_index + entries.size + 1
        unless entry.index == expected
          raise Error::LogCorrupted.new("#{@path}: found entry #{entry.index} instead of #{expected}")
        end
        entries << entry
      end
      LOGGER.info { "#{@path}: upgrading log format (#{entries.size} entries)" } if size > 0
      rewrite(base_index, base_term, entries)
    end

    # Returns `nil` if the record is incomplete.
    private def read_legacy_entry(size : Int64) : Entry?
      offset = @reader.pos
      @reader.seek(offset + LEGACY_HEADER_SIZE - 4)
      data_len = @reader.read_bytes(UInt32, FORMAT)
      return if offset + LEGACY_HEADER_SIZE + data_len > size
      @reader.seek(offset)
      read_entry(@reader)
    end

    private def fsync_dir : Nil
      ::File.open(@data_dir, "r", &.fsync)
    end
  end

  # --- Internal: Metadata persistence ---

  # :nodoc:
  private class MetaStore
    FORMAT = IO::ByteFormat::BigEndian

    def initialize(@path : String, @data_dir : String, @fsync : Bool, @worker : DiskWorker)
    end

    def save(meta : Metadata) : Nil
      @fsync ? @worker.run { write(meta) } : write(meta)
    end

    private def write(meta : Metadata) : Nil
      Dir.mkdir_p(@data_dir) unless Dir.exists?(@data_dir)
      tmp_path = @path + ".tmp"
      ::File.open(tmp_path, "wb") do |file|
        file.write_bytes(meta.current_term, FORMAT)
        if voted = meta.voted_for
          file.write_bytes(voted.bytesize.to_u16, FORMAT)
          file.write(voted.to_slice)
        else
          file.write_bytes(0_u16, FORMAT)
        end
        if @fsync
          file.flush
          LibC.fsync(file.fd)
        end
      end
      ::File.rename(tmp_path, @path)
      fsync_dir if @fsync
    end

    def load : Metadata
      return Metadata.new(current_term: 0_u64, voted_for: nil) unless ::File.exists?(@path)
      ::File.open(@path, "rb") do |file|
        term = file.read_bytes(UInt64, FORMAT)
        len = file.read_bytes(UInt16, FORMAT)
        voted_for = if len > 0
                      buf = Bytes.new(len)
                      file.read_fully(buf)
                      String.new(buf)
                    end
        Metadata.new(current_term: term, voted_for: voted_for)
      end
    end

    private def fsync_dir : Nil
      ::File.open(@data_dir, "r") do |dir|
        LibC.fsync(dir.fd)
      end
    end
  end

  # --- Internal: Snapshot persistence ---

  # :nodoc:
  private class SnapStore
    FORMAT = IO::ByteFormat::BigEndian

    def initialize(@path : String, @data_dir : String, @fsync : Bool, @worker : DiskWorker)
    end

    def save(last_index : UInt64, last_term : UInt64, data : Bytes) : Nil
      @fsync ? @worker.run { write(last_index, last_term, data) } : write(last_index, last_term, data)
    end

    private def write(last_index : UInt64, last_term : UInt64, data : Bytes) : Nil
      tmp_path = @path + ".tmp"
      ::File.open(tmp_path, "wb") do |file|
        file.write_bytes(last_index, FORMAT)
        file.write_bytes(last_term, FORMAT)
        file.write_bytes(data.size.to_u32, FORMAT)
        file.write(data)
        if @fsync
          file.flush
          LibC.fsync(file.fd)
        end
      end
      ::File.rename(tmp_path, @path)
      fsync_dir if @fsync
    end

    # Returns only the `{last_index, last_term}` of the snapshot.
    def load_header : {UInt64, UInt64}?
      return unless ::File.exists?(@path)
      ::File.open(@path, "rb") do |file|
        {file.read_bytes(UInt64, FORMAT), file.read_bytes(UInt64, FORMAT)}
      end
    end

    def load : {UInt64, UInt64, Bytes}?
      return unless ::File.exists?(@path)
      ::File.open(@path, "rb") do |file|
        last_idx = file.read_bytes(UInt64, FORMAT)
        last_trm = file.read_bytes(UInt64, FORMAT)
        data_len = file.read_bytes(UInt32, FORMAT)
        data = Bytes.new(data_len)
        file.read_fully(data) if data_len > 0
        {last_idx, last_trm, data}
      end
    end

    private def fsync_dir : Nil
      ::File.open(@data_dir, "r") do |dir|
        LibC.fsync(dir.fd)
      end
    end
  end
end

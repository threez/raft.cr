require "../../spec_helper"
require "file_utils"

private def op(index : Int, term : Int, data = "d#{index}") : Raft::Log::Entry
  Raft::Log::Entry.new(index: index.to_u64, term: term.to_u64, entry_type: Raft::Log::EntryType::Op, data: data.to_slice)
end

private def with_dir(&)
  dir = File.join(Dir.tempdir, "raft-test-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(dir)
  yield dir
ensure
  FileUtils.rm_rf(dir) if dir
end

private def write_legacy(dir : String, entries : Array(Raft::Log::Entry)) : Nil
  File.open(File.join(dir, "log.bin"), "ab") do |file|
    entries.each do |entry|
      file.write_bytes(entry.index, IO::ByteFormat::BigEndian)
      file.write_bytes(entry.term, IO::ByteFormat::BigEndian)
      file.write_byte(entry.entry_type.value)
      file.write_bytes(entry.data.size.to_u32, IO::ByteFormat::BigEndian)
      file.write(entry.data)
    end
  end
end

private def write_snapshot(dir : String, index : Int, term : Int) : Nil
  File.open(File.join(dir, "snapshot.bin"), "wb") do |file|
    file.write_bytes(index.to_u64, IO::ByteFormat::BigEndian)
    file.write_bytes(term.to_u64, IO::ByteFormat::BigEndian)
    file.write_bytes(0_u32, IO::ByteFormat::BigEndian)
  end
end

# Both implementations must behave the same around compaction.
{"InMemory", "File"}.each do |kind|
  describe "Raft::Log::#{kind} compaction" do
    with_log = ->(block : Raft::Log -> Nil) do
      with_dir do |dir|
        log = kind == "File" ? Raft::Log::File.new(dir) : Raft::Log::InMemory.new
        block.call(log)
        log.close
      end
    end

    it "keeps indexes correct after compaction" do
      with_log.call(->(log : Raft::Log) do
        log.append((1..10).map { |i| op(i, 1) })
        log.save_snapshot(5_u64, 1_u64, "s".to_slice)

        log.last_index.should eq(10)
        log.get(5_u64).should be_nil
        log.get(6_u64).not_nil!.data.should eq("d6".to_slice)
        log.slice(6_u64, 8_u64).map(&.index).should eq([6, 7, 8])

        log.append([op(11, 2)])
        log.get(11_u64).not_nil!.term.should eq(2)
        log.truncate_from(8_u64)
        log.last_index.should eq(7)
        nil
      end)
    end

    it "remembers the boundary when everything is compacted" do
      with_log.call(->(log : Raft::Log) do
        log.append((1..3).map { |i| op(i, 4) })
        log.save_snapshot(3_u64, 4_u64, "s".to_slice)

        log.last_index.should eq(3)
        log.last_term.should eq(4)
        log.term_at(3_u64).should eq(4)
        log.term_at(2_u64).should be_nil
        log.append([op(4, 4)])
        log.get(4_u64).not_nil!.index.should eq(4)
        nil
      end)
    end

    it "is replaced by a snapshot beyond its end" do
      with_log.call(->(log : Raft::Log) do
        log.append([op(1, 1)])
        log.save_snapshot(9_u64, 3_u64, "s".to_slice)
        log.last_index.should eq(9)
        log.term_at(9_u64).should eq(3)
        log.append([op(10, 3)])
        log.last_index.should eq(10)
        nil
      end)
    end

    it "drops entries that diverge from the snapshot" do
      with_log.call(->(log : Raft::Log) do
        log.append((1..5).map { |i| op(i, 1) })
        log.save_snapshot(3_u64, 2_u64, "s".to_slice)
        log.last_index.should eq(3)
        log.last_term.should eq(2)
        nil
      end)
    end

    it "ignores compacted entries on append" do
      with_log.call(->(log : Raft::Log) do
        log.append((1..5).map { |i| op(i, 1) })
        log.save_snapshot(3_u64, 1_u64, "s".to_slice)
        log.append((2..6).map { |i| op(i, 1) })
        log.last_index.should eq(6)
        nil
      end)
    end
  end
end

{"InMemory", "File"}.each do |kind|
  describe "Raft::Log::#{kind} contract" do
    it "can keep entries that the snapshot covers" do
      with_dir do |dir|
        log = kind == "File" ? Raft::Log::File.new(dir) : Raft::Log::InMemory.new
        log.append((1..10).map { |i| op(i, 1) })
        log.save_snapshot(8_u64, 1_u64, "s".to_slice, compact_to: 4_u64)
        log.first_index.should eq(5)
        log.get(5_u64).not_nil!.index.should eq(5)
        log.load_snapshot.not_nil![0].should eq(8)
        log.close
      end
    end

    it "rejects a gap" do
      with_dir do |dir|
        log = kind == "File" ? Raft::Log::File.new(dir) : Raft::Log::InMemory.new
        log.append([op(1, 1)])
        expect_raises(Raft::Error::LogCorrupted) { log.append([op(3, 1)]) }
        log.close
      end
    end
  end
end

describe "Raft::Log::File recovery" do
  it "keeps entries appended right after a snapshot" do
    with_dir do |dir|
      log = Raft::Log::File.new(dir)
      log.append((1..10).map { |i| op(i, 1) })
      log.save_snapshot(5_u64, 1_u64, Bytes.empty)
      log.append([op(11, 1), op(12, 1)])
      sleep 20.milliseconds
      log.last_index.should eq(12)
      log.close

      log = Raft::Log::File.new(dir)
      log.last_index.should eq(12)
      log.get(12_u64).not_nil!.data.should eq("d12".to_slice)
      log.close
    end
  end

  it "remembers the boundary after reopening" do
    with_dir do |dir|
      log = Raft::Log::File.new(dir)
      log.save_snapshot(9_u64, 3_u64, "s".to_slice)
      log.close
      log = Raft::Log::File.new(dir)
      log.last_index.should eq(9)
      log.term_at(9_u64).should eq(3)
      log.close
    end
  end

  # 10 bytes: partial header; 40: declares more data than there is; zeros:
  # the file grew, but its blocks were never written.
  {Bytes.new(10, 7_u8), Bytes.new(40, 7_u8), Bytes.new(5000)}.each do |tail|
    it "cuts off an incomplete write of #{tail.size} bytes" do
      with_dir do |dir|
        log = Raft::Log::File.new(dir)
        log.append([op(1, 1), op(2, 1)])
        log.close
        File.open(File.join(dir, "log.bin"), "ab", &.write(tail))

        log = Raft::Log::File.new(dir)
        log.last_index.should eq(2)
        log.append([op(3, 1), op(4, 1)])
        log.close

        log = Raft::Log::File.new(dir)
        log.last_index.should eq(4)
        log.get(4_u64).not_nil!.data.should eq("d4".to_slice)
        log.close
      end
    end
  end

  it "recovers from a cut at any byte of the last record" do
    with_dir do |dir|
      path = File.join(dir, "log.bin")
      log = Raft::Log::File.new(dir)
      log.append([op(1, 1)])
      one = File.size(path)
      log.append([op(2, 1)])
      log.close
      content = File.read(path).to_slice
      (one...content.size).each do |size|
        File.write(path, content[0, size])
        log = Raft::Log::File.new(dir)
        log.last_index.should eq(1)
        log.close
      end
    end
  end

  it "refuses to drop entries behind a damaged record" do
    with_dir do |dir|
      path = File.join(dir, "log.bin")
      log = Raft::Log::File.new(dir)
      log.append([op(1, 1)])
      one = File.size(path)
      log.append([op(2, 1), op(3, 1)])
      log.close
      content = File.read(path).to_slice.dup
      content[one - 1] ^= 1
      File.write(path, content)
      expect_raises(Raft::Error::LogCorrupted, "checksum") { Raft::Log::File.new(dir) }
    end
  end

  it "finishes a compaction interrupted after saving the snapshot" do
    with_dir do |dir|
      log = Raft::Log::File.new(dir)
      log.append((1..3).map { |i| op(i, 1) })
      log.close
      write_snapshot(dir, 7, 2)
      log = Raft::Log::File.new(dir)
      log.last_index.should eq(7)
      log.last_term.should eq(2)
      log.close
    end
  end

  it "upgrades files of old versions" do
    with_dir do |dir|
      write_legacy(dir, (3..8).map { |i| op(i, 2) })
      write_snapshot(dir, 5, 9) # wrong term, as stored by old versions
      2.times do
        log = Raft::Log::File.new(dir)
        log.first_index.should eq(6)
        log.last_index.should eq(8)
        log.term_at(5_u64).should eq(2)
        log.get(8_u64).not_nil!.data.should eq("d8".to_slice)
        log.close
      end
    end
  end

  it "upgrades an old file with an incomplete last record" do
    with_dir do |dir|
      write_legacy(dir, [op(1, 1), op(2, 1)])
      File.open(File.join(dir, "log.bin"), "ab", &.write(Bytes.new(10, 7_u8)))
      log = Raft::Log::File.new(dir)
      log.last_index.should eq(2)
      log.close
    end
  end
end

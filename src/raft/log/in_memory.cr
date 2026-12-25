# In-memory log implementation for testing and development.
#
# All data is held in memory and lost when the process exits.
# This is the recommended implementation for unit and integration tests.
class Raft::Log::InMemory < Raft::Log
  def initialize
    # Replicators may read on other threads
    @lock = Mutex.new(:reentrant)
    @entries = Array(Entry).new
    # Index and term of the last compacted entry (0 if nothing was compacted).
    # `@entries[i]` always holds the entry with index `@base_index + 1 + i`.
    @base_index = 0_u64
    @base_term = 0_u64
    @metadata = Metadata.new(current_term: 0_u64, voted_for: nil)
    @snapshot = nil.as({UInt64, UInt64, Bytes}?)
  end

  def append(entry : Entry) : Nil
    @lock.synchronize do
      return if entry.index <= @base_index # already compacted, hence committed
      if existing = get(entry.index)
        return if existing.term == entry.term
        truncate_from(entry.index)
      end
      check_contiguous(entry)
      @entries << entry
    end
  end

  def get(index : UInt64) : Entry?
    @lock.synchronize do
      return if index <= @base_index || index > last_index
      @entries[index - @base_index - 1]
    end
  end

  def first_index : UInt64
    @lock.synchronize do
      @base_index + 1
    end
  end

  def last_index : UInt64
    @lock.synchronize do
      @base_index + @entries.size
    end
  end

  def last_term : UInt64
    @lock.synchronize do
      @entries.empty? ? @base_term : @entries.last.term
    end
  end

  def term_at(index : UInt64) : UInt64?
    @lock.synchronize do
      return @base_term if index == @base_index && index > 0
      get(index).try(&.term)
    end
  end

  def truncate_from(index : UInt64) : Nil
    @lock.synchronize do
      return if index > last_index
      keep = index > @base_index ? index - @base_index - 1 : 0_u64
      @entries.truncate(0, keep.to_i)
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

  def save_metadata(meta : Metadata) : Nil
    @metadata = meta
  end

  def load_metadata : Metadata
    @metadata
  end

  def save_snapshot(last_index : UInt64, last_term : UInt64, data : Bytes,
                    compact_to : UInt64 = last_index) : Nil
    @lock.synchronize do
      return if last_index < @base_index
      @snapshot = {last_index, last_term, data}

      if term_at(last_index) == last_term
        compact(Math.min(compact_to, last_index))
      else
        # The log ends before the snapshot or diverges from it
        @entries.clear
        @base_index = last_index
        @base_term = last_term
      end
    end
  end

  def load_snapshot : {UInt64, UInt64, Bytes}?
    @lock.synchronize do
      @snapshot
    end
  end

  def close : Nil
  end

  private def compact(up_to : UInt64) : Nil
    return if up_to <= @base_index
    @base_term = term_at(up_to) || 0_u64
    @entries.shift((up_to - @base_index).to_i)
    @base_index = up_to
  end
end

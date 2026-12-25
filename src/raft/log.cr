# Abstract base class for the Raft replicated log.
#
# The log stores an ordered sequence of entries, persistent metadata (current
# term and voted-for), and snapshots. Entries are 1-indexed — index 0 means
# "no entry" (empty log).
#
# Two implementations are provided:
# - `Log::InMemory` — all data held in memory, suitable for testing
# - `Log::File` — on-disk persistence with crash recovery
#
# ```
# log = Raft::Log::InMemory.new      # for testing
# log = Raft::Log::File.new("/data") # for production
# ```
abstract class Raft::Log
  # Persistent metadata that survives restarts: the current term and
  # the candidate this node voted for (if any) in the current term.
  record Metadata, current_term : UInt64, voted_for : String?

  # Appends a single entry to the log with conflict detection.
  #
  # If an existing entry at the same index has a different term, all entries
  # from that index onward are truncated before appending. An entry with
  # matching index and term is skipped (idempotent), as is an entry that has
  # already been compacted. Raises `Error::LogCorrupted` if the entry would
  # leave a gap after `last_index`.
  abstract def append(entry : Entry) : Nil

  # Appends multiple entries to the log with conflict detection.
  #
  # The default implementation delegates to the single-entry overload.
  # Subclasses may override for batch optimizations (e.g., deferred fsync).
  def append(entries : Array(Entry)) : Nil
    entries.each { |entry| append(entry) }
  end

  # Returns the entry at the given 1-based *index*, or `nil` if not present.
  abstract def get(index : UInt64) : Entry?

  # Returns the index of the first entry that has not been compacted. For a log
  # without entries this is the index the next entry will get.
  abstract def first_index : UInt64

  # Returns the index of the last entry. If every entry has been compacted this
  # is the index of the last compacted one, and `0` if there never was an entry.
  abstract def last_index : UInt64

  # Returns the term of the entry at `last_index`, or `0` if there never was one.
  abstract def last_term : UInt64

  # Returns the term of the entry at *index*, or `nil` if not present.
  #
  # The term of the last compacted entry (`first_index - 1`) stays available, so
  # the consistency check of `AppendEntries` works right after a snapshot.
  abstract def term_at(index : UInt64) : UInt64?

  # Removes all entries at *index* and beyond (inclusive). Compacted entries
  # are not affected.
  abstract def truncate_from(index : UInt64) : Nil

  # Returns entries in the inclusive range [*from*, *to*].
  abstract def slice(from : UInt64, to : UInt64) : Array(Entry)

  # Yields each entry in the inclusive range [*from*, *to*] without
  # allocating an intermediate array. Preferred over `slice` on hot paths.
  abstract def each_in_range(from : UInt64, to : UInt64, & : Entry ->) : Nil

  # Persists the node's current term and voted-for state.
  abstract def save_metadata(meta : Metadata) : Nil

  # Loads the persisted metadata, or returns defaults (term 0, no vote).
  abstract def load_metadata : Metadata

  # Saves a snapshot of the state after applying the entry at *last_index*, and
  # compacts the log.
  #
  # Entries with index <= *compact_to* are removed. Pass a *compact_to* lower
  # than *last_index* to keep entries that lagging peers still need. If the log
  # does not contain the entry *last_index* with *last_term*, it is replaced
  # entirely by the snapshot. A snapshot older than the compacted part of the
  # log is ignored.
  abstract def save_snapshot(last_index : UInt64, last_term : UInt64, data : Bytes,
                             compact_to : UInt64 = last_index) : Nil

  # Loads the most recent snapshot, or returns `nil` if none exists.
  #
  # Returns a tuple of `{last_included_index, last_included_term, snapshot_data}`.
  abstract def load_snapshot : {UInt64, UInt64, Bytes}?

  # Releases any resources held by the log (e.g., file handles).
  abstract def close : Nil

  private def check_contiguous(entry : Entry) : Nil
    return if entry.index == last_index + 1
    raise Error::LogCorrupted.new("Cannot append entry #{entry.index} after #{last_index}")
  end
end

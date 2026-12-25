# Per-peer log replication fiber with pipelined AppendEntries.
#
# Each replicator runs in its own fiber and sends `AppendEntries` RPCs to a
# single follower. It maintains an optimistic `@pipeline_next_index` cursor
# that can run ahead of the confirmed `@next_index`, allowing up to
# `Config#max_inflight_rpcs` batches to be in-flight simultaneously. The
# leader event loop signals each ack back via `#ack` so the replicator can
# send the next batch right away.
#
# Any message can get lost. If nothing is confirmed for a whole election
# timeout, the replicator starts over from the confirmed position.
#
# With `-Dpreview_mt` or a parallel execution context the replicator can run on
# another thread than the event loop, so all they share is the log, which locks
# itself, and atomic values.
#
# When the follower needs entries that are already compacted, the replicator
# sends the snapshot in chunks via `InstallSnapshot` and waits until it is
# installed.
class Raft::Node::Replicator
  # Upper limit for the time between two attempts to send a snapshot.
  MAX_SNAPSHOT_RETRY = 10.seconds
  # A batch ends when its commands reach this size. A larger command is sent
  # alone.
  MAX_BATCH_BYTES = 1024 * 1024

  @awaiting_snapshot : UInt64?
  @last_sent : Time::Instant
  @retry_after : Time::Span

  def initialize(@peer_id : String, @node_id : String, @transport : Transport,
                 @log : Log, @current_term : UInt64,
                 next_index : UInt64,
                 @commit_index : Pointer(UInt64),
                 @config : Config,
                 @on_error : Exception -> Nil)
    @next_index = Atomic(UInt64).new(next_index)
    @running = Atomic(Bool).new(false)
    @notify_channel = Channel(Nil).new(1)
    @ack_channel = Channel(Bool).new(@config.max_inflight_rpcs)
    @pipeline_next_index = 1_u64
    # Index of the last entry in each batch that is not confirmed yet.
    @inflight = Deque(UInt64).new
    # Index of the snapshot that was sent but is not confirmed yet.
    @awaiting_snapshot = nil
    @last_sent = Time.instant - @config.heartbeat_interval.milliseconds
    @last_progress = Time.instant
    @sent_commit = 0_u64
    @retry_after = @config.election_timeout_max.milliseconds
  end

  # Starts the replication fiber for this peer.
  def start : Nil
    @running.set(true)
    spawn(name: "replicator-#{@peer_id}") { run }
  end

  # Stops the replication fiber, closing notification channels.
  def stop : Nil
    @running.set(false)
    @notify_channel.close
    @ack_channel.close
  end

  # Signals the replicator that new entries are available to send.
  #
  # Non-blocking — drops the signal if the channel is already full
  # (the pending notification is sufficient).
  def notify : Nil
    select
    when @notify_channel.send(nil)
    else
    end
  end

  # Sets the index of the first entry that the peer has not confirmed.
  def next_index=(index : UInt64) : Nil
    @next_index.set(index)
  end

  # Called by the leader event loop after each `AppendEntriesResponse`.
  # *success* false resets the pipeline cursor to the last confirmed position.
  def ack(success : Bool) : Nil
    select
    when @ack_channel.send(success)
    else # channel full — the replicator will find out on its own
    end
  end

  private def run : Nil
    @pipeline_next_index = confirmed_next

    while @running.get
      update_progress
      send_snapshot_if_needed
      unless @awaiting_snapshot
        while @inflight.size < @config.max_inflight_rpcs && @pipeline_next_index <= @log.last_index
          break unless send_pipeline_batch
        end
      end
      send_heartbeat if heartbeat_due?

      select
      when @notify_channel.receive
      when success = @ack_channel.receive
        restart_pipeline unless success
      when timeout({@last_sent + heartbeat_interval - Time.instant, 1.millisecond}.max)
      end
    end
  rescue Channel::ClosedError
  rescue ex
    # Once stopped, the owner may have closed the log
    @on_error.call(ex) if @running.get
  end

  private def confirmed_next : UInt64
    @next_index.get
  end

  private def heartbeat_interval : Time::Span
    @config.heartbeat_interval.milliseconds
  end

  private def retry_interval : Time::Span
    @config.election_timeout_max.milliseconds
  end

  # Drops confirmed batches, or gives up on them if nothing was confirmed for
  # too long.
  private def update_progress : Nil
    confirmed = confirmed_next
    now = Time.instant

    while (last = @inflight.first?) && last < confirmed
      @inflight.shift
      @last_progress = now
    end
    if (snapshot = @awaiting_snapshot) && snapshot < confirmed
      @awaiting_snapshot = nil
      @retry_after = retry_interval
    end
    @pipeline_next_index = confirmed if @pipeline_next_index < confirmed

    return if @inflight.empty? && @awaiting_snapshot.nil?
    return if now - @last_progress < @retry_after
    # A big snapshot can take long to transfer, so be more patient next time
    @retry_after = {@retry_after * 2, MAX_SNAPSHOT_RETRY}.min if @awaiting_snapshot
    @awaiting_snapshot = nil
    restart_pipeline
  end

  private def restart_pipeline : Nil
    @pipeline_next_index = confirmed_next
    @inflight.clear
  end

  private def send_snapshot_if_needed : Nil
    return if @awaiting_snapshot || confirmed_next >= @log.first_index
    snapshot = @log.load_snapshot
    return unless snapshot && @running.get
    index, term, data = snapshot
    send_snapshot(index, @log.term_at(index) || term, data)
    @awaiting_snapshot = index
    @inflight.clear
    @last_progress = Time.instant
  end

  # Besides keeping the leader's authority, heartbeats tell an idle follower
  # about newly committed entries. They are not held back by batches in flight,
  # which may be lost.
  private def heartbeat_due? : Bool
    return true if Time.instant - @last_sent >= heartbeat_interval
    @inflight.empty? && @awaiting_snapshot.nil? && @commit_index.value > @sent_commit
  end

  # Send one pipelined batch starting at @pipeline_next_index and advance the
  # cursor. Returns `false` if the entries have just been compacted.
  private def send_pipeline_batch : Bool
    entries = next_batch
    return false if entries.empty?
    entries_end = entries.last.index
    return false unless send_append_entries(@pipeline_next_index - 1, entries)
    @last_progress = Time.instant if @inflight.empty?
    @inflight << entries_end
    @pipeline_next_index = entries_end + 1
    true
  end

  private def next_batch : Array(Log::Entry)
    limit = Math.min(@log.last_index, @pipeline_next_index + @config.max_entries_per_rpc.to_u64 - 1)
    entries = [] of Log::Entry
    bytes = 0
    @log.each_in_range(@pipeline_next_index, limit) do |entry|
      bytes += entry.data.size
      break if bytes > MAX_BATCH_BYTES && !entries.empty?
      entries << entry
    end
    entries
  end

  # Send an empty AppendEntries heartbeat anchored to the confirmed next_index.
  private def send_heartbeat : Nil
    send_append_entries(confirmed_next - 1, [] of Log::Entry)
  end

  # Returns `false` if the log changed in the meantime, so nothing was sent.
  private def send_append_entries(prev_index : UInt64, entries : Array(Log::Entry)) : Bool
    prev_term = @log.term_at(prev_index)
    return false if prev_term.nil? && prev_index > 0 && !entries.empty?
    # While waiting for a snapshot the previous entry is compacted. Index 0
    # matches any log and claims nothing.
    prev_index = 0_u64 unless prev_term

    commit = @commit_index.value
    # The event loop stops this replicator before it lets another leader change
    # the log or the commit index. So if it still runs, all values read above
    # belong together and to this term.
    return false unless @running.get
    @last_sent = Time.instant
    @sent_commit = commit
    @transport.send(@peer_id, RPC::AppendEntries.new(
      term: @current_term,
      leader_id: @node_id,
      prev_log_index: prev_index,
      prev_log_term: prev_term || 0_u64,
      entries: entries,
      leader_commit: commit,
    ))
    true
  end

  private def send_snapshot(last_index : UInt64, last_term : UInt64, data : Bytes) : Nil
    chunk_size = @config.snapshot_chunk_size
    offset = 0_u64

    while @running.get && offset < data.size
      remaining = data.size - offset
      chunk_len = Math.min(remaining, chunk_size)
      chunk = data[offset, chunk_len]
      is_done = (offset + chunk_len) >= data.size

      msg = RPC::InstallSnapshot.new(
        term: @current_term,
        leader_id: @node_id,
        last_included_index: last_index,
        last_included_term: last_term,
        offset: offset,
        data: chunk,
        done: is_done,
      )

      @transport.deliver(@peer_id, msg)
      offset += chunk_len

      # Small yield to avoid blocking the scheduler
      Fiber.yield unless is_done
    end

    # Handle case of empty snapshot data
    if data.empty?
      msg = RPC::InstallSnapshot.new(
        term: @current_term,
        leader_id: @node_id,
        last_included_index: last_index,
        last_included_term: last_term,
        offset: 0_u64,
        data: Bytes.empty,
        done: true,
      )
      @transport.deliver(@peer_id, msg)
    end
  end
end

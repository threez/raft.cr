# :nodoc:
module Raft::Node::Follower
  private def handle_append_entries(msg : RPC::AppendEntries) : Nil
    if msg.term < @current_term
      send_append_response(msg.leader_id, false, 0_u64)
      return
    end

    follow(msg.leader_id)

    # Entries before `first_index` are compacted, hence committed, and so are
    # guaranteed to match the leader's.
    if msg.prev_log_index > 0_u64 && msg.prev_log_index >= @log.first_index - 1
      prev_term = @log.term_at(msg.prev_log_index)
      if prev_term.nil? || prev_term != msg.prev_log_term
        # Tell the leader where to continue, instead of having it step back one
        # entry per round trip
        send_append_response(msg.leader_id, false, Math.min(@log.last_index, msg.prev_log_index - 1))
        return
      end
    end

    append_from_leader(msg.entries) unless msg.entries.empty?

    # Only entries up to `match` are known to be the same as the leader's
    match = msg.entries.empty? ? msg.prev_log_index : msg.entries.last.index
    commit = Math.min(msg.leader_commit, match)
    if commit > @commit_index
      @commit_index = commit
      apply_committed_entries
    end

    send_append_response(msg.leader_id, true, match)
  end

  # Accepts *leader_id* as the leader of the current term.
  private def follow(leader_id : String) : Nil
    @leader_id = leader_id
    @pre_vote_active = false
    become_follower unless @role.follower?
    reset_election_timer
  end

  private def append_from_leader(entries : Array(Log::Entry)) : Nil
    conflict = entries.find do |entry|
      next if entry.index < @log.first_index
      term = @log.term_at(entry.index)
      term && term != entry.term
    end
    rollback_memberships(conflict.index) if conflict
    @log.append(entries)
    adopt_memberships(entries)
  end

  private def handle_request_vote(msg : RPC::RequestVote) : Nil
    grant = false

    if msg.term >= @current_term
      if @voted_for.nil? || @voted_for == msg.candidate_id
        if log_up_to_date?(msg.last_log_term, msg.last_log_index)
          @voted_for = msg.candidate_id
          persist_state
          reset_election_timer
          grant = true
        end
      end
    end

    @transport.send(msg.candidate_id, RPC::RequestVoteResponse.new(
      term: @current_term,
      vote_granted: grant,
    ))
  end

  private def handle_pre_vote(msg : RPC::PreVote) : Nil
    # Pre-vote: grant if candidate's speculative term >= our term
    # AND candidate log is at least as up-to-date as ours.
    # Does NOT update voted_for or reset election timer.
    grant = msg.term >= @current_term && log_up_to_date?(msg.last_log_term, msg.last_log_index)

    @transport.send(msg.candidate_id, RPC::PreVoteResponse.new(
      term: @current_term,
      vote_granted: grant,
    ))
  end

  # Collects the chunks of a snapshot and installs it when complete.
  #
  # Only a complete snapshot is acknowledged with its index. If a chunk gets
  # lost, the rest is ignored and the leader starts over after a timeout. The
  # other responses carry index 0 and just show the leader that we are alive.
  private def handle_install_snapshot(msg : RPC::InstallSnapshot) : Nil
    if msg.term < @current_term
      send_snapshot_response(msg.leader_id, 0_u64)
      return
    end

    follow(msg.leader_id)

    # Skip if we already have this or a newer snapshot applied
    if msg.last_included_index <= @last_applied
      send_snapshot_response(msg.leader_id, msg.last_included_index)
      return
    end

    source = {msg.term, msg.last_included_index}
    if msg.offset == 0_u64
      @snapshot_buffer = IO::Memory.new
      @snapshot_source = source
    end

    buffer = @snapshot_buffer
    complete = false
    if buffer && @snapshot_source == source && msg.offset == buffer.size
      buffer.write(msg.data)
      complete = msg.done?
    end
    unless buffer && complete
      send_snapshot_response(msg.leader_id, 0_u64)
      return
    end

    @snapshot_buffer = nil
    install_snapshot(msg.last_included_index, msg.last_included_term, buffer.to_slice)
    send_snapshot_response(msg.leader_id, msg.last_included_index)
  end

  private def install_snapshot(index : UInt64, term : UInt64, data : Bytes) : Nil
    @log.save_snapshot(index, term, data)
    # If the log diverged from the snapshot, its later entries are gone
    rollback_memberships(index + 1) if @log.last_index == index
    restore_snapshot(index, data)
    apply_membership
    @last_applied = index
    @last_snapshot_index = index
    @commit_index = index if index > @commit_index
    @metrics.commit_index = @commit_index
    @metrics.snapshots_installed += 1
    LOGGER.info { "Node #{@id} installed snapshot (index=#{index})" }
  end

  private def send_snapshot_response(leader_id : String, index : UInt64) : Nil
    @transport.send(leader_id, RPC::InstallSnapshotResponse.new(term: @current_term, last_included_index: index))
  end

  private def log_up_to_date?(candidate_term : UInt64, candidate_index : UInt64) : Bool
    my_term = @log.last_term
    my_index = @log.last_index
    candidate_term > my_term || (candidate_term == my_term && candidate_index >= my_index)
  end

  private def send_append_response(leader_id : String, success : Bool, match_index : UInt64) : Nil
    @transport.send(leader_id, RPC::AppendEntriesResponse.new(
      term: @current_term,
      success: success,
      match_index: match_index,
    ))
  end
end

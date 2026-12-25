# :nodoc:
module Raft::Node::Leader
  private def become_leader_role : Nil
    @role = Role::Leader
    @leader_id = @id
    # A round can be open if the votes took longer than the election timeout
    @pre_vote_active = false
    cancel_election_timer

    @next_index = Hash(String, UInt64).new
    @match_index = Hash(String, UInt64).new
    @last_contact.clear
    @last_quorum_check = Time.instant
    update_replicators
    append_noop_entry
    notify_replicators
    start_heartbeat_timer
    @metrics.role = "leader"
  end

  private def append_noop_entry : Nil
    entry = Log::Entry.new(
      index: @log.last_index + 1,
      term: @current_term,
      entry_type: Log::EntryType::Noop,
    )
    @log.append(entry)
    advance_commit_index
  end

  private def handle_client_request_batch(reqs : Array(ClientRequest)) : Nil
    unless @role.leader?
      reqs.each do |req|
        req.response_channel.send(ClientResponse.new(
          success: false,
          data: Bytes.empty,
          leader_hint: @leader_id,
        ))
      end
      return
    end

    @metrics.batches_processed += 1
    base_index = @log.last_index + 1
    entries = reqs.map_with_index do |req, i|
      Log::Entry.new(
        index: base_index + i.to_u64,
        term: @current_term,
        entry_type: Log::EntryType::Op,
        data: req.command,
      )
    end

    @log.append(entries)
    entries.each_with_index do |entry, i|
      @pending_requests << PendingRequest.new(entry.index, reqs[i].response_channel, reqs[i].read)
    end
    advance_commit_index
    notify_replicators
  end

  private def handle_client_request(req : ClientRequest) : Nil
    handle_client_request_batch([req])
  end

  private def handle_append_entries_response(from : String, msg : RPC::AppendEntriesResponse) : Nil
    # A response from an earlier term says nothing about the current log
    return unless @role.leader? && msg.term == @current_term
    replicator = @replicators[from]?
    return unless replicator
    @last_contact[from] = Time.instant

    if msg.success?
      confirm_replicated(from, replicator, msg.match_index)
    else
      # The follower hints at the last entry that can match. The next index may
      # even fall below the confirmed one, if the follower lost its log.
      current = @next_index[from]
      @next_index[from] = Math.max(1_u64, Math.min(current - 1, msg.match_index + 1))
      replicator.next_index = @next_index[from]
      replicator.ack(false)
    end
  end

  private def confirm_replicated(peer : String, replicator : Replicator, index : UInt64) : Nil
    if index >= @next_index[peer]
      @next_index[peer] = index + 1
      replicator.next_index = index + 1
      replicator.ack(true)
    end
    if index > @match_index[peer]
      @match_index[peer] = index
      advance_commit_index
    end
  end

  private def advance_commit_index : Nil
    # Collect match indices for voters only (learners don't count toward quorum).
    # Leader implicitly matches its own last index.
    sorted = Array(UInt64).new(@voters.size + 1)
    @voters.each { |voter| sorted << (@match_index[voter]? || 0_u64) }
    sorted << @log.last_index # self
    sorted.sort!

    # The quorum-replicated index is the value at position (n - quorum).
    # E.g. for 3 nodes, quorum=2, sorted=[0,5,10] → index 1 → 5
    quorum_idx = sorted.size - quorum_size
    new_commit = sorted[quorum_idx]

    if new_commit > @commit_index && @log.term_at(new_commit) == @current_term
      @commit_index = new_commit
      apply_committed_entries
      process_membership_changes
    end
  end

  private def handle_install_snapshot_response(from : String, msg : RPC::InstallSnapshotResponse) : Nil
    return unless @role.leader? && msg.term == @current_term
    return unless replicator = @replicators[from]?
    @last_contact[from] = Time.instant
    return if msg.last_included_index == 0_u64 # not complete yet
    confirm_replicated(from, replicator, msg.last_included_index)
  end

  private def resolve_pending(index : UInt64, result : Bytes) : Nil
    while req = @pending_requests.first?
      break if req.index > index
      @pending_requests.shift
      if req.index == index
        @metrics.proposals_committed += 1
        req.channel.send(committed_response(req, result))
      else
        req.channel.send(ClientResponse.new(success: false, data: Bytes.empty, leader_hint: @leader_id))
      end
    end
  end

  # An exception from a read is the caller's problem, as it leaves the state alone.
  private def committed_response(req : PendingRequest, result : Bytes) : ClientResponse
    if read = req.read
      result = @state_machine.apply(read)
    end
    ClientResponse.new(success: true, data: result)
  rescue ex
    ClientResponse.new(success: false, data: Bytes.empty, error: ex)
  end

  # Steps down if a majority has been silent for two election timeouts, so that
  # a short stall of the peers, e.g. a slow disk, is no reason. Otherwise
  # a partitioned leader would keep its clients waiting, while the majority may
  # have elected another one.
  private def check_quorum : Nil
    now = Time.instant
    # If this node itself was busy, the responses are still in the inbox
    stalled = now - @last_quorum_check > @config.election_timeout_min.milliseconds
    @last_quorum_check = now
    if stalled
      @last_contact.transform_values! { now }
      return
    end

    limit = (2 * @config.election_timeout_max).milliseconds
    active = 1 + @voters.count { |voter| (contact = @last_contact[voter]?) && now - contact <= limit }
    return if active >= quorum_size

    LOGGER.warn { "Node #{@id} lost contact to the majority, stepping down (term=#{@current_term})" }
    @leader_id = nil
    become_follower
  end

  # Answers all requests that wait for a commit, with *error* or else with
  # `Error::NotLeader`.
  private def reject_pending_requests(error : Error? = nil) : Nil
    response = ClientResponse.new(success: false, data: Bytes.empty, leader_hint: @leader_id, error: error)
    while req = @membership_requests.shift?
      req.response_channel.send(response)
    end
    while req = @pending_requests.shift?
      req.channel.send(response)
    end
  end

  private def stop_replicators : Nil
    @replicators.each_value(&.stop)
    @replicators.clear
  end

  private def notify_replicators : Nil
    @replicators.each_value(&.notify)
  end

  # Starts replicators for new peers and stops those of removed ones.
  private def update_replicators : Nil
    current = peers

    (@replicators.keys - current).each do |peer|
      @replicators.delete(peer).try(&.stop)
      @next_index.delete(peer)
      @match_index.delete(peer)
      @last_contact.delete(peer)
    end

    current.each do |peer|
      next if @replicators.has_key?(peer)
      @next_index[peer] = @log.last_index + 1
      @match_index[peer] = 0_u64
      @last_contact[peer] = Time.instant
      replicator = Replicator.new(
        peer_id: peer,
        node_id: @id,
        transport: @transport,
        log: @log,
        current_term: @current_term,
        next_index: @next_index[peer],
        commit_index: pointerof(@commit_index),
        config: @config,
        on_error: ->(ex : Exception) { fail(ex) },
      )
      @replicators[peer] = replicator
      replicator.start
    end
  end

  private def start_heartbeat_timer : Nil
    cancel_heartbeat_timer
    @heartbeat_epoch += 1
    epoch = @heartbeat_epoch
    spawn do
      while @running && epoch == @heartbeat_epoch
        sleep @config.heartbeat_interval.milliseconds
        if @running && epoch == @heartbeat_epoch
          @inbox.send(TimerTick.new(TimerTick::Kind::Heartbeat, epoch))
        end
      end
    rescue Channel::ClosedError
    end
  end

  private def cancel_heartbeat_timer : Nil
    @heartbeat_epoch += 1
  end
end

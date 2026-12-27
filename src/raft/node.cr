require "log"

# A single Raft consensus node.
#
# Each node runs a single event-loop fiber that processes RPC messages,
# client requests, and timer events from a central inbox channel. State
# transitions (Follower → Candidate → Leader) happen on this fiber,
# eliminating the need for locks in the consensus core.
#
# ```
# node = Raft::Node.new(
#   id: "node-1",
#   peers: ["node-2", "node-3"],
#   state_machine: my_app,
#   transport: Raft::Transport::InMemory.new("node-1"),
#   log: Raft::Log.new,
# )
# node.start
# result = node.propose("command".to_slice)
# node.stop
# ```
class Raft::Node
  include Follower   # :nodoc:
  include Candidate  # :nodoc:
  include Leader     # :nodoc:
  include Membership # :nodoc:
  include Requests   # :nodoc:

  # :nodoc:
  LOGGER = ::Log.for("raft.node")
  # A leader keeps log entries for peers that lag behind by up to this many
  # snapshot thresholds. Beyond that they get a snapshot, so that a dead peer
  # does not make the log grow forever.
  MAX_RETAINED_SNAPSHOTS = 10_u64

  # This node's unique identifier within the cluster.
  getter id : String
  # The current role of this node.
  getter role : Role
  # The ID of the node believed to be the current leader, or `nil` if unknown.
  getter leader_id : String?
  # Observable counters and state. See `Metrics`.
  getter metrics : Metrics

  # Whether the node takes part in the cluster. `false` before `#start`, after
  # `#stop` and after a failure, see `#error`.
  getter? running : Bool
  # The exception that made the node stop, e.g. from the state machine or the
  # disk. The node cannot be started again. Create a new one, which recovers
  # from the log.
  getter error : Exception?

  # Largest command accepted by `#propose`, in bytes.
  MAX_COMMAND_SIZE = 64 * 1024 * 1024

  # Returns the ID of the current leader, or `nil` if unknown.
  # Alias for `#leader_id`.
  def leader : String?
    @leader_id
  end

  # Returns the list of learner (non-voting) node IDs.
  def learners : Array(String)
    @learners
  end

  # Returns all peer IDs (voters + learners).
  def peers : Array(String)
    @voters + @learners.reject(@id)
  end

  @config : Config
  @voted_for : String?
  @leader_id : String?
  # When `@leader_id` last sent something.
  @leader_contact : Time::Instant?
  @snapshot_buffer : IO::Memory?
  @rtt_monitor : RTTMonitor?

  # Creates a new Raft node.
  #
  # - *id* — unique identifier for this node within the cluster (e.g. `"node-1"`)
  # - *peers* — IDs of the other **voting** nodes (not including self)
  # - *state_machine* — application logic; see `StateMachine`
  # - *transport* — network layer; use `Transport::InMemory` for tests, `Transport::TCP` for production
  # - *log* — replicated log storage; use `Log::InMemory` for tests, `Log::File` for production
  # - *config* — tuning parameters; sensible defaults are provided (see `Config`)
  # - *learners* — IDs of non-voting observer nodes (optional, default empty)
  #
  # Restores state from a prior snapshot. Log entries after the snapshot are
  # applied once a leader confirms that they are committed, so the state machine
  # can lag behind for a moment after a restart.
  def initialize(@id : String, peers : Array(String), @state_machine : StateMachine,
                 @transport : Transport, @log : Raft::Log, config : Config = Config.new,
                 learners : Array(String) = [] of String)
    @config = config.dup # RTT tuning changes it
    @voters = peers
    @learners = learners
    @voter = !learners.includes?(@id)
    @memberships = [] of Membership::State
    @membership_requests = Deque(MembershipRequest).new
    @role = Role::Follower
    @current_term = 0_u64
    @voted_for = nil
    @commit_index = 0_u64
    @last_applied = 0_u64
    @leader_id = nil
    @inbox = Channel(NodeMessage).new(256)
    @rpc_inbox = Channel(RPC::Envelope).new(256)
    @running = false
    @stopping = false
    @stop_from_loop = false
    @stopped = Channel(Nil).new
    @loop_fiber = nil.as(Fiber?)
    @last_contact = Hash(String, Time::Instant).new
    @quorum_lost_at = nil.as(Time::Instant?)
    @transport.node_id = @id
    @election_epoch = 0_u64
    @heartbeat_epoch = 0_u64
    @replicators = Hash(String, Replicator).new
    @pending_requests = Deque(PendingRequest).new
    @votes_received = Set(String).new
    @pre_votes_received = Set(String).new
    @pre_vote_active = false
    @next_index = Hash(String, UInt64).new
    @match_index = Hash(String, UInt64).new
    @snapshot_buffer = nil
    @snapshot_source = {0_u64, 0_u64}
    @last_snapshot_index = 0_u64
    @metrics = Metrics.new
    @rtt_monitor = @config.rtt_tuning? ? RTTMonitor.new(@id, @transport, @config, -> { @role.leader? }) : nil
    @batch_buf = Array(ClientRequest).new(32)
    @deferred_buf = Array(NodeMessage).new(8)
    @apply_buf_indices = Array(UInt64).new(64)
    @apply_buf_commands = Array(Bytes).new(64)

    @memberships << initial_membership(peers, learners)

    meta = @log.load_metadata
    @current_term = meta.current_term
    @voted_for = meta.voted_for
    @metrics.term = @current_term

    # In active-passive mode applied commands can be undone, see `#undo_applied`
    @initial_state = @config.active_passive? ? @state_machine.snapshot : Bytes.empty

    if snap = @log.load_snapshot
      snap_index, _snap_term, snap_data = snap
      restore_snapshot(snap_index, snap_data)
      @last_applied = snap_index
      @commit_index = snap_index
      @last_snapshot_index = snap_index
      @metrics.commit_index = snap_index
      @metrics.applied_index = snap_index
    end

    # Entries after the snapshot may never have reached a majority, so they must
    # not be applied yet. The membership is different: a node always uses the
    # latest one in its log, committed or not.
    @log.each_in_range(@log.first_index, @log.last_index) { |entry| adopt_membership_entry(entry) }
    apply_membership
  end

  # Starts the node's event loop, transport, and election timer.
  #
  # Returns immediately — the consensus logic runs in background fibers.
  # Call `#stop` to shut down.
  def start : Nil
    return if @running
    raise Error::Shutdown.new("A stopped node cannot be started again") if @stopping
    @transport.start(@rpc_inbox)
    @running = true
    spawn_rpc_bridge
    reset_election_timer
    spawn_event_loop
    @rtt_monitor.try(&.start(peers))
    LOGGER.info { "Node #{@id} started" }
  end

  # Takes a snapshot of the current state machine and compacts the log.
  #
  # Called automatically when the number of applied entries since the last
  # snapshot exceeds `Config#snapshot_threshold`. Can also be called manually.
  def snapshot : Nil
    # After a failure the state may not match `@last_applied`
    raise Error::Shutdown.new("Node has failed", cause: @error) if @error

    if @running && Fiber.current != @loop_fiber
      done = Channel(Nil).new
      begin
        @inbox.send(SnapshotRequest.new(done))
        done.receive?
      rescue Channel::ClosedError
        # stopping, which includes a snapshot
      end
      raise Error::Shutdown.new("Node has failed", cause: @error) if @error
      return
    end
    take_snapshot(compact_to: @last_applied)
  end

  # Snapshots the state at `@last_applied`, but removes only the log entries up
  # to *compact_to*.
  private def take_snapshot(compact_to : UInt64) : Nil
    return if @last_applied <= @last_snapshot_index
    data = encode_snapshot(@state_machine.snapshot)
    term = @log.term_at(@last_applied) || raise Error::LogCorrupted.new("Applied entry #{@last_applied} is missing")
    @log.save_snapshot(@last_applied, term, data, compact_to)
    @last_snapshot_index = @last_applied
    prune_memberships
    @metrics.snapshots_taken += 1
    LOGGER.info { "Node #{@id} snapshot taken (index=#{@last_applied}, compacted to #{compact_to})" }
  end

  # Gracefully shuts down the node, stopping replicators and the transport.
  # Takes a final snapshot before stopping for fast recovery on restart.
  #
  # Waits until the event loop has finished. Raises if the final snapshot fails.
  def stop : Nil
    return unless @running
    @running = false
    # The state machine may call this, but cannot wait for itself. Not even for
    # room in the inbox, which only the event loop empties.
    if Fiber.current == @loop_fiber
      @stop_from_loop = true
      return
    end
    request_stop
    @stopped.receive?
    @error.try { |ex| raise ex }
  end

  # Proposes a command to the cluster for replication.
  #
  # Blocks the calling fiber until the command is committed by a majority
  # and applied to the state machine. Returns the state machine's response.
  #
  # Raises `Error::NotLeader` if this node is not the current leader, or stops
  # being the leader. In the latter case the command may still be committed by
  # the next leader, so make commands idempotent if you retry them.
  # Raises `Error::Shutdown` if the node has been stopped.
  # Raises `Error::Timeout` if there is no result after *timeout*.
  # Raises `Error::CommandTooLarge` for more than `MAX_COMMAND_SIZE` bytes.
  def propose(command : Bytes, timeout : Time::Span? = nil) : Bytes
    if command.size > MAX_COMMAND_SIZE
      raise Error::CommandTooLarge.new("Command of #{command.size} bytes exceeds #{MAX_COMMAND_SIZE}")
    end
    channel = Channel(ClientResponse).new(1)
    submit(ClientRequest.new(command, channel), channel, timeout)
  end

  # Performs a linearizable read by confirming leadership via a quorum round,
  # then applying the read command directly to the state machine.
  #
  # The command is not replicated, so it must not change the state.
  #
  # Raises the same errors as `#propose`, and those of the state machine.
  def read(command : Bytes, timeout : Time::Span? = nil) : Bytes
    channel = Channel(ClientResponse).new(1)
    submit(ClientRequest.new(Bytes.empty, channel, read: command), channel, timeout)
  end

  # Sets the block that answers `#request` when this node is the leader. It gets
  # the ID of the asking node and the data, and returns the answer.
  #
  # Set it on all nodes, since each can become the leader, and before `#start`.
  # Each request runs in its own fiber, so the block may wait, e.g. in `#propose`.
  # If it raises, `#request` raises `Error::RequestFailed` with the message.
  def on_request(&block : String, Bytes -> Bytes) : Nil
    @request_handler = block
  end

  # Sends *data* to the leader and returns the answer of its `#on_request` block.
  #
  # Works on every node. On the leader itself, the block is called directly.
  # Nothing is replicated or repeated; the block can use `#propose` for that.
  #
  # Raises `Error::NotLeader` if there is no known leader, or the asked node is
  # no longer the leader. The block has then not run, unless it raised this itself.
  # Raises `Error::RequestFailed` if the block raised.
  # Raises `Error::Timeout` if there is no answer after *timeout*, and
  # `Error::Shutdown` if this node stops. The block may still have run.
  # Raises `Error::CommandTooLarge` for more than `MAX_COMMAND_SIZE` bytes.
  #
  # All nodes need version 0.5.0 or newer. Older ones close the connection.
  def request(data : Bytes, timeout : Time::Span = 5.seconds) : Bytes
    if data.size > MAX_COMMAND_SIZE
      raise Error::CommandTooLarge.new("Request of #{data.size} bytes exceeds #{MAX_COMMAND_SIZE}")
    end
    send_request(data, timeout)
  end

  # Hands *request* to the event loop and waits for the answer.
  private def submit(request : NodeMessage, channel : Channel(ClientResponse), time : Time::Span?) : Bytes
    raise Error::Shutdown.new("Node is shut down", cause: @error) unless @running
    raise Error::NotLeader.new(@leader_id) unless @role.leader?

    begin
      @inbox.send(request)
    rescue Channel::ClosedError
      raise Error::Shutdown.new("Node is shut down", cause: @error)
    end

    if time
      select
      when response = channel.receive
      when timeout(time)
        raise Error::Timeout.new("No result after #{time}")
      end
    else
      response = channel.receive
    end
    return response.data if response.success?
    raise(response.error || Error::NotLeader.new(response.leader_hint))
  end

  # Adds a new voting peer to the cluster.
  #
  # Like all membership changes, this blocks until the change is committed.
  # Changes are carried out one at a time, so concurrent calls wait for each
  # other. Must be called on the leader node.
  #
  # The new peer counts toward the quorum immediately. Prefer `add_learner`
  # followed by `promote_learner`, so that it can catch up first.
  #
  # Raises `Error::ConfigChange` if the peer already exists.
  # Raises `Error::NotLeader` if this node is not the leader, or stops being the
  # leader before the change is committed.
  # Raises `Error::Timeout` if the change is not committed after *timeout*. It
  # may still be committed later.
  def add_peer(peer_id : String, timeout : Time::Span? = nil) : Nil
    change_membership(:add_voter, peer_id, timeout)
  end

  # Adds a new non-voting learner to the cluster and blocks until the change is
  # committed.
  #
  # The learner receives log replication and snapshots but does not
  # participate in elections or quorum. Use `promote_learner` to
  # convert to a voting member once caught up.
  #
  # Raises `Error::ConfigChange` if the peer already exists.
  # Raises `Error::NotLeader` like `add_peer`.
  def add_learner(peer_id : String, timeout : Time::Span? = nil) : Nil
    change_membership(:add_learner, peer_id, timeout)
  end

  # Promotes a learner to a voting member and blocks until the change is
  # committed.
  #
  # Raises `Error::ConfigChange` if the peer is not a learner.
  # Raises `Error::NotLeader` like `add_peer`.
  def promote_learner(peer_id : String, timeout : Time::Span? = nil) : Nil
    change_membership(:promote, peer_id, timeout)
  end

  # Removes a peer (voter or learner) from the cluster and blocks until the
  # change is committed.
  #
  # The removed node is not told, so stop it afterwards. To remove the leader,
  # stop it and call this on its successor.
  #
  # Raises `Error::ConfigChange` if the peer does not exist or is the leader.
  # Raises `Error::NotLeader` like `add_peer`.
  def remove_peer(peer_id : String, timeout : Time::Span? = nil) : Nil
    change_membership(:remove, peer_id, timeout)
  end

  private def change_membership(change : MembershipRequest::Change, peer_id : String, timeout : Time::Span?) : Nil
    channel = Channel(ClientResponse).new(1)
    submit(MembershipRequest.new(change, peer_id, channel), channel, timeout)
  end

  private def spawn_rpc_bridge : Nil
    spawn do
      loop { @inbox.send(@rpc_inbox.receive) }
    rescue Channel::ClosedError
    end
  end

  private def spawn_event_loop : Nil
    spawn(name: "raft-node-#{@id}") do
      @loop_fiber = Fiber.current
      begin
        until @stopping || @stop_from_loop
          process_next(@inbox.receive)
        end
      rescue ex
        fail(ex)
      end
      shut_down
    end
  end

  private def process_next(msg : NodeMessage) : Nil
    return handle_message(msg) unless msg.is_a?(ClientRequest)

    # Drain all queued ClientRequests into a batch. Non-client messages
    # (RPC envelopes, timer ticks) are deferred and processed first so
    # that a concurrent step-down causes the whole batch to be rejected
    # rather than appended under a stale term.
    @deferred_buf.clear
    @batch_buf << msg
    loop do
      select
      when next_msg = @inbox.receive
        if next_msg.is_a?(ClientRequest)
          @batch_buf << next_msg
        else
          @deferred_buf << next_msg
        end
      else
        break
      end
    end
    @deferred_buf.each { |deferred_msg| handle_message(deferred_msg) }
    handle_client_request_batch(@batch_buf)
    @batch_buf.clear
  end

  # Makes the node stop because of *ex*. It must not carry on: the state machine
  # or the log may have done only half of the work.
  private def fail(ex : Exception) : Nil
    return if @error || @stopping
    @error = ex
    @running = false
    LOGGER.error(exception: ex) { "Node #{@id} failed and stops" }
    return if Fiber.current == @loop_fiber
    request_stop
  end

  private def request_stop : Nil
    @inbox.send(StopRequest.new)
  rescue Channel::ClosedError
    # stopped already
  end

  # The end of the event loop, whether by `#stop` or a failure.
  private def shut_down : Nil
    @stopping = true
    @running = false
    @rtt_monitor.try(&.stop)
    stop_replicators
    cancel_heartbeat_timer
    cancel_election_timer
    @role = Role::Follower
    @metrics.role = "follower"
    @leader_id = nil
    reject_pending_requests(Error::Shutdown.new("Node is shut down", cause: @error))
    reject_open_requests

    begin
      snapshot unless @error
    rescue ex
      @error = ex
      LOGGER.error(exception: ex) { "Node #{@id} could not take the final snapshot" }
    end
    @transport.stop
    @rpc_inbox.close
    @inbox.close
    reject_unprocessed_requests
    LOGGER.info { "Node #{@id} stopped" }
  ensure
    @stopped.close
  end

  # Answers the requests that never made it into `@pending_requests`.
  private def reject_unprocessed_requests : Nil
    @batch_buf.each { |req| reject_unprocessed(req.response_channel) }
    @batch_buf.clear
    while msg = @inbox.receive?
      case msg
      when ClientRequest, MembershipRequest
        reject_unprocessed(msg.response_channel)
      when SnapshotRequest
        msg.done.close # `#shut_down` has just taken one
      end
    end
  end

  private def reject_unprocessed(channel : Channel(ClientResponse)) : Nil
    error = Error::Shutdown.new("Node is shut down", cause: @error)
    select
    when channel.send(ClientResponse.new(success: false, data: Bytes.empty, error: error))
    else # already answered
    end
  end

  private def handle_message(msg : NodeMessage) : Nil
    case msg
    when RPC::Envelope
      rpc = msg.message
      # Messages without a term, and pre-votes, should NOT trigger step-down
      unless rpc.is_a?(RPC::PreVote) || rpc.is_a?(RPC::PreVoteResponse) ||
             rpc.is_a?(RPC::Handshake) || rpc.is_a?(RPC::ErrorMessage) ||
             rpc.is_a?(RPC::Ping) || rpc.is_a?(RPC::Pong) || rpc.is_a?(RPC::ConfigUpdate) ||
             rpc.is_a?(RPC::Request) || rpc.is_a?(RPC::Response)
        check_term(rpc)
      end
      dispatch_rpc(msg.from, rpc)
    when ClientRequest
      handle_client_request_batch([msg])
    when MembershipRequest
      @membership_requests << msg
      @role.leader? ? process_membership_changes : reject_pending_requests
    when TimerTick
      handle_timer(msg)
    when SnapshotRequest
      handle_snapshot_request(msg)
    when StopRequest
      @stopping = true
    end
  end

  private def handle_snapshot_request(request : SnapshotRequest) : Nil
    take_snapshot(compact_to: @last_applied)
  rescue ex
    fail(ex)
    @stopping = true
  ensure
    request.done.close
  end

  private def dispatch_rpc(from : String, msg : RPC::Message) : Nil
    case msg
    when RPC::AppendEntries           then handle_append_entries(msg)
    when RPC::AppendEntriesResponse   then handle_append_entries_response(from, msg)
    when RPC::RequestVote             then handle_request_vote(msg)
    when RPC::RequestVoteResponse     then handle_request_vote_response(from, msg)
    when RPC::InstallSnapshot         then handle_install_snapshot(msg)
    when RPC::InstallSnapshotResponse then handle_install_snapshot_response(from, msg)
    when RPC::PreVote                 then handle_pre_vote(msg)
    when RPC::PreVoteResponse         then handle_pre_vote_response(from, msg)
    when RPC::Ping                    then @transport.send(from, RPC::Pong.new(sequence: msg.sequence))
    when RPC::Pong                    then @rtt_monitor.try(&.record_pong(from, msg.sequence))
    when RPC::ConfigUpdate            then handle_config_update(msg)
    when RPC::Request                 then handle_request(from, msg)
    when RPC::Response                then handle_response(msg)
    when RPC::Handshake               then nil # consumed during connection setup
    when RPC::ErrorMessage            then nil # consumed during connection setup
    end
  end

  private def check_term(msg : RPC::Message) : Nil
    term = msg.term
    if term > @current_term
      step_down(term)
    end
  end

  private def step_down(new_term : UInt64) : Nil
    LOGGER.debug { "Node #{@id} stepping down (term #{@current_term} → #{new_term})" }
    @current_term = new_term
    @voted_for = nil
    @leader_id = nil
    @pre_vote_active = false
    become_follower unless @role.follower?
    persist_state
  end

  private def become_follower : Nil
    was_leader = @role.leader?
    @role = Role::Follower
    @metrics.role = "follower"
    if was_leader
      stop_replicators
      reject_pending_requests
      cancel_heartbeat_timer
    end
    reset_election_timer
  end

  private def persist_state : Nil
    @metrics.term = @current_term
    @log.save_metadata(Raft::Log::Metadata.new(
      current_term: @current_term,
      voted_for: @voted_for,
    ))
  end

  private def apply_committed_entries : Nil
    @metrics.commit_index = @commit_index
    return if @last_applied >= @commit_index

    @apply_buf_indices.clear
    @apply_buf_commands.clear

    @log.each_in_range(@last_applied + 1, @commit_index) do |entry|
      @last_applied = entry.index
      @metrics.entries_applied += 1
      if entry.entry_type.op?
        @apply_buf_indices << entry.index
        @apply_buf_commands << entry.data
      elsif entry.entry_type.noop?
        flush_apply_batch
        resolve_pending(entry.index, Bytes.empty) if @role.leader?
      elsif entry.entry_type.config?
        flush_apply_batch
        resolve_pending(entry.index, Bytes.empty) if @role.leader?
      end
    end

    flush_apply_batch
    @metrics.applied_index = @last_applied

    # Auto-snapshot when threshold is exceeded.
    # The leader keeps the entries that some peer has not replicated yet, to
    # avoid having to send that peer the whole snapshot.
    threshold = @config.snapshot_threshold
    if threshold > 0 && (@last_applied - @last_snapshot_index) >= threshold.to_u64
      compact_to = @last_applied
      if @role.leader? && !@match_index.empty?
        limit = threshold.to_u64 * MAX_RETAINED_SNAPSHOTS
        oldest = @last_applied > limit ? @last_applied - limit : 0_u64
        compact_to = @match_index.values.min.clamp(oldest, @last_applied)
      end
      take_snapshot(compact_to)
    end
  end

  private def flush_apply_batch : Nil
    return if @apply_buf_commands.empty?
    results = @state_machine.apply(@apply_buf_commands)
    if @role.leader?
      @apply_buf_indices.each_with_index { |idx, i| resolve_pending(idx, results[i]) }
    end
    @apply_buf_indices.clear
    @apply_buf_commands.clear
  end

  private def handle_config_update(msg : RPC::ConfigUpdate) : Nil
    return unless @config.rtt_tuning?
    @config.heartbeat_interval = msg.heartbeat_interval
    @config.election_timeout_min = msg.election_timeout_min
    @config.election_timeout_max = msg.election_timeout_max
    LOGGER.info do
      "Node #{@id} RTT config received: heartbeat=#{msg.heartbeat_interval}ms " \
      "election=#{msg.election_timeout_min}-#{msg.election_timeout_max}ms"
    end
  end

  private def reset_election_timer : Nil
    @election_epoch += 1
    epoch = @election_epoch
    spawn do
      ms = rand(@config.election_timeout_min..@config.election_timeout_max)
      sleep ms.milliseconds
      if @running && epoch == @election_epoch
        @inbox.send(TimerTick.new(TimerTick::Kind::Election, epoch)) rescue nil
      end
    end
  end

  private def cancel_election_timer : Nil
    @election_epoch += 1
  end

  private def handle_timer(tick : TimerTick) : Nil
    case tick.kind
    when .election?
      return unless tick.epoch == @election_epoch
      # Learners and removed nodes must not participate in elections
      start_pre_vote if !@role.leader? && @voter
    when .heartbeat?
      return unless @role.leader? && tick.epoch == @heartbeat_epoch
      check_quorum
    end
  end
end

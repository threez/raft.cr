# Cluster membership: which nodes vote and which only learn.
#
# A node uses the latest membership in its log, committed or not, as Raft
# requires. `@memberships` keeps the older ones that are still needed to undo a
# change whose entry gets truncated. The last element is always in effect.
#
# :nodoc:
module Raft::Node::Membership
  # Format of a `Config` entry. Version 1 (up to 0.2.3) omitted the leader.
  MEMBERSHIP_VERSION = 2_u8

  # Marks snapshot data that starts with the membership. Without it the data is
  # a bare state machine snapshot, as written by versions up to 0.2.3.
  SNAPSHOT_MAGIC = "RAFTSNP2".to_slice

  # The membership introduced by the log entry *index*. Unlike `@voters`,
  # *voters* is the same on every node, because it includes the node itself.
  record State, index : UInt64, voters : Array(String), learners : Array(String)

  private def initial_membership(peers : Array(String), learners : Array(String)) : State
    voters = learners.includes?(@id) ? peers : peers + [@id]
    State.new(0_u64, voters, learners)
  end

  private def adopt_membership(state : State) : Nil
    @memberships << state
    apply_membership
  end

  # Adopts the memberships in *entries*, which must already be in the log.
  private def adopt_memberships(entries : Enumerable(Log::Entry)) : Nil
    entries.each { |entry| adopt_membership_entry(entry) }
  end

  private def adopt_membership_entry(entry : Log::Entry) : Nil
    return unless entry.entry_type.config? && entry.index > @memberships.last.index
    if decoded = decode_membership(IO::Memory.new(entry.data))
      adopt_membership(State.new(entry.index, *decoded))
    else
      LOGGER.warn { "Node #{@id} ignores membership entry #{entry.index} written by an old version" }
    end
  end

  # Undoes the memberships of entries from *index* on, which get truncated.
  private def rollback_memberships(index : UInt64) : Nil
    return if @memberships.last.index < index
    while @memberships.size > 1 && @memberships.last.index >= index
      @memberships.pop
    end
    apply_membership
  end

  # Drops memberships that can no longer come back into effect.
  private def prune_memberships : Nil
    while @memberships.size > 1 && @memberships[1].index <= @last_applied
      @memberships.shift
    end
  end

  private def apply_membership : Nil
    state = @memberships.last
    @voter = state.voters.includes?(@id)
    @voters = state.voters.reject(@id)
    @learners = state.learners
    LOGGER.info { "Node #{@id} membership: voters=#{state.voters} learners=#{state.learners}" }
    @rtt_monitor.try(&.peers=(peers))
    update_replicators if @role.leader?
  end

  # Appends the next queued change once the previous one is committed. Two
  # overlapping changes could produce two disjoint majorities. For the same
  # reason a new leader must first commit an entry of its own term.
  private def process_membership_changes : Nil
    while @role.leader? && @memberships.last.index <= @commit_index &&
          @log.term_at(@commit_index) == @current_term
      request = @membership_requests.shift?
      return unless request
      begin
        voters, learners = changed_membership(request)
      rescue ex : Error::ConfigChange
        request.response_channel.send(ClientResponse.new(success: false, data: Bytes.empty, error: ex))
        next
      end
      append_membership(voters, learners, request.response_channel)
    end
  end

  private def changed_membership(request : MembershipRequest) : {Array(String), Array(String)}
    peer = request.peer_id
    current = @memberships.last
    voters, learners = current.voters, current.learners
    known = voters.includes?(peer) || learners.includes?(peer)

    case request.change
    in .add_voter?
      raise Error::ConfigChange.new("Peer #{peer} already exists") if known
      {voters + [peer], learners}
    in .add_learner?
      raise Error::ConfigChange.new("Peer #{peer} already exists") if known
      {voters, learners + [peer]}
    in .promote?
      raise Error::ConfigChange.new("Peer #{peer} is not a learner") unless learners.includes?(peer)
      {voters + [peer], learners.reject(peer)}
    in .remove?
      raise Error::ConfigChange.new("The leader cannot remove itself") if peer == @id
      raise Error::ConfigChange.new("Peer #{peer} not found") unless known
      {voters.reject(peer), learners.reject(peer)}
    end
  end

  private def append_membership(voters : Array(String), learners : Array(String),
                                channel : Channel(ClientResponse)) : Nil
    entry = Log::Entry.new(
      index: @log.last_index + 1,
      term: @current_term,
      entry_type: Log::EntryType::Config,
      data: encode_membership(voters, learners),
    )
    @log.append(entry)
    @pending_requests << PendingRequest.new(entry.index, channel)
    adopt_membership(State.new(entry.index, voters, learners))
    advance_commit_index
    notify_replicators
  end

  # Prefixes *data* with the membership in effect at `@last_applied`, because
  # the entry that introduced it may be compacted.
  private def encode_snapshot(data : Bytes) : Bytes
    state = @memberships.reverse_each.find { |membership| membership.index <= @last_applied } || @memberships.first
    membership = encode_membership(state.voters, state.learners)
    io = IO::Memory.new(SNAPSHOT_MAGIC.size + 4 + membership.size + data.size)
    io.write(SNAPSHOT_MAGIC)
    io.write_bytes(membership.size.to_u32, IO::ByteFormat::BigEndian)
    io.write(membership)
    io.write(data)
    io.to_slice
  end

  # Restores the state machine and the membership from a snapshot of *index*.
  private def restore_snapshot(index : UInt64, data : Bytes) : Nil
    if data.size >= SNAPSHOT_MAGIC.size + 4 && data[0, SNAPSHOT_MAGIC.size] == SNAPSHOT_MAGIC
      header = data + SNAPSHOT_MAGIC.size
      size = IO::ByteFormat::BigEndian.decode(UInt32, header[0, 4])
      decoded = decode_membership(IO::Memory.new(header[4, size]))
      raise Error::LogCorrupted.new("Snapshot has an unknown membership format") unless decoded
      @memberships.reject! { |state| state.index <= index }
      @memberships.unshift(State.new(index, *decoded))
    end
    @state_machine.restore(IO::Memory.new(state_of_snapshot(data)))
  end

  # The part of a snapshot that belongs to the state machine.
  private def state_of_snapshot(data : Bytes) : Bytes
    return data unless data.size >= SNAPSHOT_MAGIC.size + 4 && data[0, SNAPSHOT_MAGIC.size] == SNAPSHOT_MAGIC
    data += SNAPSHOT_MAGIC.size
    data + (4 + IO::ByteFormat::BigEndian.decode(UInt32, data[0, 4]))
  end

  private def encode_membership(voters : Array(String), learners : Array(String)) : Bytes
    io = IO::Memory.new
    io.write_byte(MEMBERSHIP_VERSION)
    encode_string_list(io, voters)
    encode_string_list(io, learners)
    io.to_slice
  end

  # Returns `nil` for the formats of old versions. Those do not say who wrote
  # them, so the missing leader cannot be added.
  private def decode_membership(io : IO) : {Array(String), Array(String)}?
    return unless io.read_byte == MEMBERSHIP_VERSION
    {decode_string_list(io), decode_string_list(io)}
  end

  private def encode_string_list(io : IO, list : Array(String)) : Nil
    io.write_bytes(list.size.to_u32, IO::ByteFormat::BigEndian)
    list.each do |str|
      io.write_bytes(str.bytesize.to_u16, IO::ByteFormat::BigEndian)
      io.write(str.to_slice)
    end
  end

  private def decode_string_list(io : IO) : Array(String)
    count = io.read_bytes(UInt32, IO::ByteFormat::BigEndian)
    Array(String).new(count.to_i) do
      io.read_string(io.read_bytes(UInt16, IO::ByteFormat::BigEndian))
    end
  end
end

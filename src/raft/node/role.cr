class Raft::Node
  # The three possible states of a Raft node.
  enum Role
    # Passive state. Responds to RPCs and waits for a leader heartbeat.
    Follower
    # Transitional state during an election. Requests votes from peers.
    Candidate
    # Active state. Handles client requests, replicates log, sends heartbeats.
    Leader
  end

  # A client command submitted via `Node#propose`, waiting for commit.
  # :nodoc:
  struct ClientRequest
    getter command : Bytes
    getter response_channel : Channel(ClientResponse)
    # Run against the state machine once *command* is applied, but not replicated.
    getter read : Bytes?

    def initialize(@command : Bytes, @response_channel : Channel(ClientResponse), @read : Bytes? = nil)
    end
  end

  # The result of a client proposal, delivered via the response channel.
  # :nodoc:
  struct ClientResponse
    getter? success : Bool
    getter data : Bytes
    getter leader_hint : String?
    # Why the request failed, unless it is a lack of leadership.
    getter error : Exception?

    def initialize(@success : Bool, @data : Bytes, @leader_hint : String? = nil, @error : Exception? = nil)
    end
  end

  # A membership change, waiting for its turn on the event loop.
  # :nodoc:
  struct MembershipRequest
    enum Change
      AddVoter
      AddLearner
      Promote
      Remove
    end

    getter change : Change
    getter peer_id : String
    getter response_channel : Channel(ClientResponse)

    def initialize(@change : Change, @peer_id : String, @response_channel : Channel(ClientResponse))
    end
  end

  # Internal timer event sent by epoch-gated timer fibers.
  # :nodoc:
  struct TimerTick
    enum Kind
      Election
      Heartbeat
    end

    getter kind : Kind
    getter epoch : UInt64

    def initialize(@kind : Kind, @epoch : UInt64 = 0_u64)
    end
  end

  # Tracks a pending client request awaiting commit.
  # :nodoc:
  record PendingRequest, index : UInt64, channel : Channel(ClientResponse), read : Bytes? = nil

  # Asks the event loop to take a snapshot.
  # :nodoc:
  record SnapshotRequest, done : Channel(Nil)

  # Asks the event loop to shut down.
  # :nodoc:
  struct StopRequest
  end

  # Union of all message types the node event loop processes.
  # :nodoc:
  alias NodeMessage = RPC::Envelope | ClientRequest | MembershipRequest | TimerTick | SnapshotRequest | StopRequest
end

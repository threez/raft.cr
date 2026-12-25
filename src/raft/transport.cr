module Raft
  # Abstract base class for Raft node-to-node communication.
  #
  # Implementations deliver RPC messages between cluster nodes. The library
  # ships with `Transport::InMemory` for testing and `Transport::TCP` for
  # production use.
  abstract class Transport
    # The ID of the node that uses this transport. Set by `Node#initialize`.
    property node_id : String = ""

    # Starts listening for incoming messages.
    #
    # Received messages are wrapped in `RPC::Envelope` (tagged with sender ID)
    # and pushed into the provided *inbox* channel.
    abstract def start(inbox : Channel(RPC::Envelope)) : Nil

    # Sends an RPC message to the peer identified by *peer_id*.
    #
    # Delivery is best-effort. If the peer is unreachable the message is
    # silently dropped — Raft's protocol-level retries handle the loss.
    #
    # The event loop of the node calls this, so it must not block.
    abstract def send(peer_id : String, message : RPC::Message) : Nil

    # Like `#send`, but may block until there is room for the message instead of
    # dropping it. Used for snapshots, which can exceed any buffer.
    def deliver(peer_id : String, message : RPC::Message) : Nil
      send(peer_id, message)
    end

    # Shuts down the transport, closing all connections and listeners.
    abstract def stop : Nil
  end
end

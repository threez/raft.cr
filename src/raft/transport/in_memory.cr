# In-memory transport for testing.
#
# Messages are delivered directly between fibers via a class-level channel
# registry — no sockets involved. Supports partition simulation via
# `partition` / `heal` class methods.
#
# Call `reset` between test cases to clear all registrations and partitions.
class Raft::Transport::InMemory < Raft::Transport
  @@registry = Hash(String, Channel(RPC::Envelope)).new
  @@partitions = Set({String, String}).new
  @@lock = Mutex.new

  # Creates an in-memory transport registered under *node_id*.
  def initialize(@node_id : String)
  end

  @inbox : Channel(RPC::Envelope)?

  def start(inbox : Channel(RPC::Envelope)) : Nil
    @inbox = inbox
    @@lock.synchronize { @@registry[@node_id] = inbox }
  end

  def send(peer_id : String, message : RPC::Message) : Nil
    return unless ch = channel_to(peer_id)
    select
    when ch.send(RPC::Envelope.new(from: @node_id, message: message))
    else # inbox full
    end
  rescue Channel::ClosedError
  end

  def deliver(peer_id : String, message : RPC::Message) : Nil
    channel_to(peer_id).try(&.send(RPC::Envelope.new(from: @node_id, message: message)))
  rescue Channel::ClosedError
  end

  def stop : Nil
    # A restarted node may have registered under the same ID already
    @@lock.synchronize do
      @@registry.delete(@node_id) if @@registry[@node_id]?.same?(@inbox)
    end
  end

  # Clears all registrations and partitions. Call in `before_each` blocks.
  def self.reset : Nil
    @@lock.synchronize do
      @@registry.clear
      @@partitions.clear
    end
  end

  # Simulates a network partition between nodes *a* and *b* (bidirectional).
  def self.partition(a : String, b : String) : Nil
    @@lock.synchronize { @@partitions << {a, b} }
  end

  # Removes the partition between nodes *a* and *b*, restoring connectivity.
  def self.heal(a : String, b : String) : Nil
    @@lock.synchronize do
      @@partitions.delete({a, b})
      @@partitions.delete({b, a})
    end
  end

  # Removes all partitions.
  def self.heal_all : Nil
    @@lock.synchronize { @@partitions.clear }
  end

  private def channel_to(peer_id : String) : Channel(RPC::Envelope)?
    @@lock.synchronize { @@registry[peer_id]? unless partitioned?(peer_id) }
  end

  private def partitioned?(peer_id : String) : Bool
    @@partitions.includes?({@node_id, peer_id}) || @@partitions.includes?({peer_id, @node_id})
  end
end

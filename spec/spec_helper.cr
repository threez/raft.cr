require "spec"
require "../src/raft"

def wait_until(timeout_ms = 2000, &block : -> Bool) : Bool
  deadline = Time.instant + timeout_ms.milliseconds
  loop do
    return true if block.call
    return false if Time.instant > deadline
    sleep 10.milliseconds
  end
end

class PipeIO < IO
  def initialize(@reader : IO, @writer : IO)
  end

  def read(slice : Bytes) : Int32
    @reader.read(slice)
  end

  def write(slice : Bytes) : Nil
    @writer.write(slice)
  end
end

class TestStateMachine < Raft::StateMachine
  @applied = Array(Bytes).new
  # Specs may read on another thread than the node applies
  @lock = Mutex.new

  def applied : Array(Bytes)
    @lock.synchronize { @applied.dup }
  end

  def apply(command : Bytes) : Bytes
    @lock.synchronize { @applied << command }
    command
  end

  def snapshot : Bytes
    io = IO::Memory.new
    @applied.each do |command|
      io.write_bytes(command.size)
      io.write(command)
    end
    io.to_slice
  end

  def restore(io : IO) : Nil
    applied = Array(Bytes).new
    until io.peek.try(&.empty?)
      applied << Bytes.new(io.read_bytes(Int32)).tap { |command| io.read_fully(command) }
    end
    @lock.synchronize { @applied = applied }
  end
end

class TestCluster
  getter nodes : Array(Raft::Node)

  def initialize(size : Int32, config : Raft::Config? = nil)
    Raft::Transport::InMemory.reset
    cfg = config || Raft::Config.new(
      election_timeout_min: 50,
      election_timeout_max: 100,
      heartbeat_interval: 25,
    )
    ids = (1..size).map { |i| "node-#{i}" }
    @nodes = ids.map do |id|
      peers = ids.reject { |peer| peer == id }
      Raft::Node.new(
        id: id,
        peers: peers,
        state_machine: TestStateMachine.new,
        transport: Raft::Transport::InMemory.new(id),
        log: Raft::Log::InMemory.new,
        config: cfg,
      )
    end
  end

  def start : Nil
    @nodes.each(&.start)
  end

  def stop : Nil
    @nodes.each(&.stop)
  end

  def wait_for_leader(timeout_ms = 2000) : Raft::Node
    deadline = Time.instant + timeout_ms.milliseconds
    loop do
      if leader = @nodes.find(&.role.leader?)
        return leader
      end
      raise "No leader elected within timeout" if Time.instant > deadline
      sleep 10.milliseconds
    end
  end

  def leader : Raft::Node?
    @nodes.find(&.role.leader?)
  end
end

# Crystal only prints exceptions that end a fiber. Let the run fail as well.
module Crystal
  class_getter unhandled_in_fibers = Atomic(Int32).new(0)

  def self.print_buffered(message : String, *args, to io : IO, exception = nil, backtrace = nil) : Nil
    @@unhandled_in_fibers.add(1) if message.starts_with?("Unhandled exception in spawn")
    previous_def
  end
end

Spec.after_suite do
  count = Crystal.unhandled_in_fibers.get
  raise "#{count} fiber(s) ended with an unhandled exception, see above" if count > 0
end

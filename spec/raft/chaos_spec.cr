require "../spec_helper"
require "file_utils"

# Runs a cluster while messages get lost, duplicated, delayed and reordered, the
# network splits and nodes crash. Checks what Raft promises:
#
# - All nodes apply the same commands in the same order
# - Every acknowledged command is applied, and none is applied twice
#
# A failure prints its seed. Use `RAFT_CHAOS_SEED` to try it again (the timing
# still differs) and `RAFT_CHAOS_ROUNDS` to run more rounds.
private class ChaosTransport < Raft::Transport::InMemory
  # A crashed node must not send anything anymore.
  property? dead = false

  def initialize(node_id : String, @random : Random, @calm : -> Bool)
    super(node_id)
  end

  def send(peer_id : String, message : Raft::RPC::Message) : Nil
    return if dead?
    return super if @calm.call
    case @random.rand(100)
    when 0...5 then nil
    when 5...8 then 2.times { super }
    when 8...20
      spawn do
        sleep @random.rand(40).milliseconds
        Raft::Transport::InMemory.new(node_id).send(peer_id, message) unless dead?
      end
    else super
    end
  end

  def deliver(peer_id : String, message : Raft::RPC::Message) : Nil
    send(peer_id, message)
  end
end

private class Chaos
  IDS = %w[a b c d e]

  class Member
    getter node : Raft::Node
    getter machine : TestStateMachine
    getter transport : ChaosTransport
    getter log : Raft::Log::File
    getter dir : String

    def initialize(id : String, @dir : String, random : Random, calm : -> Bool)
      @machine = TestStateMachine.new
      @transport = ChaosTransport.new(id, random, calm)
      @log = Raft::Log::File.new(@dir, fsync: false)
      @node = Raft::Node.new(id: id, peers: IDS - [id], state_machine: @machine, transport: @transport, log: @log,
        config: Raft::Config.new(election_timeout_min: 60, election_timeout_max: 120, heartbeat_interval: 15,
          snapshot_threshold: 20, snapshot_chunk_size: 200, max_entries_per_rpc: 7))
      @node.start
    end
  end

  @acknowledged = Set(String).new
  # Clients and nodes run in parallel with `-Dpreview_mt`
  @lock = Mutex.new
  getter crashes = 0
  @calm = false
  @stopping = false
  @generation = 0

  def initialize(seed : UInt64)
    @random = Random.new(seed)
    @base = File.join(Dir.tempdir, "raft-chaos-#{Random::Secure.hex(8)}")
    @members = Hash(String, Member).new
    IDS.each { |id| @members[id] = Member.new(id, File.join(@base, id), @random, -> { @calm }) }
  end

  def acknowledged : Set(String)
    @lock.synchronize { @acknowledged.dup }
  end

  def run(time : Time::Span) : Nil
    deadline = Time.instant + time
    clients = Channel(Nil).new
    4.times { |i| spawn { client(i); clients.send(nil) } }
    # A slow disk can stall everything, hence also a minimum amount of work.
    # Without it the test proves nothing.
    until Time.instant > deadline && crashes >= 3 && acknowledged.size > 10
      raise "no progress" if Time.instant > deadline + 30.seconds
      sleep @random.rand(50..200).milliseconds
      case @random.rand(4)
      when 0, 1 then crash(IDS.sample(@random))
      when 2    then split
      else           Raft::Transport::InMemory.heal_all
      end
    end
    @stopping = true
    4.times { clients.receive }
    @calm = true
    Raft::Transport::InMemory.heal_all
  end

  # Waits until all nodes have applied the same commands.
  def settle : Array(Array(String))
    final = propose_final(10.seconds)
    wait_until(10_000) { states.uniq.size == 1 && states.first.includes?(final) }
    states
  end

  def errors : Array(Exception)
    @members.values.compact_map(&.node.error)
  end

  def stop : Nil
    @members.each_value do |member|
      member.node.stop
      member.log.close
    end
    FileUtils.rm_rf(@base)
  end

  private def states : Array(Array(String))
    @members.values.map(&.machine.applied.map { |command| String.new(command) })
  end

  private def client(number : Int32) : Nil
    count = 0
    until @stopping
      command = "c#{number}-#{count += 1}"
      # Not retried, so each command may appear at most once
      if try_propose(command)
        @lock.synchronize { @acknowledged << command }
      end
      sleep @random.rand(5).milliseconds
    end
  end

  # Every attempt has its own name, since one that timed out can still commit.
  private def propose_final(time : Time::Span) : String
    deadline = Time.instant + time
    attempt = 1
    until try_propose("final-#{attempt}")
      raise "no leader accepts commands" if Time.instant > deadline
      sleep 20.milliseconds
      attempt += 1
    end
    "final-#{attempt}"
  end

  private def try_propose(command : String) : Bool
    leaders = @lock.synchronize { @members.values }.select(&.node.role.leader?)
    return false if leaders.empty?
    leaders.sample(@random).node.propose(command.to_slice, 500.milliseconds)
    true
  rescue Raft::Error
    false
  end

  # Replaces a node by one that starts from the files as they are now. The old
  # one is silenced first, so all it has ever sent is based on these files.
  private def crash(id : String) : Nil
    old = @members[id]
    @generation += 1
    dir = File.join(@base, "#{id}-#{@generation}")
    old.transport.dead = true
    Dir.mkdir_p(dir)
    # With threads the node can still write. The snapshot is always saved before
    # the log gets compacted, so it must not be older than the log.
    %w[log.bin snapshot.bin metadata.bin].each do |name|
      source = File.join(old.dir, name)
      FileUtils.cp(source, dir) if File.exists?(source)
    end
    old.node.stop
    old.log.close
    @crashes += 1
    sleep @random.rand(100).milliseconds
    member = Member.new(id, dir, @random, -> { @calm })
    @lock.synchronize { @members[id] = member }
  end

  private def split : Nil
    Raft::Transport::InMemory.heal_all
    minority = IDS.sample(@random.rand(1..2), @random)
    minority.each do |a|
      (IDS - minority).each { |b| Raft::Transport::InMemory.partition(a, b) }
    end
  end
end

describe "Raft under chaos" do
  after_each { Raft::Transport::InMemory.reset }

  rounds = (ENV["RAFT_CHAOS_ROUNDS"]? || "3").to_i
  first_seed = ENV["RAFT_CHAOS_SEED"]?.try(&.to_u64) || Random.rand(1_000_000_u64)
  rounds.times do |round|
    seed = first_seed + round

    it "keeps its promises (seed #{seed})" do
      Raft::Transport::InMemory.reset
      chaos = Chaos.new(seed)
      begin
        chaos.run(2.seconds)
        states = chaos.settle
        chaos.errors.should be_empty

        states.each(&.should(eq(states.first)))
        applied = states.first
        applied.tally.select { |_, count| count > 1 }.should be_empty
        (chaos.acknowledged.to_a - applied).should be_empty
      ensure
        chaos.stop
      end
    end
  end
end

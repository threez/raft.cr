require "../spec_helper"
require "file_utils"

# Unlike `TestStateMachine` this one has a snapshot, and applying a command
# twice is visible in its state.
private class ListMachine < Raft::StateMachine
  getter applied = [] of String

  def apply(command : Bytes) : Bytes
    @applied << String.new(command)
    command
  end

  def snapshot : Bytes
    @applied.join(",").to_slice
  end

  def restore(io : IO) : Nil
    @applied = io.gets_to_end.split(",", remove_empty: true)
  end
end

private def op(index : Int, term : Int, data = "d#{index}") : Raft::Log::Entry
  Raft::Log::Entry.new(index: index.to_u64, term: term.to_u64, entry_type: Raft::Log::EntryType::Op, data: data.to_slice)
end

private def node(id, peers, machine, log, threshold = 0, timeout = 50)
  Raft::Node.new(
    id: id, peers: peers, state_machine: machine,
    transport: Raft::Transport::InMemory.new(id), log: log,
    config: Raft::Config.new(election_timeout_min: timeout, election_timeout_max: timeout * 2,
      heartbeat_interval: 20, snapshot_threshold: threshold),
  )
end

private def propose_within(node, command, time = 1.second) : Bytes?
  done = Channel(Bytes).new(1)
  spawn { done.send(node.propose(command.to_slice)) }
  select
  when result = done.receive
    result
  when timeout(time)
    nil
  end
end

private def with_dir(&)
  dir = File.join(Dir.tempdir, "raft-test-#{Random::Secure.hex(8)}")
  yield dir
ensure
  FileUtils.rm_rf(dir) if dir
end

describe "Raft recovery" do
  before_each { Raft::Transport::InMemory.reset }
  after_each { Raft::Transport::InMemory.reset }

  it "does not apply uncommitted entries on restart" do
    log = Raft::Log::InMemory.new
    log.append([op(1, 1)])
    machine = ListMachine.new
    node("a", ["b", "c"], machine, log)
    machine.applied.should be_empty
  end

  it "applies the log after a restart once it is committed" do
    with_dir do |dir|
      log = Raft::Log::File.new(dir)
      first = node("a", [] of String, ListMachine.new, log)
      first.start
      wait_until { first.role.leader? }.should be_true
      3.times { |i| first.propose("v#{i}".to_slice) }
      # No `stop`, which would take a snapshot: simulate a crash
      crashed = File.join(dir, "crashed")
      Dir.mkdir(crashed)
      {"log.bin", "metadata.bin"}.each { |name| File.copy(File.join(dir, name), File.join(crashed, name)) }
      first.stop
      log.close

      machine = ListMachine.new
      log = Raft::Log::File.new(crashed)
      second = node("a", [] of String, machine, log)
      second.start
      wait_until { machine.applied.size == 3 }.should be_true
      machine.applied.should eq(%w[v0 v1 v2])
      second.stop
      log.close
    end
  end

  it "keeps accepting proposals across snapshots" do
    machine = ListMachine.new
    solo = node("a", [] of String, machine, Raft::Log::InMemory.new, threshold: 5)
    solo.start
    wait_until { solo.role.leader? }.should be_true
    20.times { |i| propose_within(solo, "v#{i}").should eq("v#{i}".to_slice) }
    machine.applied.should eq((0...20).map { |i| "v#{i}" })
    solo.stop
  end

  it "restores a leader's snapshot without applying commands twice" do
    ids = %w[a b c]
    logs = ids.to_h { |id| {id, Raft::Log::InMemory.new} }
    nodes = ids.map { |id| node(id, ids - [id], ListMachine.new, logs[id], threshold: 5) }
    nodes.each(&.start)
    wait_until { nodes.any?(&.role.leader?) }.should be_true
    leader = nodes.find!(&.role.leader?)
    commands = (0...17).map { |i| "v#{i}" }
    commands.each { |command| leader.propose(command.to_slice) }

    # Restart from the leader's log as it is now, before `stop` takes another
    # snapshot
    index, term, _ = logs[leader.id].load_snapshot.not_nil!
    machine = ListMachine.new
    node(leader.id, ids - [leader.id], machine, logs[leader.id])
    rest = [] of String
    logs[leader.id].each_in_range(index + 1, logs[leader.id].last_index) { |entry| rest << String.new(entry.data) }
    nodes.each(&.stop)

    term.should be > 0
    (machine.applied + rest).should eq(commands)
  end

  it "continues replication after installing a snapshot" do
    machine = ListMachine.new
    follower = node("f", ["l"], machine, Raft::Log::InMemory.new, timeout: 5000)
    follower.start
    leader = Raft::Transport::InMemory.new("l")
    inbox = Channel(Raft::RPC::Envelope).new(10)
    leader.start(inbox)

    leader.send("f", Raft::RPC::InstallSnapshot.new(term: 1_u64, leader_id: "l",
      last_included_index: 9_u64, last_included_term: 1_u64, offset: 0_u64, data: "s".to_slice, done: true))
    inbox.receive
    leader.send("f", Raft::RPC::AppendEntries.new(term: 1_u64, leader_id: "l",
      prev_log_index: 9_u64, prev_log_term: 1_u64, entries: [op(10, 1)], leader_commit: 10_u64))
    response = inbox.receive.message.as(Raft::RPC::AppendEntriesResponse)
    response.success?.should be_true
    response.match_index.should eq(10)
    machine.applied.should eq(%w[s d10])

    # A leader that starts further back overlaps the compacted part
    leader.send("f", Raft::RPC::AppendEntries.new(term: 1_u64, leader_id: "l",
      prev_log_index: 7_u64, prev_log_term: 1_u64, entries: (8..11).map { |i| op(i, 1) }, leader_commit: 11_u64))
    inbox.receive.message.as(Raft::RPC::AppendEntriesResponse).success?.should be_true
    machine.applied.should eq(%w[s d10 d11])
    follower.stop
  end
end

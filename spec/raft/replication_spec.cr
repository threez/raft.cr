require "../spec_helper"

private alias InMemory = Raft::Transport::InMemory
private alias RPC = Raft::RPC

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

private record Member, node : Raft::Node, machine : ListMachine, log : Raft::Log

private STARTED = [] of Raft::Node

# Also after a failure, as leftover nodes would disturb the next spec.
private def clean_up : Nil
  STARTED.each { |node| node.stop rescue nil }
  STARTED.clear
  InMemory.reset
end

private def member(id : String, peers : Array(String), timeout = 60, log = Raft::Log::InMemory.new, learners = [] of String) : Member
  machine = ListMachine.new
  config = Raft::Config.new(election_timeout_min: timeout, election_timeout_max: timeout * 2,
    heartbeat_interval: 20, snapshot_threshold: 0, snapshot_chunk_size: 4)
  node = Raft::Node.new(id: id, peers: peers, state_machine: machine, transport: InMemory.new(id),
    log: log, config: config, learners: learners)
  STARTED << node
  Member.new(node, machine, log)
end

# Has applied "one" (entry 2) and "two" (entry 3) on its own.
private def diverged_node(snapshot_after : Int32) : {FakePeer, Raft::Node, ListMachine}
  winner = FakePeer.new("l")
  machine = ListMachine.new
  node = Raft::Node.new(id: "a", peers: ["l"], state_machine: machine, transport: InMemory.new("a"),
    log: Raft::Log::InMemory.new, config: Raft::Config.new(election_timeout_min: 60, election_timeout_max: 120,
    heartbeat_interval: 20, snapshot_threshold: 0, active_passive: true))
  STARTED << node
  node.start
  wait_until { node.role.leader? }.should be_true
  {"one", "two"}.each_with_index(2) do |command, index|
    node.propose(command.to_slice)
    node.snapshot if index == snapshot_after
  end
  while winner.receive(RPC::Message, 1.millisecond)
  end
  {winner, node, machine}
end

private def cluster(*ids) : Array(Member)
  ids.to_a.map { |id| member(id, ids.to_a - [id]) }
end

private def leader_of(members : Array(Member)) : Member
  wait_until { members.any?(&.node.role.leader?) }.should be_true
  members.find!(&.node.role.leader?)
end

# A peer that is played by the spec.
private class FakePeer
  getter inbox = Channel(RPC::Envelope).new(1000)

  def initialize(id : String)
    @transport = InMemory.new(id)
    @transport.start(@inbox)
  end

  def send(to : String, message : RPC::Message) : Nil
    @transport.send(to, message)
  end

  def receive(type : T.class, time = 1.second) : T? forall T
    deadline = Time.instant + time
    loop do
      left = deadline - Time.instant
      return if left <= Time::Span.zero
      select
      when envelope = @inbox.receive
        message = envelope.message
        return message if message.is_a?(T)
      when timeout(left)
        return
      end
    end
  end
end

private def op(index, term, data = "d#{index}") : Raft::Log::Entry
  Raft::Log::Entry.new(index: index.to_u64, term: term.to_u64, entry_type: Raft::Log::EntryType::Op, data: data.to_slice)
end

private def membership(index, term, voters : Array(String)) : Raft::Log::Entry
  io = IO::Memory.new
  io.write_byte(2_u8)
  {voters, [] of String}.each do |list|
    io.write_bytes(list.size.to_u32, IO::ByteFormat::BigEndian)
    list.each do |id|
      io.write_bytes(id.bytesize.to_u16, IO::ByteFormat::BigEndian)
      io.write(id.to_slice)
    end
  end
  Raft::Log::Entry.new(index: index.to_u64, term: term.to_u64, entry_type: Raft::Log::EntryType::Config, data: io.to_slice)
end

private def append(term, prev, prev_term, entries = [] of Raft::Log::Entry, commit = 0) : RPC::AppendEntries
  RPC::AppendEntries.new(term: term.to_u64, leader_id: "l", prev_log_index: prev.to_u64,
    prev_log_term: prev_term.to_u64, entries: entries, leader_commit: commit.to_u64)
end

private def chunk(offset, data, done, term = 1, index = 9) : RPC::InstallSnapshot
  RPC::InstallSnapshot.new(term: term.to_u64, leader_id: "l", last_included_index: index.to_u64,
    last_included_term: 1_u64, offset: offset.to_u64, data: data.to_slice, done: done)
end

describe "Raft replication" do
  before_each { InMemory.reset }
  after_each { clean_up }

  it "catches up a follower after a partition" do
    members = cluster("a", "b", "c")
    members.each(&.node.start)
    leader = leader_of(members)
    follower = members.find! { |member| member != leader }
    others = members.reject(follower)
    leader.node.propose("v0".to_slice)

    others.each { |member| InMemory.partition(follower.node.id, member.node.id) }
    5.times do |i|
      leader.node.propose("p#{i}".to_slice)
      sleep 25.milliseconds
    end
    others.each { |member| InMemory.heal(follower.node.id, member.node.id) }

    wait_until { follower.machine.applied == %w[v0 p0 p1 p2 p3 p4] }.should be_true
    leader.node.role.leader?.should be_true
    members.each(&.node.stop)
  end

  it "catches up a new follower via a snapshot in several chunks" do
    members = cluster("a", "b", "c")
    members[0].node.start
    members[1].node.start
    leader = leader_of(members)
    commands = (0...10).map { |i| "v#{i}" }
    commands.each { |command| leader.node.propose(command.to_slice) }
    leader.node.snapshot
    leader.node.propose("after".to_slice)

    members[2].node.start
    wait_until { members[2].machine.applied == commands + ["after"] }.should be_true
    members[2].node.metrics.snapshots_installed.should eq(1)
    members.each(&.node.stop)
  end

  it "keeps sending heartbeats and retries while batches are lost" do
    peer = FakePeer.new("f")
    leader = member("a", ["f"])
    leader.node.start
    vote = peer.receive(RPC::PreVote).not_nil!
    peer.send("a", RPC::PreVoteResponse.new(term: 0_u64, vote_granted: true))
    peer.receive(RPC::RequestVote)
    peer.send("a", RPC::RequestVoteResponse.new(term: vote.term, vote_granted: true))

    # Answer the heartbeats, as the leader would step down otherwise, but
    # pretend that the batches got lost
    batches = heartbeats = 0
    deadline = Time.instant + 10.seconds
    until (heartbeats > 10 && batches >= 3) || Time.instant > deadline
      next unless message = peer.receive(RPC::AppendEntries, 50.milliseconds)
      if message.entries.empty?
        heartbeats += 1
        peer.send("a", RPC::AppendEntriesResponse.new(term: vote.term, success: true, match_index: 0_u64))
      else
        batches += 1
      end
    end
    heartbeats.should be > 10
    batches.should be >= 3
    leader.node.stop
  end

  it "tells the leader where a short log ends" do
    leader = FakePeer.new("l")
    follower = member("f", ["l"], timeout: 5000)
    follower.node.start
    leader.send("f", append(1, 0, 0, [op(1, 1), op(2, 1)]))
    leader.receive(RPC::AppendEntriesResponse).not_nil!.match_index.should eq(2)
    leader.send("f", append(1, 5000, 1))
    response = leader.receive(RPC::AppendEntriesResponse).not_nil!
    response.success?.should be_false
    response.match_index.should eq(2)
    follower.node.stop
  end

  it "ignores an incomplete snapshot until it is sent again" do
    leader = FakePeer.new("l")
    follower = member("f", ["l"], timeout: 5000)
    follower.node.start
    leader.send("f", chunk(0, "aaa,", false))
    leader.send("f", chunk(8, "ccc", true)) # the chunk at offset 4 got lost
    2.times { leader.receive(RPC::InstallSnapshotResponse).not_nil!.last_included_index.should eq(0) }
    follower.machine.applied.should be_empty

    leader.send("f", chunk(0, "aaa,", false))
    leader.send("f", chunk(4, "bbb,", false))
    leader.send("f", chunk(8, "ccc", true))
    indexes = Array.new(3) { leader.receive(RPC::InstallSnapshotResponse).not_nil!.last_included_index }
    indexes.should eq([0, 0, 9])
    follower.machine.applied.should eq(%w[aaa bbb ccc])
    follower.node.stop
  end
end

describe "Raft elections" do
  before_each { InMemory.reset }
  after_each { clean_up }

  it "starts one election per pre-vote round" do
    peers = %w[w x y z].to_h { |id| {id, FakePeer.new(id)} }
    node = member("a", peers.keys, timeout: 100).node
    node.start
    peers.each_value { |peer| peer.receive(RPC::PreVote).should_not be_nil }
    peers.each_value(&.send("a", RPC::PreVoteResponse.new(term: 0_u64, vote_granted: true)))
    sleep 30.milliseconds
    node.metrics.elections_started.should eq(1)
    node.stop
  end

  it "remembers its vote after a crash" do
    log = Raft::Log::InMemory.new
    request = RPC::RequestVote.new(term: 5_u64, candidate_id: "p", last_log_index: 0_u64, last_log_term: 0_u64)
    peer = FakePeer.new("p")
    node = member("a", ["p", "q"], log: log).node
    node.start
    peer.send("a", request)
    peer.receive(RPC::RequestVoteResponse).not_nil!.vote_granted?.should be_true
    # What a crash right after the answer would leave behind
    meta = log.load_metadata
    node.stop
    meta.current_term.should eq(5)
    meta.voted_for.should eq("p")
  end

  it "saves the vote for itself before asking for others" do
    log = Raft::Log::InMemory.new
    peer = FakePeer.new("p")
    node = member("a", ["p"], log: log).node
    node.start
    peer.receive(RPC::PreVote)
    peer.send("a", RPC::PreVoteResponse.new(term: 0_u64, vote_granted: true))
    request = peer.receive(RPC::RequestVote).not_nil!
    meta = log.load_metadata
    node.stop
    meta.current_term.should eq(request.term)
    meta.voted_for.should eq("a")
  end

  it "ignores pre-votes that arrive after winning the election" do
    peer = FakePeer.new("p")
    node = member("a", ["p"]).node
    node.start
    peer.receive(RPC::PreVote)
    peer.send("a", RPC::PreVoteResponse.new(term: 0_u64, vote_granted: true))
    term = peer.receive(RPC::RequestVote).not_nil!.term
    # The vote takes so long that the candidate starts another round
    peer.receive(RPC::PreVote).should_not be_nil
    peer.send("a", RPC::RequestVoteResponse.new(term: term, vote_granted: true))
    peer.send("a", RPC::PreVoteResponse.new(term: term, vote_granted: true))
    peer.receive(RPC::AppendEntries).should_not be_nil
    sleep 20.milliseconds
    node.role.leader?.should be_true
    node.metrics.elections_started.should eq(1)
    node.stop
  end

  it "learns a newer term from a refused pre-vote" do
    peer = FakePeer.new("p")
    node = member("a", ["p"]).node
    node.start
    peer.receive(RPC::PreVote).not_nil!.term.should eq(1)
    peer.send("a", RPC::PreVoteResponse.new(term: 7_u64, vote_granted: false))
    wait_until { node.metrics.term == 7 }.should be_true
    node.stop
  end

  it "makes a candidate follow the sender of a snapshot" do
    leader = FakePeer.new("l")
    node = member("f", ["l"], timeout: 500).node
    node.start
    leader.receive(RPC::PreVote, 2.seconds)
    leader.send("f", RPC::PreVoteResponse.new(term: 0_u64, vote_granted: true))
    leader.receive(RPC::RequestVote).should_not be_nil
    node.role.candidate?.should be_true
    leader.send("f", chunk(0, "aaa,", false))
    wait_until(450) { node.role.follower? }.should be_true
    node.leader.should eq("l")
    node.stop
  end
end

# Nodes that commit alone, while another leader may replace what they applied.
describe "Raft active-passive mode" do
  before_each { InMemory.reset }
  after_each { clean_up }

  it "never has two leaders in the same term" do
    InMemory.partition("a", "b")
    config = Raft::Config.new(election_timeout_min: 40, election_timeout_max: 60, heartbeat_interval: 10, active_passive: true)
    nodes = {"a" => "b", "b" => "a"}.map do |id, peer|
      Raft::Node.new(id: id, peers: [peer], state_machine: ListMachine.new, transport: InMemory.new(id),
        log: Raft::Log::InMemory.new, config: config)
    end
    STARTED.concat(nodes)
    nodes.each(&.start)
    wait_until { nodes.all?(&.role.leader?) }.should be_true
    # Entries with the same index and term are considered to be the same
    nodes.map(&.metrics.term).uniq!.size.should eq(2)
  end

  it "rebuilds the state from the snapshot when applied entries are replaced" do
    winner, node, machine = diverged_node(snapshot_after: 2)
    # Entry 1 is the no-op of the node, so "one" is entry 2
    winner.send("a", append(9, 2, 1, [op(3, 9, "new")], commit: 3))
    winner.receive(RPC::AppendEntriesResponse).not_nil!.success?.should be_true
    machine.applied.should eq(%w[one new])
    node.running?.should be_true
    node.stop
  end

  it "takes a snapshot that replaces applied entries" do
    winner, node, machine = diverged_node(snapshot_after: 0)
    winner.send("a", RPC::InstallSnapshot.new(term: 9_u64, leader_id: "l", last_included_index: 3_u64,
      last_included_term: 9_u64, offset: 0_u64, data: "other,".to_slice, done: true))
    winner.receive(RPC::InstallSnapshotResponse).not_nil!.last_included_index.should eq(3)
    machine.applied.should eq(%w[other])
    node.stop
  end

  it "stops if the replaced entries are in its snapshot" do
    winner, node, _ = diverged_node(snapshot_after: 3)
    winner.send("a", append(9, 3, 9, [op(4, 9, "new")], commit: 4))
    wait_until { !node.running? }.should be_true
    node.error.should be_a(Raft::Error::LogCorrupted)
  end
end

describe "Raft membership" do
  before_each { InMemory.reset }
  after_each { clean_up }

  it "survives the loss of the leader that added a peer" do
    members = cluster("a", "b", "c")
    members.each(&.node.start)
    leader = leader_of(members)
    members << member("d", %w[a b c])
    members.last.node.start
    leader.node.add_peer("d")
    leader.node.propose("x".to_slice)

    wait_until { members.all?(&.node.peers.size.==(3)) }.should be_true
    members.each do |member|
      member.node.peers.sort.should eq(%w[a b c d] - [member.node.id])
    end

    leader.node.stop
    rest = members.reject(leader)
    successor = leader_of(rest)
    successor.node.propose("y".to_slice).should eq("y".to_slice)
    sleep 300.milliseconds
    successor.node.role.leader?.should be_true
    wait_until { rest.all?(&.machine.applied.==(%w[x y])) }.should be_true
    rest.each(&.node.stop)
  end

  it "carries out concurrent changes one after the other" do
    members = cluster("a", "b", "c")
    members.each(&.node.start)
    leader = leader_of(members)
    done = Channel(Nil).new
    3.times do |i|
      spawn do
        leader.node.add_learner("l#{i}")
        done.send(nil)
      end
    end
    3.times { done.receive }
    leader.node.learners.sort.should eq(%w[l0 l1 l2])
    expect_raises(Raft::Error::ConfigChange) { leader.node.add_learner("l1") }
    expect_raises(Raft::Error::ConfigChange) { leader.node.remove_peer("nobody") }
    expect_raises(Raft::Error::ConfigChange) { leader.node.remove_peer(leader.node.id) }
    members.each(&.node.stop)
  end

  it "undoes a change that is truncated" do
    leader = FakePeer.new("l")
    follower = member("f", ["l", "m"], timeout: 5000)
    follower.node.start
    leader.send("f", append(1, 0, 0, [op(1, 1), membership(2, 1, %w[l m f n])]))
    leader.receive(RPC::AppendEntriesResponse)
    follower.node.peers.should eq(%w[l m n])
    leader.send("f", append(2, 1, 1, [op(2, 2)]))
    leader.receive(RPC::AppendEntriesResponse)
    follower.node.peers.should eq(%w[l m])
    follower.node.stop
  end

  it "keeps a removed node from starting elections" do
    leader = FakePeer.new("l")
    follower = member("f", ["l", "m"])
    follower.node.start
    leader.send("f", append(1, 0, 0, [membership(1, 1, %w[l m])]))
    leader.receive(RPC::AppendEntriesResponse).should_not be_nil
    while leader.receive(RPC::PreVote, 1.millisecond)
    end
    leader.receive(RPC::PreVote, 300.milliseconds).should be_nil
    follower.node.stop
  end

  it "restores the membership from a snapshot" do
    solo = member("a", [] of String)
    solo.node.start
    leader_of([solo])
    solo.node.add_learner("l1")
    solo.node.snapshot
    solo.log.first_index.should eq(solo.log.last_index + 1)
    solo.node.stop

    member("a", [] of String, log: solo.log).node.learners.should eq(["l1"])
  end

  it "transfers the membership with a snapshot" do
    members = cluster("a", "b", "c")
    members[0].node.start
    members[1].node.start
    leader = leader_of(members)
    leader.node.add_learner("l1")
    leader.node.snapshot
    members[2].node.start
    wait_until { members[2].node.learners == ["l1"] }.should be_true
    members.each(&.node.stop)
  end
end

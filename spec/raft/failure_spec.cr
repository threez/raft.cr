require "../spec_helper"

private class FragileMachine < TestStateMachine
  property? broken = false
  property? raise_on_read = false

  def apply(command : Bytes) : Bytes
    raise "broken" if broken?
    raise "bad read" if raise_on_read? && !command.empty?
    super
  end
end

# Stops its node with the first command, after giving others time to fill the inbox.
private class StoppingMachine < TestStateMachine
  property node : Raft::Node?

  def apply(command : Bytes) : Bytes
    if node = @node
      @node = nil
      sleep 50.milliseconds
      node.stop
    end
    super
  end
end

private def config : Raft::Config
  Raft::Config.new(election_timeout_min: 60, election_timeout_max: 120, heartbeat_interval: 20)
end

private def solo(machine = TestStateMachine.new, log = Raft::Log::InMemory.new) : Raft::Node
  node = Raft::Node.new(id: "a", peers: [] of String, state_machine: machine,
    transport: Raft::Transport::InMemory.new("a"), log: log, config: config)
  node.start
  wait_until { node.role.leader? }.should be_true
  node
end

private def isolate(cluster : TestCluster, node : Raft::Node) : Nil
  cluster.nodes.each { |other| Raft::Transport::InMemory.partition(node.id, other.id) unless other == node }
end

describe "Raft failure handling" do
  before_each { Raft::Transport::InMemory.reset }
  after_each { Raft::Transport::InMemory.reset }

  it "stops a node whose state machine raises" do
    machine = FragileMachine.new
    log = Raft::Log::InMemory.new
    node = solo(machine, log)
    node.propose("ok".to_slice)
    machine.broken = true
    error = expect_raises(Raft::Error::Shutdown) { node.propose("bad".to_slice, 2.seconds) }
    error.cause.try(&.message).should eq("broken")

    node.running?.should be_false
    node.role.leader?.should be_false
    node.error.try(&.message).should eq("broken")
    log.load_snapshot.should be_nil # it would claim that "bad" was applied
    expect_raises(Raft::Error::Shutdown) { node.propose("next".to_slice) }
    expect_raises(Raft::Error::Shutdown) { node.snapshot }
    node.stop # no-op

    # A new node recovers from the log
    recovered = TestStateMachine.new
    node = solo(recovered, log)
    wait_until { recovered.applied.size == 2 }.should be_true
    node.stop
  end

  it "elects another leader when the leader fails" do
    cluster = TestCluster.new(3)
    machine = FragileMachine.new
    # Replace one node by a fragile one, and make it the only candidate at first
    fragile = Raft::Node.new(id: "node-1", peers: ["node-2", "node-3"], state_machine: machine,
      transport: Raft::Transport::InMemory.new("node-1"), log: Raft::Log::InMemory.new,
      config: Raft::Config.new(election_timeout_min: 10, election_timeout_max: 15, heartbeat_interval: 5))
    others = cluster.nodes[1..]
    others.each(&.start)
    fragile.start
    wait_until { fragile.role.leader? }.should be_true
    machine.broken = true
    expect_raises(Raft::Error::Shutdown) { fragile.propose("x".to_slice, 2.seconds) }
    wait_until { others.any?(&.role.leader?) }.should be_true
    others.each(&.stop)
  end

  it "answers every proposal when it is stopped" do
    cluster = TestCluster.new(3)
    cluster.start
    leader = cluster.wait_for_leader
    results = Channel(Exception | Bytes).new(50)
    50.times do |i|
      spawn do
        results.send(leader.propose("p#{i}".to_slice))
      rescue ex
        results.send(ex)
      end
      Fiber.yield if i == 25
    end
    spawn { leader.stop }
    50.times do
      select
      when result = results.receive
        result.should be_a(Raft::Error::Shutdown) if result.is_a?(Exception)
      when timeout(2.seconds)
        fail "a proposal hangs"
      end
    end
    cluster.stop
  end

  it "steps down and rejects proposals without a majority" do
    cluster = TestCluster.new(3)
    cluster.start
    leader = cluster.wait_for_leader
    leader.propose("x".to_slice)
    isolate(cluster, leader)
    expect_raises(Raft::Error::NotLeader) { leader.propose("y".to_slice, 2.seconds) }
    leader.role.follower?.should be_true
    leader.leader.should be_nil
    cluster.stop
  end

  it "steps down even if its timers are always late" do
    log = Raft::Log::InMemory.new
    peers = Channel(Raft::RPC::Envelope).new(1000)
    peer = Raft::Transport::InMemory.new("p")
    peer.start(peers)
    # The heartbeat interval is above the lower election timeout, which looks
    # like a node that is too busy to run its timers in time
    node = Raft::Node.new(id: "a", peers: ["p"], state_machine: TestStateMachine.new,
      transport: Raft::Transport::InMemory.new("a"), log: log,
      config: Raft::Config.new(election_timeout_min: 60, election_timeout_max: 120, heartbeat_interval: 90))
    node.start
    wait_until do
      peer.send("a", Raft::RPC::PreVoteResponse.new(term: 0_u64, vote_granted: true))
      peer.send("a", Raft::RPC::RequestVoteResponse.new(term: node.metrics.term, vote_granted: true))
      node.role.leader?
    end.should be_true
    wait_until { !node.role.leader? }.should be_true
    node.stop
  end

  it "stays the leader when only a minority is missing" do
    cluster = TestCluster.new(3, Raft::Config.new(election_timeout_min: 300, election_timeout_max: 600, heartbeat_interval: 25))
    cluster.start
    leader = cluster.wait_for_leader
    leader.propose("x".to_slice)
    term = leader.metrics.term
    isolate(cluster, cluster.nodes.find! { |node| node != leader })
    sleep 1500.milliseconds
    leader.role.leader?.should be_true
    leader.metrics.term.should eq(term)
    cluster.stop
  end

  it "does not replace a leader that the majority still hears" do
    cluster = TestCluster.new(3)
    cluster.start
    leader = cluster.wait_for_leader
    leader.propose("x".to_slice)
    sleep 100.milliseconds
    term = leader.metrics.term
    # Only the link between the leader and one follower is down
    follower = cluster.nodes.find! { |node| node != leader }
    Raft::Transport::InMemory.partition(leader.id, follower.id)
    sleep 1.second
    leader.role.leader?.should be_true
    leader.metrics.term.should eq(term)
    cluster.stop
  end

  it "stops from within the state machine even if the inbox is full" do
    machine = StoppingMachine.new
    node = solo(machine)
    machine.node = node
    400.times do
      spawn do
        node.propose("x".to_slice)
      rescue Raft::Error
      end
    end
    wait_until { !node.running? }.should be_true
    # The event loop is done once the final snapshot has been taken
    wait_until { node.metrics.snapshots_taken == 1 }.should be_true
  end

  it "gives up a proposal after the timeout" do
    cluster = TestCluster.new(3, Raft::Config.new(election_timeout_min: 300, election_timeout_max: 600, heartbeat_interval: 25))
    cluster.start
    leader = cluster.wait_for_leader(5000)
    isolate(cluster, leader)
    expect_raises(Raft::Error::Timeout) { leader.propose("x".to_slice, 50.milliseconds) }
    cluster.stop
  end

  it "reports an exception in a read without failing the node" do
    machine = FragileMachine.new
    node = solo(machine)
    node.propose("x".to_slice)
    node.read("r".to_slice).should eq("r".to_slice)
    machine.raise_on_read = true
    expect_raises(Exception, "bad read") { node.read("bad".to_slice) }
    node.running?.should be_true
    node.stop
  end

  it "does not keep the log forever for a dead peer" do
    log = Raft::Log::InMemory.new
    logs = {"a" => log, "b" => Raft::Log::InMemory.new}
    nodes = logs.map do |id, node_log|
      Raft::Node.new(id: id, peers: %w[a b dead] - [id], state_machine: TestStateMachine.new,
        transport: Raft::Transport::InMemory.new(id), log: node_log,
        config: Raft::Config.new(election_timeout_min: 60, election_timeout_max: 120, heartbeat_interval: 20, snapshot_threshold: 2))
    end
    nodes.each(&.start)
    wait_until { nodes.any?(&.role.leader?) }.should be_true
    leader = nodes.find!(&.role.leader?)
    40.times { |i| leader.propose("p#{i}".to_slice) }
    leader_log = logs[leader.id]
    leader_log.first_index.should be > 10
    (leader_log.last_index - leader_log.first_index).should be >= 15
    leader.metrics.snapshots_taken.should be > 5
    leader.metrics.snapshots_installed.should eq(0)
    nodes.each(&.stop)
  end

  it "rejects commands that are too large" do
    node = solo
    expect_raises(Raft::Error::CommandTooLarge) { node.propose(Bytes.new(Raft::Node::MAX_COMMAND_SIZE + 1)) }
    node.stop
  end
end

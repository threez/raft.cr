require "../spec_helper"

describe Raft::Metrics do
  it "has zero defaults" do
    metrics = Raft::Metrics.new
    metrics.elections_started.should eq(0_u64)
    metrics.elections_won.should eq(0_u64)
    metrics.proposals_committed.should eq(0_u64)
    metrics.entries_applied.should eq(0_u64)
    metrics.snapshots_installed.should eq(0_u64)
    metrics.term.should eq(0_u64)
    metrics.commit_index.should eq(0_u64)
    metrics.role.should eq("follower")
  end

  it "converts to hash" do
    metrics = Raft::Metrics.new
    metrics.elections_started = 5_u64
    hash = metrics.to_h
    hash["elections_started"].should eq(5_u64)
    hash["role"].should eq("follower")
  end

  it "tracks metrics through cluster operation" do
    Raft::Transport::InMemory.reset
    cluster = TestCluster.new(3)
    cluster.start
    leader = cluster.wait_for_leader

    leader.metrics.elections_won.should be > 0_u64
    leader.metrics.role.should eq("leader")

    leader.propose("test".to_slice)
    leader.metrics.proposals_committed.should be > 0_u64
    leader.metrics.term.should be > 0
    wait_until { cluster.nodes.all?(&.metrics.commit_index.==(leader.metrics.commit_index)) }.should be_true
    cluster.nodes.map(&.metrics.term).uniq!.size.should eq(1)
    wait_until { cluster.nodes.all?(&.metrics.applied_index.==(leader.metrics.commit_index)) }.should be_true

    cluster.stop
  end

  it "knows the indexes of the snapshot after a restart" do
    Raft::Transport::InMemory.reset
    log = Raft::Log::InMemory.new
    build = -> do
      Raft::Node.new(id: "a", peers: [] of String, state_machine: TestStateMachine.new,
        transport: Raft::Transport::InMemory.new("a"), log: log,
        config: Raft::Config.new(election_timeout_min: 50, election_timeout_max: 100, heartbeat_interval: 25))
    end
    node = build.call
    node.start
    wait_until { node.role.leader? }.should be_true
    node.propose("x".to_slice)
    node.stop

    restarted = build.call.metrics
    restarted.applied_index.should eq(2) # the no-op of the leader and "x"
    restarted.commit_index.should eq(2)
  end
end

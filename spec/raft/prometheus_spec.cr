require "../spec_helper"
require "../../src/raft/prometheus"

private def value(families : Array(Prometheus::MetricFamily), name : String, node : String, role : String? = nil) : Float64
  family = families.find! { |candidate| candidate.name == name }
  family.samples.find! do |sample|
    labels = sample.labels.to_h
    labels["node"] == node && labels["raft_role"]? == role
  end.value
end

private def roles(families, node : String) : Array(String)
  %w[follower candidate leader].select { |role| value(families, "raft_role", node, role) == 1 }
end

describe Raft::PrometheusCollector do
  before_each { Raft::Transport::InMemory.reset }

  it "declares all metrics that it exports" do
    collector = Raft::PrometheusCollector.new
    collector.collect.map(&.name).should eq(collector.family_names)
    collector.collect.all?(&.samples.empty?).should be_true
  end

  it "exports the nodes of a cluster" do
    cluster = TestCluster.new(3)
    collector = Raft::PrometheusCollector.new(cluster.nodes)
    registry = Prometheus::Registry.new
    registry.register collector

    families = registry.gather
    value(families, "raft_running", "node-1").should eq(0)
    value(families, "raft_has_leader", "node-1").should eq(0)

    cluster.start
    leader = cluster.wait_for_leader
    3.times { |i| leader.propose("p#{i}".to_slice) }
    leader.snapshot
    wait_until { cluster.nodes.all? { |node| node.leader == leader.id && node.metrics.applied_index >= 4 } }.should be_true

    families = registry.gather
    cluster.nodes.each do |node|
      value(families, "raft_term", node.id).should eq(leader.metrics.term)
      value(families, "raft_commit_index", node.id).should be >= 4 # with the no-op of the leader
      value(families, "raft_applied_index", node.id).should be >= 4
      value(families, "raft_entries_applied_total", node.id).should be >= 4
      value(families, "raft_running", node.id).should eq(1)
      value(families, "raft_has_leader", node.id).should eq(1)
      roles(families, node.id).should eq([node == leader ? "leader" : "follower"])
    end
    value(families, "raft_elections_won_total", leader.id).should be >= 1
    value(families, "raft_elections_started_total", leader.id).should be >= 1
    value(families, "raft_proposals_committed_total", leader.id).should eq(3)
    value(families, "raft_proposal_batches_total", leader.id).should eq(3)
    value(families, "raft_snapshots_taken_total", leader.id).should eq(1)
    value(families, "raft_snapshots_installed_total", leader.id).should eq(0)

    cluster.stop
    families = registry.gather
    roles(families, leader.id).should eq(["follower"])
    value(families, "raft_running", leader.id).should eq(0)
    value(families, "raft_has_leader", leader.id).should eq(0)
  end

  it "can be written in both formats" do
    collector = Raft::PrometheusCollector.new(TestCluster.new(1).nodes.first)
    text = Prometheus::Encoder::Text.encode(collector.collect)
    text.should contain("# TYPE raft_elections_won_total counter\nraft_elections_won_total{node=\"node-1\"} 0\n")
    text.should contain("# TYPE raft_term gauge\nraft_term{node=\"node-1\"} 0\n")
    text.should contain("raft_role{node=\"node-1\",raft_role=\"follower\"} 1\n")
    Prometheus::Parser.new(openmetrics: false).parse(text).size.should eq(Raft::PrometheusCollector::NAMES.size)

    text = Prometheus::Encoder::OpenMetrics.encode(collector.collect)
    text.should contain("# TYPE raft_role stateset\n")
    Prometheus::Parser.new(openmetrics: true).parse(text).size.should eq(Raft::PrometheusCollector::NAMES.size)
  end

  it "accepts each node ID once" do
    old, other = TestCluster.new(2).nodes
    collector = Raft::PrometheusCollector.new(old, other)
    replacement = TestCluster.new(2).nodes.first
    expect_raises(ArgumentError, "node-1") { collector.add(replacement) }
    collector.remove(old)
    collector.add(replacement)
    collector.collect.first.samples.map(&.labels).should eq([[{"node", "node-2"}], [{"node", "node-1"}]])
  end
end

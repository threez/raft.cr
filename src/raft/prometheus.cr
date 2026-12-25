require "prometheus"
require "../raft"

# Exports `Raft::Node`s as Prometheus metrics.
#
# This file is optional and needs the shard
# [prometheus](https://github.com/threez/prometheus.cr). Add it to the
# `shard.yml` of your application and require this file explicitly:
#
# ```
# require "raft"
# require "raft/prometheus"
#
# registry = Prometheus::Registry.new
# registry.register Raft::PrometheusCollector.new(node)
# ```
#
# All values are read when Prometheus scrapes them. Every series has the label
# `node` with the ID of the node. To export several nodes of one process, add
# them all to the same collector, as a registry accepts each metric name once.
#
# - `raft_elections_started_total`, `raft_elections_won_total`
# - `raft_proposals_committed_total`, `raft_proposal_batches_total`
# - `raft_entries_applied_total`
# - `raft_snapshots_installed_total`, `raft_snapshots_taken_total`
# - `raft_term`, `raft_commit_index`, `raft_applied_index`
# - `raft_running`: 0 before the start, after a stop and after a failure
# - `raft_has_leader`: whether the node knows the current leader
# - `raft_role`: one series per role, the current one is 1
class Raft::PrometheusCollector
  include ::Prometheus::Collector

  # Names of all exported metrics.
  NAMES = [
    "raft_elections_started_total",
    "raft_elections_won_total",
    "raft_proposals_committed_total",
    "raft_proposal_batches_total",
    "raft_entries_applied_total",
    "raft_snapshots_installed_total",
    "raft_snapshots_taken_total",
    "raft_term",
    "raft_commit_index",
    "raft_applied_index",
    "raft_running",
    "raft_has_leader",
    "raft_role",
  ]

  @nodes = [] of Node
  # Scrapes can run on another thread
  @lock = Mutex.new

  def self.new(*nodes : Node)
    new(nodes.to_a)
  end

  def initialize(nodes : Enumerable(Node) = [] of Node)
    nodes.each { |node| add(node) }
  end

  # Exports another node. Raises `ArgumentError` if there is one with the same ID.
  def add(node : Node) : Nil
    @lock.synchronize do
      if @nodes.any? { |other| other.id == node.id }
        raise ArgumentError.new("Node #{node.id.inspect} is already exported")
      end
      @nodes << node
    end
  end

  # Stops exporting *node*, e.g. to replace it by a new one with the same ID.
  def remove(node : Node) : Nil
    @lock.synchronize { @nodes.delete(node) }
  end

  def family_names : Array(String)
    NAMES.dup
  end

  def collect : Array(::Prometheus::MetricFamily)
    nodes = @lock.synchronize { @nodes.dup }
    [
      counter("raft_elections_started_total", "Elections started by this node.", nodes, &.metrics.elections_started),
      counter("raft_elections_won_total", "Elections won by this node.", nodes, &.metrics.elections_won),
      counter("raft_proposals_committed_total", "Client requests committed while this node was the leader.", nodes, &.metrics.proposals_committed),
      counter("raft_proposal_batches_total", "Batches of client requests processed while this node was the leader.", nodes, &.metrics.batches_processed),
      counter("raft_entries_applied_total", "Log entries applied since the start.", nodes, &.metrics.entries_applied),
      counter("raft_snapshots_installed_total", "Snapshots installed from a leader.", nodes, &.metrics.snapshots_installed),
      counter("raft_snapshots_taken_total", "Snapshots taken of the state machine.", nodes, &.metrics.snapshots_taken),
      gauge("raft_term", "Current term.", nodes, &.metrics.term),
      gauge("raft_commit_index", "Index of the last log entry known to be committed.", nodes, &.metrics.commit_index),
      gauge("raft_applied_index", "Index of the last log entry applied to the state machine.", nodes, &.metrics.applied_index),
      gauge("raft_running", "Whether the node is running.", nodes) { |node| node.running? ? 1 : 0 },
      gauge("raft_has_leader", "Whether the node knows the current leader.", nodes) { |node| node.leader ? 1 : 0 },
      role(nodes),
    ]
  end

  private def counter(name : String, help : String, nodes : Array(Node), & : Node -> Number) : ::Prometheus::MetricFamily
    family = ::Prometheus::MetricFamily.new(name, help, :counter)
    nodes.each { |node| family.add(name, (yield node).to_f64, [{"node", node.id}]) }
    family
  end

  private def gauge(name : String, help : String, nodes : Array(Node), & : Node -> Number) : ::Prometheus::MetricFamily
    family = ::Prometheus::MetricFamily.new(name, help, :gauge)
    nodes.each { |node| family.add(name, (yield node).to_f64, [{"node", node.id}]) }
    family
  end

  private def role(nodes : Array(Node)) : ::Prometheus::MetricFamily
    family = ::Prometheus::MetricFamily.new("raft_role", "Current role of the node.", :state_set)
    nodes.each do |node|
      current = node.role # read once, so that exactly one is set
      Node::Role.each do |role|
        family.add("raft_role", role == current ? 1.0 : 0.0, [{"node", node.id}, {"raft_role", role.to_s.downcase}])
      end
    end
    family
  end
end

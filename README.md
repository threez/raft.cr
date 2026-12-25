# raft.cr

A Crystal implementation of the [Raft consensus algorithm](https://raft.github.io/raft.pdf) for building distributed systems with strong consistency guarantees.

## Features

- **Leader election** with pre-vote protocol (prevents term inflation from partitioned nodes)
- **Log replication** with conflict detection and per-follower replicator fibers
- **Pluggable transport** -- TCP with TLV framing and HMAC-SHA256 authentication, or in-memory for testing
- **Pluggable storage** -- in-memory or file-backed with crash recovery and log compaction
- **Pluggable state machine** -- implement three methods to replicate any application state
- **Snapshots** -- multi-chunk transfer for lagging followers
- **Dynamic membership** -- add/remove voters, learner (non-voting) members with safe promotion
- **RTT auto-tuning** -- leader measures round-trip time, distributes optimal heartbeat/election timeouts cluster-wide
- **Active-passive mode** -- optional quorum=1 for 2-node clusters (availability over consistency)
- **Metrics** -- elections, proposals, commits, term, and role observable via `node.metrics`
- **Deterministic testing** -- all non-determinism is injected; full cluster tests run in-process

## Installation

Add the dependency to your `shard.yml`:

```yaml
dependencies:
  raft:
    github: threez/raft.cr
```

Then run `shards install`.

## Quick Start

```crystal
require "raft"

# 1. Implement your state machine
class MyApp < Raft::StateMachine
  def apply(command : Bytes) : Bytes
    # execute command, return result
  end

  # Optional: override for bulk optimizations (e.g. a single DB transaction per batch)
  def apply(commands : Array(Bytes)) : Array(Bytes)
    commands.map { |cmd| apply(cmd) }
  end

  def snapshot : Bytes
    # serialize state
  end

  def restore(io : IO) : Nil
    # restore from snapshot
  end
end

# 2. Create and start a node
node = Raft::Node.new(
  id: "node-1",
  peers: ["node-2", "node-3"],
  state_machine: MyApp.new,
  transport: Raft::Transport::TCP.new("0.0.0.0", 7001, {
    "node-2" => {"192.168.1.11", 7002},
    "node-3" => {"192.168.1.12", 7003},
  }, cookie: "shared-secret"),
  log: Raft::Log::File.new("/var/lib/raft/node-1"),
)
node.start

# 3. Propose commands (leader only, blocks until committed)
result = node.propose("SET key value".to_slice)

# Without a timeout this waits as long as the node is the leader. After a timeout or
# a lost leadership the command may still be committed, so retry only commands that
# are idempotent.
result = node.propose("SET key value".to_slice, timeout: 2.seconds)

# 4. Linearizable read (confirms leadership, then reads locally)
value = node.read("GET key".to_slice)

# 5. Membership changes (leader only, block until committed)
node.add_peer("node-4")           # add a voting member
node.add_learner("node-5")        # add a non-voting learner
node.promote_learner("node-5")    # promote to voter once caught up
node.remove_peer("node-4")        # remove a voter or learner

# 6. Shut down
node.stop
```

`StateMachine#apply` must not raise. If it does, or if the disk fails, the node stops
and hands over to the other nodes. Check `node.running?` and `node.error` to restart
the process in that case.

The cookie authenticates the nodes, but the traffic is not encrypted. Use a trusted
network or a tunnel.

### Requests to the Leader

Only the leader accepts `propose`. With `request`, every node can ask the leader to do something,
over the existing connections:

```crystal
# On all nodes, before `start`. Runs on the leader, in a fiber of its own.
node.on_request { |from, data| node.propose(data, timeout: 2.seconds) }

# On any node
result = node.request("SET key value".to_slice, timeout: 3.seconds)
```

After an `Error::Timeout` the leader may still have carried out the request. All nodes need
version 0.5.0 or newer, as older ones close the connection.

### Learner Nodes

A learner is a non-voting member that receives log replication but does not participate in elections or quorum. This allows a new node to catch up on the log safely before becoming a voter -- avoiding the risk of reducing cluster availability during catch-up.

```crystal
# On the leader: add a learner
node.add_learner("new-node")

# With `Transport::TCP`, first call this on all nodes:
# transport.set_peer_address("new-node", "10.0.0.4", 7000)
#
# The learner receives all log entries and snapshots via replication.
# Once it has caught up, promote it to a full voting member:
node.promote_learner("new-node")

# Optionally remove an old member to maintain cluster size:
node.remove_peer("old-node")
```

The membership is stored in the log and in snapshots, and takes precedence over the
`peers` passed to `Raft::Node.new` after a restart. A removed node is not told about
its removal, so stop it afterwards. The leader cannot remove itself: stop it, then
remove it on its successor.

### RTT Auto-Tuning

When enabled, the leader periodically measures round-trip time to all peers via `Ping`/`Pong` probes and automatically adjusts heartbeat and election timeouts following [etcd best practices](https://etcd.io/docs/v3.5/tuning/). The tuned values are distributed to all followers via `ConfigUpdate` RPCs, ensuring cluster-wide consistency.

```crystal
config = Raft::Config.new(
  rtt_tuning: true,          # enable auto-tuning
  rtt_probe_interval: 60,    # probe every 60 seconds (default)
)
```

Tuning formula:
- Heartbeat interval = 1.5x median RTT (at most 5000ms)
- Election timeout min = 10x median RTT
- Election timeout max = 20x median RTT

The configured timeouts are lower limits, since a fast network does not make the
disk any faster.

### Prometheus Metrics

`Raft::PrometheusCollector` exports nodes to Prometheus. It is optional and needs the shard
[prometheus](https://github.com/threez/prometheus.cr) and Crystal >= 1.22. Add it to your `shard.yml`:

```yaml
dependencies:
  prometheus:
    github: threez/prometheus.cr
    version: ~> 0.3.0
```

Then load the collector explicitly:

```crystal
require "raft"
require "raft/prometheus"
require "prometheus/server"

registry = Prometheus::Registry.new
registry.register Raft::PrometheusCollector.new(node)

server = Prometheus::Server.new(registry, port: 9464)
spawn { server.listen }
```

All series have the label `node`. To export several nodes of one process, pass them all to one
collector, or use `add` and `remove`.

- `raft_elections_started_total`, `raft_elections_won_total`
- `raft_proposals_committed_total`, `raft_proposal_batches_total`: counted on the leader
- `raft_entries_applied_total`
- `raft_snapshots_installed_total`, `raft_snapshots_taken_total`
- `raft_term`, `raft_commit_index`, `raft_applied_index`
- `raft_running`: 0 after a stop or a failure
- `raft_has_leader`: 1 if the node knows the current leader
- `raft_role{raft_role="leader"}`: 1 for the current role, 0 for the others

### Active-Passive Mode

For 2-node clusters, standard Raft requires both nodes for quorum — if one fails, the cluster is unavailable. Active-passive mode lowers quorum to 1, allowing either node to operate independently.

```crystal
config = Raft::Config.new(active_passive: true)
```

**Trade-off**: During a network partition, both nodes may accept writes. When the partition heals, the node with the lower term loses its divergent entries and rebuilds its state without them. If they are already part of its snapshot, it stops with an error: delete its data and start it again. Use only when availability is more important than strict consistency.

## Example: Distributed KV Store

A complete 3-node KV store with an HTTP API lives in [`examples/kv_store/`](examples/kv_store/).

```bash
# Build and run the cluster
./examples/kv_store/run.sh

# In another terminal
bin/kv_client put hello world    # store a value
bin/kv_client get hello          # retrieve it
bin/kv_client delete hello       # remove it
bin/kv_client status             # view node metrics
bin/kv_client leader             # find the leader

# Or use curl directly
curl -X PUT localhost:8001/hello -d 'world'
curl localhost:8001/hello
curl localhost:8001/_status
```

The example demonstrates TCP transport, file-backed persistence, HMAC authentication, HTTP API with automatic leader redirection (307), and a CLI client.

To run a load test with [k6](https://k6.io/):

```bash
./examples/kv_store/bench.sh
```

## Architecture

```
Client API (propose / read / add_peer / add_learner / promote_learner / stop)
        |
   Raft::Node  [Follower <-> Candidate <-> Leader]
        |
   Log / RPC / Config
        |
  +-----------+--------------+
  |                          |
StateMachine (yours)    Transport (TCP / InMemory)
```

Each node runs a **single event-loop fiber** -- all state mutations happen on one fiber, eliminating locks. Leader spawns per-follower **replicator fibers** that send `AppendEntries` and heartbeats. Communication uses **TLV binary framing** with HMAC-SHA256 cookie authentication on TCP connections.

See the [design documentation](doc/) for details:
- [Architecture](doc/architecture.md) -- design principles, component diagram, module structure
- [Protocol](doc/protocol.md) -- TLV wire format, handshake protocol, on-disk log format
- [Concurrency](doc/concurrency.md) -- fiber model, epoch-gated timers, replicator design

## API Overview

| Class | Purpose |
|-------|---------|
| `Raft::Node` | Consensus node -- `start`, `stop`, `propose`, `read`, `request`, `on_request`, `add_peer`, `add_learner`, `promote_learner`, `remove_peer` |
| `Raft::StateMachine` | Abstract -- implement `apply`, `snapshot`, `restore` |
| `Raft::Log::InMemory` | In-memory log for testing |
| `Raft::Log::File` | File-backed log with crash recovery |
| `Raft::Transport::TCP` | TCP transport with TLV + HMAC-SHA256 |
| `Raft::Transport::InMemory` | In-process transport for testing (with partition simulation) |
| `Raft::RTTMonitor` | Leader-driven RTT measurement and timeout auto-tuning |
| `Raft::Config` | Election timeouts, heartbeat interval, cookie, RTT tuning, active-passive |
| `Raft::Metrics` | Observable counters -- access via `node.metrics` |

Full API documentation: `crystal docs`

## Development

```bash
make           # clean, format, lint, docs, spec
make spec          # run tests
make lint          # ameba linter
make fmt           # crystal format
make bench         # all benchmarks (codec, log, propose, cluster)
make bench-codec   # RPC encode/decode/roundtrip for all message types
make bench-log     # log append (InMemory + File)
make bench-propose # propose path micro-benchmarks
make bench-cluster # election latency + propose throughput
make bench-mt      # all benchmarks with preview_mt (multi-threaded)
make example       # build KV store server + client
make docs          # generate API docs
```

Requires Crystal >= 1.19.1. Developing raft.cr itself requires Crystal >= 1.22, because of the shard `prometheus`.

## Contributing

1. Fork it (<https://github.com/threez/raft.cr/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## License

[MIT](LICENSE) -- Vincent Landgraf

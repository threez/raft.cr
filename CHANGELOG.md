# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

## [Unreleased]

## [0.5.2] - 2026-12-28

### Changed

- The Prometheus collector is now tested with `prometheus` 0.4. The development
  dependency allows all later 0.x versions; the library code did not change.

## [0.5.1] - 2026-12-27

### Fixed

- A node that lost only its own connection to the leader started elections and
  won them, as the other nodes granted its pre-votes. The leadership then went
  back and forth until the connection was restored. Nodes now refuse pre-votes
  while they hear from the leader.
- `Node#stop` called by the state machine blocked the node forever if its inbox
  was full.

## [0.5.0] - 2026-12-25

### Added

- `Node#request` sends data to the leader from any node and returns its answer.
  The leader answers with the block given to `Node#on_request`. Upgrade all nodes
  before using it: older versions close the connection when they get a request.

## [0.4.0] - 2026-12-25

### Added

- `Raft::PrometheusCollector` exports nodes to Prometheus. It is optional: add the
  shard [prometheus](https://github.com/threez/prometheus.cr) to your application
  and `require "raft/prometheus"`.
- `Metrics#applied_index`.

### Fixed

- `Metrics#commit_index` was 0 after a restart from a snapshot, until the next commit.

## [0.3.0] - 2026-12-25

### Changed

- `log.bin` has a new format with a file header and a CRC32 per record. Existing
  files are converted on open; **older versions cannot read them afterwards**.
- **Breaking** for custom `Raft::Log` implementations: added `first_index`, and
  `save_snapshot` takes an optional `compact_to`. `last_index`, `last_term` and
  `term_at` must keep reporting the last compacted entry.
- After a restart, log entries newer than the snapshot are applied once a leader
  confirms that they are committed, not in `Node#initialize`.
- **Do not mix this version with 0.2.3 or older in one cluster.** Stop all nodes,
  then upgrade. Snapshots and `Config` entries have a new format.
- Membership changes made with older versions are ignored, as they did not record
  the leader. When upgrading, pass the actual members to `Node.new`.
- `add_peer`, `add_learner`, `promote_learner` and `remove_peer` block until the
  change is committed, and are carried out one at a time.
- The TCP handshake is a mutual challenge-response and transmits the node ID. Peers
  must be reachable under the ID they have in `peer_addresses`.
- `Node#stop` waits for the event loop. After an exception in the event loop the
  node stops by itself.
- A leader that lost contact to the majority steps down.
- Custom `Raft::Log` implementations must allow reads from other threads if the
  program uses several.
- `Transport#send` must not block in custom transports. They can implement the new
  `Transport#deliver` for snapshots.
- `Node#peers` never contains the node itself.
- `Config` is a class, and each node works on its own copy.
- RTT tuning no longer goes below the configured timeouts.
- The command given to `Node#read` runs on the event loop. If the state machine
  raises, `read` raises the same exception.
- The leader keeps log entries for a peer that lags behind only up to ten times
  `snapshot_threshold`. After that the peer gets a snapshot.
- `Metrics#snapshots_installed` no longer counts the node's own snapshots; see
  the new `snapshots_taken`.
- `Transport::TCP` copies `peer_addresses`. Use `set_peer_address` for changes.

### Added

- Optional `timeout` for `propose`, `read` and the membership changes.
- `Node#running?` and `Node#error`.
- `Transport::TCP#set_peer_address`.
- `Metrics#snapshots_taken`.
- Limits for frames and commands (`Node::MAX_COMMAND_SIZE`), and batches end after
  1 MiB of commands.

### Fixed

- A slow `fsync` blocked the whole process, which stopped heartbeats and caused
  elections. `Log::File` now writes on a thread of its own (Crystal 1.22 or newer).
- A pre-vote response that arrived after winning the election made the leader
  start another one.
- With `-Dpreview_mt` or a parallel execution context, replicators read the log
  and other state while the event loop changed it. This could crash the process,
  or send entries together with a commit index from another term.
- In active-passive mode, the node that lost its entries after a partition kept
  their effects in its state machine and skipped those of the other node. It now
  rebuilds its state, or stops if the entries are already in its snapshot.
- In active-passive mode both nodes could lead the same term, so that different
  entries looked the same and the nodes never became equal again.
- RTT tuning had no effect on the leader, and ignored membership changes.
- `Metrics` did not keep `term`, `commit_index` and `role` up to date.
- TCP peers were identified by IP address. Clusters with host names, or with more
  than three nodes on one host, did not work.
- An exception in the event loop left a node that looked alive but hung.
- `propose` could hang when the node was stopped or had no majority.
- An unreachable TCP peer blocked the whole node for seconds.
- A recorded handshake could be replayed to authenticate.
- Unauthenticated peers could cause huge memory allocations.
- A follower that missed messages was never contacted again.
- Followers adopted the leader's peer list after a membership change, so they
  counted themselves as a peer, forgot the leader and could not elect a new one.
- Membership changes are undone when their entry is truncated, and survive log
  compaction.
- A lost snapshot chunk led to a corrupt state machine, and a snapshot counted as
  installed after its first chunk.
- Followers far behind catch up in a few round trips instead of one per entry.
- Late pre-vote responses started additional elections.
- A node with an old term but the longest log could prevent any election.
- A candidate did not step down when it received a snapshot from the leader.
- Responses from an earlier term could count as confirmation of newer entries.
- A restart no longer applies uncommitted entries.
- Entries appended while the log was being compacted were lost.
- Entries appended after recovering from an incomplete write were lost on the
  next restart.
- Restoring a snapshot taken by a leader could apply commands twice.
- Followers rejected all entries after installing a snapshot.
- Snapshots recorded the current term instead of the term of their last entry.
- `Log::InMemory` returned wrong entries after compaction, so proposals hung.
- Replicators no longer read the snapshot from disk on every iteration.

## [0.2.1] - 2026-10-11

### Changed

- Bumped `ameba` dev dependency from `~> 1.6.0` to `~> 1.7.0` and updated the
  `lib/ameba/bin/ameba` Makefile rule to explicitly `shards build ameba`
  after `shards install`, since ameba 1.7.0 no longer builds its binary via a
  `postinstall` hook.
- Restructured CI (`.github/workflows/ci.yml`) into separate `lint` (format
  check, ameba lint, compile check) and `test` (specs on Linux and macOS)
  jobs, with shard caching and a pinned Crystal version.

### Added

- Added `fmtcheck`, `fix`, `version`, and `tag` targets to the Makefile.

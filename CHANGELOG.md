# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

## [Unreleased]

### Changed

- `log.bin` has a new format with a file header and a CRC32 per record. Existing
  files are converted on open; **older versions cannot read them afterwards**.
- **Breaking** for custom `Raft::Log` implementations: added `first_index`, and
  `save_snapshot` takes an optional `compact_to`. `last_index`, `last_term` and
  `term_at` must keep reporting the last compacted entry.
- After a restart, log entries newer than the snapshot are applied once a leader
  confirms that they are committed, not in `Node#initialize`.

### Fixed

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

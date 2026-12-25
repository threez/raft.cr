# Wire Protocols

Binary formats used for RPC communication and on-disk persistence.

## TLV Message Framing

Every RPC message on the wire uses Type-Length-Value framing with network
byte order (big-endian):

```
┌──────────┬──────────────┬─────────────────────┐
│ Type     │ Length       │ Value               │
│ 1 byte   │ 4 bytes      │ <Length> bytes      │
│ UInt8    │ UInt32 BE    │ serialized payload  │
└──────────┴──────────────┴─────────────────────┘
```

- **Type**: `RPC::Type` enum value (see table below).
- **Length**: Byte count of the serialized payload (excludes the 5-byte header).
- **Value**: Fields serialized with `IO::ByteFormat::BigEndian`. Strings are
  `UInt16 BE` length-prefixed, byte arrays `UInt32 BE` length-prefixed,
  booleans a single byte (0/1).

### RPC Type Tags

| Tag  | Message                |
|------|------------------------|
| 0x00 | Handshake              |
| 0x01 | RequestVote            |
| 0x02 | RequestVoteResponse    |
| 0x03 | AppendEntries          |
| 0x04 | AppendEntriesResponse  |
| 0x05 | InstallSnapshot        |
| 0x06 | InstallSnapshotResponse|
| 0x07 | PreVote                |
| 0x08 | PreVoteResponse        |
| 0x09 | Ping                   |
| 0x0A | Pong                   |
| 0x0B | ConfigUpdate           |
| 0x0C | Request (since 0.5.0)  |
| 0x0D | Response (since 0.5.0) |
| 0xFF | Error                  |

See `Raft::RPC` source for full struct definitions and `Raft::RPC::Codec` for
the serialization implementation.

## Connection Handshake (Cookie Authentication)

A new TCP connection starts with three `Handshake` frames (type `0x00`). They
prove that both sides know the same cookie, and tell each side the node ID of the
other. On failure, an `Error` frame (type `0xFF`) is sent before closing.

### Protocol Flow

```
Initiator                              Responder
    │                                      │
    │── nonce_i, id_i ───────────────────▶ │
    │                                      │
    │ ◀── nonce_r, id_r, proof_r ───────── │
    │  verify proof_r                      │
    │                                      │
    │── proof_i ─────────────────────────▶ │
    │                                      │  verify proof_i
    │ ═════ TLV Raft messages ═══════════▶ │
```

The proofs are

```
HMAC-SHA256(cookie, role | nonce_i | nonce_r | len(id_i) | id_i | len(id_r) | id_r)
```

where `role` is one byte (`1` initiator, `2` responder) and lengths are
`UInt32 BE`. Both sides contribute a fresh random nonce, so a recorded handshake
cannot be replayed. The comparison takes constant time.

The initiator also checks that `id_r` is the peer it wanted to reach. The
responder attributes all messages on the connection to `id_i`. Messages only flow
from the initiator to the responder; the other direction uses its own connection.

Only the handshake is authenticated. The messages that follow are neither
encrypted nor protected against modification, so use a trusted network or a
tunnel.

### Handshake TLV Payload (type 0x00)

```
┌───────────────────┬────────────────┬─────────────┬──────────┐
│ proof             │ nonce          │ node_id_len │ node_id  │
│ 32 bytes          │ 32 bytes       │ 2 bytes     │ N bytes  │
│ zero in frame 1   │ zero in frame 3│ UInt16 BE   │ UTF-8    │
└───────────────────┴────────────────┴─────────────┴──────────┘
```

### Error TLV Payload (type 0xFF)

```
┌─────────────────┬──────────────┐
│ message_len     │ message      │
│ 2 bytes         │ N bytes      │
│ UInt16 BE       │ UTF-8        │
└─────────────────┴──────────────┘
```

### Limits

- Frames of up to 1 KiB during the handshake, which must finish in 5 seconds per
  read
- Frames of up to 128 MiB afterwards
- Commands of up to 64 MiB (`Node::MAX_COMMAND_SIZE`)

A malformed or oversized frame closes the connection.

See `Raft::Transport::Handshake` source for the implementation.

## On-Disk Log Format

`Raft::Log::File` stores data in three files within its `data_dir`:

### log.bin — Append-only entry file

The file starts with a 24-byte header that names the last compacted entry
(both numbers are 0 if nothing was compacted). The first record in the file is
the entry `base_index + 1`, and indexes have no gaps.

```
┌────────────┬────────────┬────────────┐
│ "RAFTLOG2" │ base_index │ base_term  │
│ 8 bytes    │ 8 bytes    │ 8 bytes    │
│ ASCII      │ UInt64 BE  │ UInt64 BE  │
└────────────┴────────────┴────────────┘
```

Each entry is a fixed-header record:

```
┌──────────┬──────────┬──────────┬───────────┬──────────────┬──────────────┐
│ CRC32    │ Index    │ Term     │ Type      │ Data Length  │ Data         │
│ 4 bytes  │ 8 bytes  │ 8 bytes  │ 1 byte    │ 4 bytes      │ N bytes      │
│ UInt32BE │ UInt64BE │ UInt64BE │ UInt8     │ UInt32BE     │ raw bytes    │
└──────────┴──────────┴──────────┴───────────┴──────────────┴──────────────┘
```

The record header is 25 bytes. The checksum covers everything after itself,
including the data. When the file is opened, an incomplete record at the end
(from a crash mid-write) is cut off. A bad checksum or a gap anywhere else
raises `Error::LogCorrupted`.

Files written by versions up to 0.2.3 have no file header and no checksums.
They are converted on open. Older versions cannot read the converted file.

### metadata.bin — Current term and voted-for

```
┌───────────────┬─────────────────┬──────────────┐
│ current_term  │ voted_for_len   │ voted_for    │
│ 8 bytes       │ 2 bytes         │ N bytes      │
│ UInt64 BE     │ UInt16 BE       │ UTF-8        │
└───────────────┴─────────────────┴──────────────┘
```

Written atomically via tmp+rename. `voted_for_len = 0` means no vote.

### snapshot.bin — State machine snapshot

```
┌───────────────┬───────────────┬──────────────┬──────────────┐
│ last_index    │ last_term     │ data_len     │ data         │
│ 8 bytes       │ 8 bytes       │ 4 bytes      │ N bytes      │
│ UInt64 BE     │ UInt64 BE     │ UInt32 BE    │ raw bytes    │
└───────────────┴───────────────┴──────────────┴──────────────┘
```

Written atomically via tmp+rename. After a successful snapshot, log entries
are compacted (rewritten excluding old entries). This normally removes entries up
to `last_index`, but the leader keeps those that a peer has not replicated yet.

`data` starts with the cluster membership, followed by the bytes returned by
`StateMachine#snapshot`. `InstallSnapshot` transfers the same data:

```
┌────────────┬────────────────┬──────────────┬───────────────┐
│ "RAFTSNP2" │ membership_len │ membership   │ state machine │
│ 8 bytes    │ 4 bytes        │ N bytes      │ N bytes       │
│ ASCII      │ UInt32 BE      │ see below    │ raw bytes     │
└────────────┴────────────────┴──────────────┴───────────────┘
```

Data without this prefix (written up to version 0.2.3) is passed to the state
machine as it is.

### Membership

Used in snapshots and as the data of `Config` entries: a version byte (`2`), then
the voters and the learners. Each list is a `UInt32 BE` count followed by strings
with a `UInt16 BE` length. The voters include the leader. Entries of version 1
(up to 0.2.3) did not, and are ignored.

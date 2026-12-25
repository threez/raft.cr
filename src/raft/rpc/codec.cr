module Raft::RPC
  # TLV (Type-Length-Value) binary serialization for Raft RPC messages.
  #
  # Wire format: `[type: 1 byte][length: 4 bytes BigEndian][payload: N bytes]`
  #
  # Strings are length-prefixed with `UInt16 BE`, byte arrays with `UInt32 BE`,
  # booleans as a single byte (0 or 1), and integers as big-endian fixed-width.
  module Codec
    # :nodoc:
    FORMAT = IO::ByteFormat::BigEndian
    # :nodoc:
    ENTRY_HEADER_SIZE = 21 # 8 (index) + 8 (term) + 1 (type) + 4 (data_len)

    # Largest payload accepted by `decode`, so that a broken length field cannot
    # exhaust the memory.
    MAX_FRAME_SIZE = 128 * 1024 * 1024

    # Shared encode buffer — avoids allocating a new IO::Memory per encode.
    # Grows automatically for larger messages and retains capacity across calls.
    # Guarded by a mutex for safety under preview_mt (multi-threaded mode).
    @@encode_buf = IO::Memory.new(512)
    @@encode_mu = Mutex.new

    # Encodes an RPC message as a TLV frame and writes it to *io*.
    def self.encode(message : Message, io : IO) : Nil
      @@encode_mu.synchronize do
        @@encode_buf.clear
        encode_payload(message, @@encode_buf)
        bytes = @@encode_buf.to_slice

        io.write_byte(message.type.value)
        io.write_bytes(bytes.size.to_u32, FORMAT)
        io.write(bytes)
      end
    end

    # Encodes an RPC message and returns the TLV frame as `Bytes`.
    def self.encode(message : Message) : Bytes
      io = IO::Memory.new
      encode(message, io)
      io.to_slice
    end

    # Reads a TLV frame from *io* and returns the decoded RPC message.
    #
    # Raises `Raft::Error` if the frame is malformed or its payload is larger
    # than *max_size*, and `IO::EOFError` if *io* ends within the frame.
    def self.decode(io : IO, max_size : Int = MAX_FRAME_SIZE) : Message
      tag_byte = io.read_byte
      raise Raft::Error.new("Unexpected EOF reading type tag") unless tag_byte
      type = Type.from_value?(tag_byte) || raise Raft::Error.new("Unknown message type #{tag_byte}")
      size = io.read_bytes(UInt32, FORMAT)
      raise Raft::Error.new("#{type} message of #{size} bytes is too large") if size > max_size
      decode_frame(type, read_payload(io, size.to_i))
    end

    private def self.decode_frame(type : Type, payload : Bytes) : Message
      io = IO::Memory.new(payload)
      message = decode_payload(type, io)
      raise Raft::Error.new("Trailing data in #{type} message") unless io.pos == payload.size
      message
    rescue ex : IO::EOFError | IndexError | OverflowError | ArgumentError
      raise Raft::Error.new("Malformed #{type} message", cause: ex)
    end

    private def self.read_payload(io : IO, size : Int32) : Bytes
      if io.is_a?(IO::Memory)
        # Zero-copy: slice directly instead of allocating
        raise IO::EOFError.new if size > io.size - io.pos
        payload = io.to_slice[io.pos, size]
        io.pos += size
      else
        payload = Bytes.new(size)
        io.read_fully(payload)
      end
      payload
    end

    # --- Encode helpers ---

    private def self.encode_vote_fields(io : IO, msg) : Nil
      io.write_bytes(msg.term, FORMAT)
      write_string(io, msg.candidate_id)
      io.write_bytes(msg.last_log_index, FORMAT)
      io.write_bytes(msg.last_log_term, FORMAT)
    end

    private def self.encode_vote_response_fields(io : IO, msg) : Nil
      io.write_bytes(msg.term, FORMAT)
      write_bool(io, msg.vote_granted?)
    end

    private def self.encode_payload(msg : RequestVote, io : IO) : Nil
      encode_vote_fields(io, msg)
    end

    private def self.encode_payload(msg : RequestVoteResponse, io : IO) : Nil
      encode_vote_response_fields(io, msg)
    end

    private def self.encode_payload(msg : AppendEntries, io : IO) : Nil
      io.write_bytes(msg.term, FORMAT)
      write_string(io, msg.leader_id)
      io.write_bytes(msg.prev_log_index, FORMAT)
      io.write_bytes(msg.prev_log_term, FORMAT)
      write_entries(io, msg.entries)
      io.write_bytes(msg.leader_commit, FORMAT)
    end

    private def self.encode_payload(msg : AppendEntriesResponse, io : IO) : Nil
      io.write_bytes(msg.term, FORMAT)
      write_bool(io, msg.success?)
      io.write_bytes(msg.match_index, FORMAT)
    end

    private def self.encode_payload(msg : InstallSnapshot, io : IO) : Nil
      io.write_bytes(msg.term, FORMAT)
      write_string(io, msg.leader_id)
      io.write_bytes(msg.last_included_index, FORMAT)
      io.write_bytes(msg.last_included_term, FORMAT)
      io.write_bytes(msg.offset, FORMAT)
      write_bytes_field(io, msg.data)
      write_bool(io, msg.done?)
    end

    private def self.encode_payload(msg : InstallSnapshotResponse, io : IO) : Nil
      io.write_bytes(msg.term, FORMAT)
      io.write_bytes(msg.last_included_index, FORMAT)
    end

    private def self.encode_payload(msg : PreVote, io : IO) : Nil
      encode_vote_fields(io, msg)
    end

    private def self.encode_payload(msg : PreVoteResponse, io : IO) : Nil
      encode_vote_response_fields(io, msg)
    end

    private def self.encode_payload(msg : Handshake, io : IO) : Nil
      io.write(msg.hmac)
      io.write(msg.nonce)
      write_string(io, msg.node_id)
    end

    private def self.encode_payload(msg : Ping, io : IO) : Nil
      io.write_bytes(msg.sequence, FORMAT)
    end

    private def self.encode_payload(msg : Pong, io : IO) : Nil
      io.write_bytes(msg.sequence, FORMAT)
    end

    private def self.encode_payload(msg : ConfigUpdate, io : IO) : Nil
      io.write_bytes(msg.heartbeat_interval, FORMAT)
      io.write_bytes(msg.election_timeout_min, FORMAT)
      io.write_bytes(msg.election_timeout_max, FORMAT)
    end

    private def self.encode_payload(msg : Request, io : IO) : Nil
      io.write_bytes(msg.id, FORMAT)
      write_bytes_field(io, msg.data)
    end

    private def self.encode_payload(msg : Response, io : IO) : Nil
      io.write_bytes(msg.id, FORMAT)
      io.write_byte(msg.status.value)
      write_bytes_field(io, msg.data)
    end

    private def self.encode_payload(msg : ErrorMessage, io : IO) : Nil
      write_string(io, msg.message)
    end

    # --- Decode ---

    private def self.decode_payload(type : Type, io : IO::Memory) : Message
      case type
      in .request_vote?
        RequestVote.new(
          term: io.read_bytes(UInt64, FORMAT),
          candidate_id: read_string(io),
          last_log_index: io.read_bytes(UInt64, FORMAT),
          last_log_term: io.read_bytes(UInt64, FORMAT),
        )
      in .request_vote_response?
        RequestVoteResponse.new(
          term: io.read_bytes(UInt64, FORMAT),
          vote_granted: read_bool(io),
        )
      in .append_entries?
        AppendEntries.new(
          term: io.read_bytes(UInt64, FORMAT),
          leader_id: read_string(io),
          prev_log_index: io.read_bytes(UInt64, FORMAT),
          prev_log_term: io.read_bytes(UInt64, FORMAT),
          entries: read_entries(io),
          leader_commit: io.read_bytes(UInt64, FORMAT),
        )
      in .append_entries_response?
        AppendEntriesResponse.new(
          term: io.read_bytes(UInt64, FORMAT),
          success: read_bool(io),
          match_index: io.read_bytes(UInt64, FORMAT),
        )
      in .install_snapshot?
        InstallSnapshot.new(
          term: io.read_bytes(UInt64, FORMAT),
          leader_id: read_string(io),
          last_included_index: io.read_bytes(UInt64, FORMAT),
          last_included_term: io.read_bytes(UInt64, FORMAT),
          offset: io.read_bytes(UInt64, FORMAT),
          data: read_bytes_field(io),
          done: read_bool(io),
        )
      in .install_snapshot_response?
        InstallSnapshotResponse.new(
          term: io.read_bytes(UInt64, FORMAT),
          last_included_index: io.read_bytes(UInt64, FORMAT),
        )
      in .pre_vote?
        PreVote.new(
          term: io.read_bytes(UInt64, FORMAT),
          candidate_id: read_string(io),
          last_log_index: io.read_bytes(UInt64, FORMAT),
          last_log_term: io.read_bytes(UInt64, FORMAT),
        )
      in .pre_vote_response?
        PreVoteResponse.new(
          term: io.read_bytes(UInt64, FORMAT),
          vote_granted: read_bool(io),
        )
      in .handshake?
        Handshake.new(hmac: read_slice(io, 32), nonce: read_slice(io, 32), node_id: read_string(io))
      in .ping?
        Ping.new(sequence: io.read_bytes(UInt64, FORMAT))
      in .pong?
        Pong.new(sequence: io.read_bytes(UInt64, FORMAT))
      in .config_update?
        ConfigUpdate.new(
          heartbeat_interval: io.read_bytes(Int32, FORMAT),
          election_timeout_min: io.read_bytes(Int32, FORMAT),
          election_timeout_max: io.read_bytes(Int32, FORMAT),
        )
      in .request?
        Request.new(id: io.read_bytes(UInt64, FORMAT), data: read_bytes_field(io))
      in .response?
        Response.new(
          id: io.read_bytes(UInt64, FORMAT),
          status: Response::Status.from_value(io.read_bytes(UInt8, FORMAT)),
          data: read_bytes_field(io),
        )
      in .error?
        ErrorMessage.new(message: read_string(io))
      end
    end

    # --- Encode primitives ---

    private def self.write_string(io : IO, str : String) : Nil
      io.write_bytes(str.bytesize.to_u16, FORMAT)
      io.write(str.to_slice)
    end

    private def self.write_bool(io : IO, value : Bool) : Nil
      io.write_byte(value ? 1_u8 : 0_u8)
    end

    private def self.write_bytes_field(io : IO, data : Bytes) : Nil
      io.write_bytes(data.size.to_u32, FORMAT)
      io.write(data)
    end

    private def self.write_entries(io : IO, entries : Array(Log::Entry)) : Nil
      io.write_bytes(entries.size.to_u32, FORMAT)
      entries.each do |entry|
        io.write_bytes(entry.index, FORMAT)
        io.write_bytes(entry.term, FORMAT)
        io.write_byte(entry.entry_type.value)
        write_bytes_field(io, entry.data)
      end
    end

    # --- Decode primitives ---

    private def self.read_bool(io : IO) : Bool
      byte = io.read_byte
      raise Raft::Error.new("Unexpected EOF reading bool") unless byte
      byte != 0_u8
    end

    private def self.read_string(io : IO) : String
      len = io.read_bytes(UInt16, FORMAT).to_i
      return "" if len == 0
      String.new(len) do |buf|
        io.read_fully(Slice.new(buf, len))
        {len, len}
      end
    end

    # Data fields are slices of the frame, which avoids an allocation per entry.
    private def self.read_slice(io : IO::Memory, size : Int32) : Bytes
      slice = io.to_slice[io.pos, size]
      io.pos += size
      slice
    end

    private def self.read_bytes_field(io : IO::Memory) : Bytes
      read_slice(io, io.read_bytes(UInt32, FORMAT).to_i)
    end

    private def self.read_entries(io : IO::Memory) : Array(Log::Entry)
      count = io.read_bytes(UInt32, FORMAT)
      if count.to_u64 * ENTRY_HEADER_SIZE > io.size - io.pos
        raise Raft::Error.new("Message is too short for #{count} entries")
      end
      Array(Log::Entry).new(count.to_i) do
        header = read_slice(io, ENTRY_HEADER_SIZE)
        type = Log::EntryType.from_value?(header[16]) || raise Raft::Error.new("Unknown entry type #{header[16]}")
        Log::Entry.new(
          index: FORMAT.decode(UInt64, header[0, 8]),
          term: FORMAT.decode(UInt64, header[8, 8]),
          entry_type: type,
          data: read_slice(io, FORMAT.decode(UInt32, header[17, 4]).to_i),
        )
      end
    end
  end
end

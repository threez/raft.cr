require "openssl/hmac"

# Mutual HMAC-SHA256 cookie authentication for TCP connections.
#
# Uses standard TLV framing (type `0x00` for handshake, `0xFF` for error).
#
# Protocol flow:
# 1. Initiator sends its ID and a random nonce
# 2. Responder sends its ID, a random nonce and its proof
# 3. Initiator verifies it and sends its own proof
# 4. Responder verifies that
#
# A proof is an HMAC over the role of the sender, both nonces and both IDs. Each
# side contributes a fresh nonce, so recorded frames are useless in another
# connection, and the role prevents sending a proof back to its creator.
#
# The handshake protects neither the confidentiality nor the integrity of the
# messages that follow. Use a trusted network or a tunnel.
module Raft::Transport::Handshake
  # Size of the random nonce in bytes.
  NONCE_SIZE = 32
  # Size of the HMAC-SHA256 digest in bytes.
  HMAC_SIZE = 32
  # Largest frame accepted from a peer that is not authenticated yet.
  MAX_FRAME_SIZE = 1024

  private INITIATOR = 1_u8
  private RESPONDER = 2_u8
  private NO_PROOF  = Bytes.new(HMAC_SIZE)
  private NO_NONCE  = Bytes.new(NONCE_SIZE)

  # Performs the initiator side of the handshake and returns the ID of the
  # responder.
  #
  # Raises `Error::AuthenticationFailed` if the responder's proof is invalid
  # or if the responder sends an error frame.
  def self.initiate(io : IO, cookie : String, node_id : String = "") : String
    nonce = Random::Secure.random_bytes(NONCE_SIZE)
    write(io, RPC::Handshake.new(hmac: NO_PROOF, nonce: nonce, node_id: node_id))

    answer = read(io)
    nonces = {nonce, answer.nonce}
    ids = {node_id, answer.node_id}
    verify!(io, answer.hmac, proof(cookie, RESPONDER, nonces, ids))

    hmac = proof(cookie, INITIATOR, nonces, ids)
    write(io, RPC::Handshake.new(hmac: hmac, nonce: NO_NONCE, node_id: node_id))
    answer.node_id
  end

  # Performs the responder side of the handshake and returns the ID of the
  # initiator.
  #
  # Raises `Error::AuthenticationFailed` if the initiator's proof is invalid
  # or if the initiator sends an error frame.
  def self.respond(io : IO, cookie : String, node_id : String = "") : String
    hello = read(io)
    nonce = Random::Secure.random_bytes(NONCE_SIZE)
    nonces = {hello.nonce, nonce}
    ids = {hello.node_id, node_id}
    hmac = proof(cookie, RESPONDER, nonces, ids)
    write(io, RPC::Handshake.new(hmac: hmac, nonce: nonce, node_id: node_id))

    verify!(io, read(io).hmac, proof(cookie, INITIATOR, nonces, ids))
    hello.node_id
  end

  # *nonces* and *ids* are those of the initiator, then those of the responder.
  private def self.proof(cookie : String, role : UInt8, nonces : {Bytes, Bytes}, ids : {String, String}) : Bytes
    data = IO::Memory.new
    data.write_byte(role)
    nonces.each { |nonce| data.write(nonce) }
    ids.each do |id|
      data.write_bytes(id.bytesize.to_u32, IO::ByteFormat::BigEndian)
      data.write(id.to_slice)
    end
    OpenSSL::HMAC.digest(:sha256, cookie, data.to_slice)
  end

  private def self.verify!(io : IO, actual : Bytes, expected : Bytes) : Nil
    return if constant_time_eq?(actual, expected)
    write(io, RPC::ErrorMessage.new("authentication failed"))
    raise Raft::Error::AuthenticationFailed.new
  end

  # Encodes first and writes then, so that a slow peer does not hold the lock of
  # the shared encode buffer.
  private def self.write(io : IO, message : RPC::Message) : Nil
    io.write(RPC::Codec.encode(message))
    io.flush
  end

  private def self.read(io : IO) : RPC::Handshake
    case msg = RPC::Codec.decode(io, max_size: MAX_FRAME_SIZE)
    when RPC::Handshake
      msg
    when RPC::ErrorMessage
      raise Raft::Error::AuthenticationFailed.new(msg.message)
    else
      raise Raft::Error::AuthenticationFailed.new("unexpected message during handshake")
    end
  end

  # :nodoc:
  protected def self.constant_time_eq?(a : Bytes, b : Bytes) : Bool
    return false if a.size != b.size
    result = 0_u8
    a.size.times { |idx| result |= a[idx] ^ b[idx] }
    result == 0
  end
end

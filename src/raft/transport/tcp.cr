require "socket"

# TCP transport with TLV framing and HMAC-SHA256 authentication.
#
# For each peer, one fiber owns the outbound connection. It connects when there
# is something to send, and retries with exponential backoff (100ms initial,
# doubling up to 10s). `#send` only queues the message, so an unreachable peer
# does not hold up the node.
#
# Connections are authenticated via `Transport::Handshake`, which also tells
# both sides the node ID of the other. Peers may thus share an address, or
# connect from a different one than they listen on.
class Raft::Transport::TCP < Raft::Transport
  # :nodoc:
  LOGGER = ::Log.for("raft.transport")
  # :nodoc:
  SEND_BUFFER_SIZE = 256
  # :nodoc:
  CONNECT_TIMEOUT = 5.seconds
  # :nodoc:
  WRITE_TIMEOUT = 10.seconds
  # :nodoc:
  MIN_BACKOFF = 100.milliseconds
  # :nodoc:
  MAX_BACKOFF = 10.seconds

  # The outbound side of a peer. Everything but the queue belongs to its fiber.
  private class Peer
    getter id : String
    getter queue = Channel(Bytes).new(SEND_BUFFER_SIZE)
    property socket : TCPSocket?
    @backoff : Time::Span = MIN_BACKOFF
    @retry_at : Time::Instant?

    def initialize(@id : String)
    end

    def backing_off? : Bool
      (retry_at = @retry_at) ? Time.instant < retry_at : false
    end

    def connect_failed : Nil
      @retry_at = Time.instant + @backoff
      @backoff = {@backoff * 2, MAX_BACKOFF}.min
    end

    # Also called when the peer connects to us, as it must be up again.
    def reset_backoff : Nil
      @retry_at = nil
      @backoff = MIN_BACKOFF
    end

    def disconnect : Nil
      socket = @socket
      @socket = nil
      socket.close if socket
    rescue IO::Error
    end
  end

  # Creates a new TCP transport.
  #
  # - *bind_address* — local address to listen on (e.g. `"0.0.0.0"`)
  # - *port* — local port to listen on; pass `0` for OS-assigned (see `#actual_port`)
  # - *peer_addresses* — map of peer ID → `{host, port}` for outbound connections
  # - *cookie* — pre-shared key for HMAC-SHA256 mutual authentication; must match all peers
  def initialize(@bind_address : String, @port : Int32,
                 peer_addresses : Hash(String, {String, Int32}),
                 @cookie : String)
    @peer_addresses = peer_addresses.dup.as(Hash(String, {String, Int32}))
    @peers = Hash(String, Peer).new
    @inbound = Set(TCPSocket).new
    @mutex = Mutex.new
    @server = nil.as(TCPServer?)
    @running = false
  end

  # Sets the address of a peer, which may be new or have moved. Call this on all
  # nodes before adding the peer with `Node#add_peer` or `Node#add_learner`.
  def set_peer_address(peer_id : String, host : String, port : Int32) : Nil
    @mutex.synchronize do
      return if @peer_addresses[peer_id]? == {host, port}
      @peer_addresses[peer_id] = {host, port}
      if peer = @peers[peer_id]?
        peer.disconnect
        peer.reset_backoff
      end
    end
  end

  # Returns the actual port the server is listening on.
  #
  # Useful when binding to port 0 (OS-assigned) in tests.
  def actual_port : Int32
    @server.try(&.local_address.port) || @port
  end

  def start(inbox : Channel(RPC::Envelope)) : Nil
    server = TCPServer.new(@bind_address, @port)
    @server = server
    @running = true
    spawn(name: "tcp-accept-#{node_id}") { accept_loop(server, inbox) }
  end

  def send(peer_id : String, message : RPC::Message) : Nil
    return unless peer = peer_for(peer_id)
    frame = RPC::Codec.encode(message)
    select
    when peer.queue.send(frame)
    else # the peer is too slow or unreachable
    end
  rescue Channel::ClosedError
  end

  def deliver(peer_id : String, message : RPC::Message) : Nil
    return unless peer = peer_for(peer_id)
    peer.queue.send(RPC::Codec.encode(message))
  rescue Channel::ClosedError
  end

  def stop : Nil
    @running = false
    @server.try(&.close)
    @mutex.synchronize do
      @peers.each_value do |peer|
        peer.queue.close
        peer.disconnect
      end
      @peers.clear
      @inbound.each { |socket| socket.close rescue nil }
      @inbound.clear
    end
  end

  private def accept_loop(server : TCPServer, inbox : Channel(RPC::Envelope)) : Nil
    while @running
      begin
        socket = server.accept
        spawn handle_inbound(socket, inbox)
      rescue ex : IO::Error
        break unless @running
        LOGGER.warn(exception: ex) { "Node #{node_id} cannot accept a connection" }
        sleep 100.milliseconds # e.g. out of file descriptors
      end
    end
  end

  private def handle_inbound(socket : TCPSocket, inbox : Channel(RPC::Envelope)) : Nil
    @mutex.synchronize { @inbound << socket }
    return unless @running

    socket.tcp_nodelay = true
    socket.keepalive = true
    socket.read_timeout = CONNECT_TIMEOUT
    socket.write_timeout = CONNECT_TIMEOUT
    peer_id = Handshake.respond(socket, @cookie, node_id)
    socket.read_timeout = nil
    @mutex.synchronize { @peers[peer_id]?.try(&.reset_backoff) }

    loop do
      inbox.send(RPC::Envelope.new(from: peer_id, message: RPC::Codec.decode(socket)))
    end
  rescue Channel::ClosedError
  rescue ex : IO::Error | Raft::Error
    LOGGER.debug { "Node #{node_id} closes connection from #{peer_id || "unauthenticated peer"}: #{ex.message}" }
  ensure
    @mutex.synchronize { @inbound.delete(socket) }
    socket.close rescue nil
  end

  private def peer_for(peer_id : String) : Peer?
    @mutex.synchronize do
      return unless @running
      if peer = @peers[peer_id]?
        return peer
      end
      return unless @peer_addresses.has_key?(peer_id)
      peer = Peer.new(peer_id)
      @peers[peer_id] = peer
      spawn(name: "tcp-sender-#{peer_id}") { sender_loop(peer) }
      peer
    end
  end

  private def sender_loop(peer : Peer) : Nil
    while frame = peer.queue.receive?
      socket = peer.socket || connect(peer)
      next unless socket # drop it, so that the queue does not fill up
      begin
        socket.write(frame)
        socket.flush
      rescue ex : IO::Error
        LOGGER.debug { "Node #{node_id} lost connection to #{peer.id}: #{ex.message}" }
        peer.disconnect
      end
    end
  ensure
    peer.disconnect
  end

  private def connect(peer : Peer) : TCPSocket?
    return if peer.backing_off?
    host, port = @mutex.synchronize { @peer_addresses[peer.id] }
    socket = TCPSocket.new(host, port, connect_timeout: CONNECT_TIMEOUT)
    socket.tcp_nodelay = true
    socket.keepalive = true
    socket.read_timeout = CONNECT_TIMEOUT
    socket.write_timeout = WRITE_TIMEOUT
    actual_id = Handshake.initiate(socket, @cookie, node_id)
    unless actual_id == peer.id
      raise Error::ConnectionFailed.new("#{host}:#{port} is node #{actual_id.inspect}")
    end
    peer.reset_backoff
    peer.socket = socket
  rescue ex : IO::Error | Raft::Error
    LOGGER.warn { "Node #{node_id} cannot connect to #{peer.id}: #{ex.message}" }
    socket.try(&.close) rescue nil
    peer.connect_failed
    nil
  end
end

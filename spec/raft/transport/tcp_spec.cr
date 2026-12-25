require "../../spec_helper"

private def tcp(id, peers = {} of String => {String, Int32}, cookie = "test-cookie", port = 0) : Raft::Transport::TCP
  Raft::Transport::TCP.new("127.0.0.1", port, peers, cookie).tap(&.node_id=(id))
end

private def receive(inbox, time = 2.seconds) : Raft::RPC::Envelope?
  select
  when envelope = inbox.receive
    envelope
  when timeout(time)
  end
end

private def inbox : Channel(Raft::RPC::Envelope)
  Channel(Raft::RPC::Envelope).new(1000)
end

describe Raft::Transport::TCP do
  it "delivers messages over TCP" do
    inbox_a = Channel(Raft::RPC::Envelope).new(capacity: 64)
    inbox_b = Channel(Raft::RPC::Envelope).new(capacity: 64)
    cookie = "test-cookie"

    server_b = Raft::Transport::TCP.new("127.0.0.1", 0, Hash(String, {String, Int32}).new, cookie)
    server_b.node_id = "b"
    server_b.start(inbox_b)
    port_b = server_b.actual_port

    client_a = Raft::Transport::TCP.new("127.0.0.1", 0, {"b" => {"127.0.0.1", port_b}}, cookie)
    client_a.start(inbox_a)

    msg = Raft::RPC::RequestVoteResponse.new(term: 42_u64, vote_granted: true)
    client_a.send("b", msg)

    # Wait for message
    envelope = select
    when env = inbox_b.receive
      env
    when timeout(2.seconds)
      nil
    end

    envelope.should_not be_nil
    envelope.not_nil!.message.as(Raft::RPC::RequestVoteResponse).term.should eq(42_u64)

    client_a.stop
    server_b.stop
  end

  it "handles multiple message types" do
    inbox = Channel(Raft::RPC::Envelope).new(capacity: 64)
    cookie = "test"

    server = Raft::Transport::TCP.new("127.0.0.1", 0, Hash(String, {String, Int32}).new, cookie)
    server.node_id = "srv"
    server.start(inbox)
    port = server.actual_port

    client = Raft::Transport::TCP.new("127.0.0.1", 0, {"srv" => {"127.0.0.1", port}}, cookie)
    client.start(Channel(Raft::RPC::Envelope).new(capacity: 1))

    entry = Raft::Log::Entry.new(index: 1_u64, term: 1_u64, entry_type: Raft::Log::EntryType::Op, data: "hello".to_slice)
    msg = Raft::RPC::AppendEntries.new(
      term: 3_u64, leader_id: "leader", prev_log_index: 0_u64,
      prev_log_term: 0_u64, entries: [entry], leader_commit: 1_u64,
    )
    client.send("srv", msg)

    envelope = select
    when env = inbox.receive
      env
    when timeout(2.seconds)
      nil
    end

    envelope.should_not be_nil
    decoded = envelope.not_nil!.message.as(Raft::RPC::AppendEntries)
    decoded.term.should eq(3_u64)
    decoded.entries.size.should eq(1)
    decoded.entries[0].data.should eq("hello".to_slice)

    client.stop
    server.stop
  end

  it "stop closes server and connections" do
    inbox = Channel(Raft::RPC::Envelope).new(capacity: 64)
    transport = Raft::Transport::TCP.new("127.0.0.1", 0, Hash(String, {String, Int32}).new, "cookie")
    transport.start(inbox)
    transport.stop
    # Should not raise
  end

  it "drops messages to unreachable peers" do
    inbox = Channel(Raft::RPC::Envelope).new(capacity: 64)
    transport = Raft::Transport::TCP.new("127.0.0.1", 0, {"bad" => {"127.0.0.1", 1}}, "cookie")
    transport.start(inbox)

    msg = Raft::RPC::RequestVoteResponse.new(term: 1_u64, vote_granted: true)
    transport.send("bad", msg) # should not raise, just drop

    transport.stop
  end

  it "identifies peers by the node ID, not by the address" do
    server = tcp("srv", {"x" => {"127.0.0.1", 1}, "y" => {"127.0.0.1", 1}})
    received = inbox
    server.start(received)
    clients = %w[x y z].map do |id|
      tcp(id, {"srv" => {"localhost", server.actual_port}}).tap(&.start(inbox))
    end
    clients.each do |client|
      client.send("srv", Raft::RPC::Ping.new(1_u64))
      receive(received).not_nil!.from.should eq(client.node_id)
    end
    clients.each(&.stop)
    server.stop
  end

  it "accepts new peer addresses at runtime" do
    server = tcp("srv")
    received = inbox
    server.start(received)
    client = tcp("x", {"srv" => {"127.0.0.1", 1}})
    client.start(inbox)
    client.send("srv", Raft::RPC::Ping.new(1_u64)) # fails and backs off
    sleep 20.milliseconds
    client.set_peer_address("srv", "127.0.0.1", server.actual_port)
    client.send("srv", Raft::RPC::Ping.new(2_u64))
    receive(received).should_not be_nil
    client.stop
    server.stop
  end

  it "does not talk to a node with another ID" do
    server = tcp("srv")
    received = inbox
    server.start(received)
    client = tcp("x", {"other" => {"127.0.0.1", server.actual_port}})
    client.start(inbox)
    client.send("other", Raft::RPC::Ping.new(1_u64))
    receive(received, 200.milliseconds).should be_nil
    client.stop
    server.stop
  end

  it "reconnects after the peer restarted" do
    server = tcp("srv")
    first = inbox
    server.start(first)
    port = server.actual_port
    client = tcp("x", {"srv" => {"127.0.0.1", port}})
    client.start(inbox)
    client.send("srv", Raft::RPC::Ping.new(1_u64))
    receive(first).should_not be_nil
    server.stop

    server = tcp("srv", port: port)
    second = inbox
    server.start(second)
    wait_until do
      client.send("srv", Raft::RPC::Ping.new(2_u64))
      !receive(second, 20.milliseconds).nil?
    end.should be_true
    client.stop
    server.stop
  end

  it "never blocks on a peer that does not answer" do
    silent = TCPServer.new("127.0.0.1", 0) # accepts, but says nothing
    client = tcp("x", {"silent" => {"127.0.0.1", silent.local_address.port}})
    client.start(inbox)
    elapsed = Time.measure do
      1000.times do |i|
        client.send("silent", Raft::RPC::Ping.new(i.to_u64))
        Fiber.yield if i % 100 == 0
      end
    end
    elapsed.should be < 1.second
    client.stop
    silent.close
  end

  it "rejects recorded handshakes and unauthenticated or oversized messages" do
    server = tcp("srv")
    received = inbox
    server.start(received)
    hello = Raft::RPC::Handshake.new(hmac: Bytes.new(32), nonce: Random::Secure.random_bytes(32), node_id: "x")
    ping = Raft::RPC::Codec.encode(Raft::RPC::Ping.new(1_u64))
    huge = Bytes[5, 0x7f, 0xff, 0xff, 0xff] # InstallSnapshot of 2 GB
    [
      Raft::RPC::Codec.encode(hello) + ping,
      Raft::RPC::Codec.encode(hello) + Raft::RPC::Codec.encode(hello) + ping,
      ping,
      huge,
    ].each do |data|
      socket = TCPSocket.new("127.0.0.1", server.actual_port)
      socket.read_timeout = 2.seconds
      socket.write(data)
      socket.flush
      begin
        socket.gets_to_end # the server hangs up
      rescue IO::TimeoutError
        fail "server keeps the connection open"
      rescue IO::Error
      end
      socket.close
    end
    receive(received, 50.milliseconds).should be_nil
    server.stop
  end

  {3, 5}.each do |size|
    it "runs a cluster of #{size} nodes on one host" do
      ids = (1..size).map { |i| "n#{i}" }
      ports = ids.map do
        server = TCPServer.new("127.0.0.1", 0)
        server.local_address.port.tap { server.close }
      end
      nodes = ids.map_with_index do |id, i|
        # Host names must work as well as addresses
        addresses = ids.zip(ports).reject { |(peer, _)| peer == id }.to_h { |(peer, port)| {peer, {"localhost", port}} }
        Raft::Node.new(id: id, peers: ids - [id], state_machine: TestStateMachine.new,
          transport: tcp("", addresses, port: ports[i]), log: Raft::Log::InMemory.new)
      end
      nodes.each(&.start)
      wait_until(5000) { nodes.any?(&.role.leader?) }.should be_true
      nodes.find!(&.role.leader?).propose("x".to_slice, 2.seconds).should eq("x".to_slice)
      wait_until { nodes.all?(&.metrics.entries_applied.>=(2)) }.should be_true
      nodes.each(&.stop)
    end
  end
end

require "../spec_helper"

private def follower_of(cluster : TestCluster) : Raft::Node
  leader = cluster.wait_for_leader
  follower = cluster.nodes.find! { |node| node != leader }
  wait_until { follower.leader_id == leader.id }.should be_true
  follower
end

private def with_cluster(size = 3, &)
  cluster = TestCluster.new(size)
  begin
    yield cluster
  ensure
    Raft::Transport::InMemory.heal_all
    cluster.stop
  end
end

describe "Raft::Node#request" do
  it "is answered by the leader, wherever it comes from" do
    with_cluster do |cluster|
      cluster.nodes.each do |node|
        node.on_request { |from, data| "#{node.id} to #{from}: #{String.new(data)}".to_slice }
      end
      cluster.start
      follower = follower_of(cluster)
      leader = cluster.wait_for_leader

      String.new(follower.request("hi".to_slice)).should eq("#{leader.id} to #{follower.id}: hi")
      String.new(leader.request("hi".to_slice)).should eq("#{leader.id} to #{leader.id}: hi")
      follower.request(Bytes.empty).should_not be_empty
    end
  end

  it "lets every node propose, also at the same time" do
    with_cluster do |cluster|
      cluster.nodes.each { |node| node.on_request { |_, data| node.propose(data, timeout: 2.seconds) } }
      cluster.start
      follower_of(cluster)
      cluster.nodes.each { |node| wait_until { !node.leader_id.nil? }.should be_true }

      results = Channel(Bool).new
      cluster.nodes.each do |node|
        20.times do |i|
          command = "#{node.id} #{i}".to_slice
          spawn { results.send(node.request(command) == command) }
        end
      end
      60.times { results.receive.should be_true }
    end
  end

  it "keeps the event loop free while the block waits" do
    with_cluster do |cluster|
      cluster.nodes.each { |node| node.on_request { |_, data| sleep 400.milliseconds; data } }
      cluster.start
      follower = follower_of(cluster)
      term = follower.metrics.term

      follower.request("slow".to_slice).should eq("slow".to_slice)
      follower.metrics.term.should eq(term)
    end
  end

  it "raises the error of the block" do
    with_cluster do |cluster|
      cluster.nodes.each do |node|
        node.on_request do |_, data|
          raise Raft::Error::NotLeader.new("elsewhere") if data.empty?
          raise "broken"
        end
      end
      cluster.start
      follower = follower_of(cluster)

      [follower, cluster.wait_for_leader].each do |node|
        expect_raises(Raft::Error::RequestFailed, "broken") { node.request("x".to_slice) }
        error = expect_raises(Raft::Error::NotLeader) { node.request(Bytes.empty) }
        error.leader_hint.should eq("elsewhere")
      end
    end
  end

  it "fails without a block, a leader or a connection" do
    with_cluster do |cluster|
      expect_raises(Raft::Error::Shutdown) { cluster.nodes[0].request("x".to_slice) }
      cluster.start
      follower = follower_of(cluster)
      leader = cluster.wait_for_leader
      expect_raises(Raft::Error::RequestFailed, "has no request handler") { follower.request("x".to_slice) }
      expect_raises(Raft::Error::CommandTooLarge) { follower.request(Bytes.new(Raft::Node::MAX_COMMAND_SIZE + 1)) }

      Raft::Transport::InMemory.partition(follower.id, leader.id)
      expect_raises(Raft::Error::Timeout) { follower.request("x".to_slice, timeout: 20.milliseconds) }
    end
  end

  it "has no leader in a cluster without a majority" do
    with_cluster do |cluster|
      cluster.nodes[0].start
      expect_raises(Raft::Error::NotLeader) { cluster.nodes[0].request("x".to_slice) }
    end
  end

  it "ends when the node stops" do
    with_cluster do |cluster|
      cluster.nodes.each { |node| node.on_request { |_, data| sleep 300.milliseconds; data } }
      cluster.start
      follower = follower_of(cluster)
      leader = cluster.wait_for_leader
      [follower, leader].each do |node|
        spawn { sleep 50.milliseconds; node.stop }
        expect_raises(Raft::Error::Shutdown) { node.request("x".to_slice) }
      end
      sleep 350.milliseconds # the late answer must not harm
    end
  end

  it "works over TCP" do
    transports = %w[a b].map { |id| {id, Raft::Transport::TCP.new("127.0.0.1", 0, {} of String => {String, Int32}, "secret")} }.to_h
    nodes = transports.map do |id, transport|
      node = Raft::Node.new(id: id, peers: transports.keys - [id], state_machine: TestStateMachine.new,
        transport: transport, log: Raft::Log::InMemory.new)
      node.on_request { |from, data| "#{from}#{data.size}".to_slice }
      node
    end
    begin
      nodes.each(&.start)
      transports["a"].set_peer_address("b", "127.0.0.1", transports["b"].actual_port)
      transports["b"].set_peer_address("a", "127.0.0.1", transports["a"].actual_port)
      wait_until(5000) { nodes.all?(&.leader_id) }.should be_true
      nodes.each { |node| String.new(node.request(Bytes.new(300_000))).should eq("#{node.id}300000") }
    ensure
      nodes.each(&.stop)
    end
  end
end

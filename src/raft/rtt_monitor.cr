# Measures round-trip time to peers and auto-tunes heartbeat/election timeouts.
#
# Only the **leader** sends `Ping` probes and computes tuned values. After
# tuning, the leader distributes a `ConfigUpdate` RPC to all peers so the
# entire cluster uses consistent timeouts (per etcd best practices).
#
# Followers passively receive `ConfigUpdate` messages — they do not probe.
# All nodes respond to `Ping` with `Pong` regardless of role.
#
# Tuning formula (from etcd):
# - Heartbeat interval = ~1.5x median RTT (at most 5000ms)
# - Election timeout min = 10x median RTT
# - Election timeout max = 20x median RTT
#
# The configured timeouts are lower limits. A fast network does not make the
# disk or the scheduler any faster.
#
# Enable via `Config#rtt_tuning = true`.
class Raft::RTTMonitor
  # :nodoc:
  LOGGER = ::Log.for("raft.rtt")
  # :nodoc:
  WINDOW_SIZE = 10
  # :nodoc:
  MAX_HEARTBEAT = 5000
  # :nodoc:
  MAX_ELECTION_TIMEOUT = 50000

  # Per-peer RTT sample storage.
  record PeerRTT, samples : Array(Float64) = Array(Float64).new(WINDOW_SIZE)

  def initialize(@node_id : String, @transport : Transport, @config : Config,
                 @is_leader : -> Bool)
    # The event loop records the answers, maybe on another thread
    @lock = Mutex.new
    @sequence = 0_u64
    @pending = Hash(UInt64, {String, Time::Instant}).new
    @peer_rtts = Hash(String, PeerRTT).new
    @running = false
    @peers = [] of String
    @min_heartbeat = @config.heartbeat_interval.as(Int32)
    @min_election_min = @config.election_timeout_min.as(Int32)
    @min_election_max = @config.election_timeout_max.as(Int32)
  end

  # Changes the peers to measure. Forgets the samples of the others.
  def peers=(peers : Array(String)) : Nil
    @lock.synchronize do
      @peers = peers
      @peer_rtts.select!(peers)
      peers.each { |peer_id| @peer_rtts[peer_id] ||= PeerRTT.new }
    end
  end

  # Starts the background measurement fiber.
  def start(peers : Array(String)) : Nil
    @running = true
    self.peers = peers
    spawn(name: "rtt-monitor-#{@node_id}") { run }
  end

  # Stops the measurement fiber.
  def stop : Nil
    @running = false
  end

  # Called by the node when a Pong is received. Records the RTT sample.
  def record_pong(from : String, sequence : UInt64) : Nil
    @lock.synchronize do
      peer_id, sent_at = @pending.delete(sequence) || return
      return unless peer_id == from
      rtt_ms = (Time.instant - sent_at).total_milliseconds
      if peer = @peer_rtts[from]?
        peer.samples << rtt_ms
        peer.samples.shift if peer.samples.size > WINDOW_SIZE
      end
    end
  end

  # Returns current RTT statistics per peer.
  def rtt_stats : Hash(String, {min: Float64, avg: Float64, max: Float64})
    result = Hash(String, {min: Float64, avg: Float64, max: Float64}).new
    @lock.synchronize do
      @peer_rtts.each do |peer_id, peer|
        next if peer.samples.empty?
        result[peer_id] = {
          min: peer.samples.min,
          avg: peer.samples.sum / peer.samples.size,
          max: peer.samples.max,
        }
      end
    end
    result
  end

  private def run : Nil
    while @running
      sleep @config.rtt_probe_interval.seconds
      break unless @running

      # Only the leader probes and distributes config
      next unless @is_leader.call

      # Send ping to each peer. Lost pongs from the last round do not matter.
      @lock.synchronize { @pending.clear }
      @peers.each do |peer_id|
        @sequence += 1
        @lock.synchronize { @pending[@sequence] = {peer_id, Time.instant} }
        @transport.send(peer_id, RPC::Ping.new(sequence: @sequence))
      end

      # Wait for responses
      sleep 2.seconds
      break unless @running

      # Tune and distribute
      tune_and_distribute
    end
  rescue Channel::ClosedError
  end

  private def tune_and_distribute : Nil
    all_samples = Array(Float64).new
    @lock.synchronize do
      @peer_rtts.each_value { |peer| all_samples.concat(peer.samples) }
    end

    return if all_samples.empty?

    all_samples.sort!
    median_rtt = all_samples[all_samples.size // 2]

    heartbeat = tuned(median_rtt * 1.5, @min_heartbeat, MAX_HEARTBEAT)
    election_min = tuned(median_rtt * 10, @min_election_min, MAX_ELECTION_TIMEOUT)
    election_max = tuned(median_rtt * 20, @min_election_max, MAX_ELECTION_TIMEOUT)

    if heartbeat != @config.heartbeat_interval ||
       election_min != @config.election_timeout_min ||
       election_max != @config.election_timeout_max
      @config.heartbeat_interval = heartbeat
      @config.election_timeout_min = election_min
      @config.election_timeout_max = election_max
      LOGGER.info do
        "Tuned timeouts: median_rtt=#{median_rtt.round(1)}ms " \
        "heartbeat=#{heartbeat}ms election=#{election_min}-#{election_max}ms"
      end
    end

    # Distribute the values even if they are unchanged, as peers may have missed
    # them or joined since
    update = RPC::ConfigUpdate.new(
      heartbeat_interval: heartbeat,
      election_timeout_min: election_min,
      election_timeout_max: election_max,
    )
    @peers.each { |peer_id| @transport.send(peer_id, update) }
  end

  private def tuned(value : Float64, configured : Int32, limit : Int32) : Int32
    # A configured value above the limit wins
    Math.max(Math.min(value, limit.to_f).to_i, configured)
  end
end

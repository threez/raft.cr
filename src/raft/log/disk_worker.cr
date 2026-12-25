# Runs blocking disk operations on a thread of their own.
#
# Only the calling fiber waits. The others, such as those that send heartbeats
# and receive messages, carry on. An `fsync` can take hundreds of milliseconds,
# which would otherwise look like a dead node to the rest of the cluster.
#
# This needs execution contexts, which Crystal has by default since 1.22. Without
# them the operations block the whole thread.
#
# :nodoc:
class Raft::Log::DiskWorker
  private record Job, block : -> Nil, done : Channel(Exception?)

  @jobs : Channel(Job)?

  {% if ::Fiber.has_constant?("ExecutionContext") %}
    # Runs *block* and waits for it. Re-raises its exception.
    def run(&block : -> Nil) : Nil
      done = Channel(Exception?).new(1)
      jobs.send(Job.new(block, done))
      done.receive.try { |ex| raise ex }
    end
  {% else %}
    # Runs *block*.
    def run(&block : -> Nil) : Nil
      block.call
    end
  {% end %}

  # Ends the thread. It starts again if needed.
  def close : Nil
    @jobs.try(&.close)
    @jobs = nil
  end

  {% if ::Fiber.has_constant?("ExecutionContext") %}
    private def jobs : Channel(Job)
      @jobs ||= Channel(Job).new.tap do |jobs|
        ::Fiber::ExecutionContext::Isolated.new("raft-disk") do
          while job = jobs.receive?
            error = nil
            begin
              job.block.call
            rescue ex
              error = ex
            end
            job.done.send(error)
          end
        end
      end
    end
  {% end %}
end

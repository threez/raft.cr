# Requests to the leader, see `Node#request`.
# :nodoc:
module Raft::Node::Requests
  @request_handler : Proc(String, Bytes, Bytes)?
  @request_lock = Mutex.new
  @open_requests = Hash(UInt64, Channel(RPC::Response)).new
  # Starts at random, so that an answer to this node before a restart does not
  # match a request after it.
  @last_request_id : UInt64 = Random::Secure.rand(UInt64)

  private def send_request(data : Bytes, time : Time::Span) : Bytes
    raise Error::Shutdown.new("Node is shut down", cause: @error) unless @running
    leader = @leader_id || raise Error::NotLeader.new
    id, answer = open_request

    # Both can take longer than the timeout
    if leader == @id
      spawn do
        answer.send(answer_request(@id, id, data))
      rescue Channel::ClosedError
        # The node was stopped in the meantime
      end
    else
      spawn { @transport.deliver(leader, RPC::Request.new(id, data)) }
    end

    select
    when response = answer.receive?
      raise Error::Shutdown.new("Node is shut down", cause: @error) unless response
      result_of(response)
    when timeout(time)
      raise Error::Timeout.new("No answer from #{leader} after #{time}")
    end
  ensure
    @request_lock.synchronize { @open_requests.delete(id) } if id
  end

  private def open_request : {UInt64, Channel(RPC::Response)}
    answer = Channel(RPC::Response).new(1)
    @request_lock.synchronize do
      id = @last_request_id &+= 1
      @open_requests[id] = answer
      {id, answer}
    end
  end

  private def result_of(response : RPC::Response) : Bytes
    case response.status
    in .ok?
      response.data
    in .not_leader?
      raise Error::NotLeader.new(response.data.empty? ? nil : String.new(response.data))
    in .failed?
      raise Error::RequestFailed.new(String.new(response.data))
    end
  end

  # The handler may take long, so it must not run on the event loop.
  private def handle_request(from : String, msg : RPC::Request) : Nil
    spawn { @transport.deliver(from, answer_request(from, msg.id, msg.data)) }
  end

  private def answer_request(from : String, id : UInt64, data : Bytes) : RPC::Response
    return not_leader_response(id, @leader_id) unless @role.leader?
    handler = @request_handler
    return RPC::Response.new(id, :failed, "Node #{@id} has no request handler".to_slice) unless handler
    RPC::Response.new(id, :ok, handler.call(from, data))
  rescue ex : Error::NotLeader
    not_leader_response(id, ex.leader_hint)
  rescue ex
    RPC::Response.new(id, :failed, (ex.message || ex.class.name).to_slice)
  end

  private def not_leader_response(id : UInt64, leader : String?) : RPC::Response
    RPC::Response.new(id, :not_leader, (leader || "").to_slice)
  end

  # Responses to requests that have timed out are ignored.
  private def handle_response(msg : RPC::Response) : Nil
    answer = @request_lock.synchronize { @open_requests.delete(msg.id) }
    answer.try(&.send(msg))
  end

  private def reject_open_requests : Nil
    @request_lock.synchronize do
      @open_requests.each_value(&.close)
      @open_requests.clear
    end
  end
end

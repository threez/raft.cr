require "../../spec_helper"

# Records everything that is read.
private class TeeReader < IO
  def initialize(@source : IO, @copy : IO)
  end

  def read(slice : Bytes) : Int32
    count = @source.read(slice)
    @copy.write(slice[0, count])
    count
  end

  def write(slice : Bytes) : Nil
    raise "read only"
  end
end

describe Raft::Transport::Handshake do
  it "succeeds with matching cookies" do
    i_read, r_write = IO.pipe
    r_read, i_write = IO.pipe
    initiator_io = PipeIO.new(i_read, i_write)
    responder_io = PipeIO.new(r_read, r_write)

    cookie = "shared-secret"
    done = Channel(Nil).new

    spawn do
      Raft::Transport::Handshake.respond(responder_io, cookie)
      done.send(nil)
    end

    Raft::Transport::Handshake.initiate(initiator_io, cookie)
    done.receive
  end

  it "responder rejects mismatched cookie" do
    i_read, r_write = IO.pipe
    r_read, i_write = IO.pipe
    initiator_io = PipeIO.new(i_read, i_write)
    responder_io = PipeIO.new(r_read, r_write)

    # Responder has wrong cookie — its verify! should raise
    expect_raises(Raft::Error::AuthenticationFailed) do
      # Run initiator in background so responder can read its challenge
      spawn do
        Raft::Transport::Handshake.initiate(initiator_io, "good-cookie")
      rescue
        # initiator will fail when pipe closes — expected
      end

      Raft::Transport::Handshake.respond(responder_io, "wrong-cookie")
    end
  end

  it "tells both sides the ID of the other" do
    i_read, r_write = IO.pipe
    r_read, i_write = IO.pipe
    initiator = Channel(String).new(1)
    spawn { initiator.send(Raft::Transport::Handshake.respond(PipeIO.new(r_read, r_write), "c", "responder")) }
    Raft::Transport::Handshake.initiate(PipeIO.new(i_read, i_write), "c", "initiator").should eq("responder")
    initiator.receive.should eq("initiator")
  end

  it "rejects recorded frames of the responder" do
    i_read, r_write = IO.pipe
    r_read, i_write = IO.pipe
    recorded = IO::Memory.new
    spawn { Raft::Transport::Handshake.respond(PipeIO.new(r_read, r_write), "c") }
    Raft::Transport::Handshake.initiate(PipeIO.new(TeeReader.new(i_read, recorded), i_write), "c")

    expect_raises(Raft::Error::AuthenticationFailed) do
      Raft::Transport::Handshake.initiate(PipeIO.new(recorded.rewind, IO::Memory.new), "c")
    end
  end

  it "rejects recorded frames of the initiator" do
    i_read, r_write = IO.pipe
    r_read, i_write = IO.pipe
    recorded = IO::Memory.new
    done = Channel(Nil).new
    spawn do
      Raft::Transport::Handshake.respond(PipeIO.new(TeeReader.new(r_read, recorded), r_write), "c")
      done.send(nil)
    end
    Raft::Transport::Handshake.initiate(PipeIO.new(i_read, i_write), "c")
    done.receive

    expect_raises(Raft::Error::AuthenticationFailed) do
      Raft::Transport::Handshake.respond(PipeIO.new(recorded.rewind, IO::Memory.new), "c")
    end
  end

  it "multiple handshakes on separate pipes all succeed" do
    3.times do
      i_read, r_write = IO.pipe
      r_read, i_write = IO.pipe
      initiator_io = PipeIO.new(i_read, i_write)
      responder_io = PipeIO.new(r_read, r_write)

      done = Channel(Nil).new
      spawn do
        Raft::Transport::Handshake.respond(responder_io, "cookie")
        done.send(nil)
      end
      Raft::Transport::Handshake.initiate(initiator_io, "cookie")
      done.receive
    end
  end
end

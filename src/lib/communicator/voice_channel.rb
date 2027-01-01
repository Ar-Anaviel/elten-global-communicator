module Communicator
  # The bridge reads complete lines from one inherited pipe. Only call control
  # and PCM can bypass its command queue, on a ticket negotiated by dial/accept.
  # The second output pipe has one reader; delayed replies carry a sequence.
  module VoiceChannel
    # Up to 256 WhatsApp display names, including JSON escaping, plus PCM.
    VOICE_REPLY_LIMIT = 512 * 1024

    def open_voice_channel(ticket, token)
      token&.raise_if_cancelled!
      @voice_lock.synchronize do
        raise Failure.new(:offline) if @jobs.closed? || @stopping
        raise Failure.new(:busy) if @voice_ticket
        @voice_ticket = ticket
        @voice_active = false
      end
    end

    def close_voice_channel(ticket)
      @voice_lock.synchronize do
        return unless ticket == @voice_ticket
        @voice_ticket = nil
        @voice_active = false
        Secrets.erase(@voice_buffer)
      end
    end

    private

    def enable_voice_channel(payload, reply)
      @voice_lock.synchronize do
        return unless @voice_ticket && payload["ticket"] == @voice_ticket && reply["ticket"] == @voice_ticket
        @voice_active = reply["voice_lane"] == true
      end
    end

    def discard_errors
      return unless @voice_lock.try_lock
      begin
        return if @voice_active
        size = @process.avail_err
        Secrets.erase(@process.read_err([size, BridgePipe::CHUNK].min)) if size.positive?
      ensure
        @voice_lock.unlock
      end
    end

    def voice_exchange(payload, job)
      frame = nil
      @voice_lock.synchronize do
        raise Failure.new(:unavailable) unless @voice_ticket == payload["ticket"] && @voice_active
        raise Failure.new(:offline, ipc_issue: :process_exit) unless @process
        raise Failure.new(:offline) if @jobs.closed?
        job.token&.raise_if_cancelled!
        raise Failure.new(:format, ipc_issue: :request_limit) if job.line.bytesize > 4097
        @voice_sequence += 1
        job.line.prepend("~#{@voice_sequence}:")
        write_line(job)
        loop do
          check_connection(job)
          frame = read_voice_reply
          unless frame
            unless @process.running?
              raise Failure.new(:offline, ipc_issue: @voice_buffer.empty? ? :process_exit : :partial_reply)
            end
            sleep(0.002) unless @process.avail_err.positive?
            next
          end
          sequence = frame.delete("sequence")
          valid_sequence = sequence.is_a?(Integer) && sequence.between?(1, @voice_sequence)
          unless valid_sequence && frame.key?("ok")
            Secrets.erase_media(frame)
            raise Failure.new(:format, ipc_issue: valid_sequence ? :invalid_frame : :invalid_sequence)
          end
          if sequence != @voice_sequence
            Secrets.erase_media(frame)
            next
          end
          raise Failure.new(failure_reply(frame)) unless frame["ok"]
          job.token&.raise_if_cancelled!
          return frame
        end
      end
    rescue StandardError
      Secrets.erase_media(frame) if frame
      raise
    end

    def read_voice_reply
      unless @voice_buffer.include?("\n")
        size = @process.avail_err
        return if size.zero?
        chunk = @process.read_err([size, BridgePipe::CHUNK].min)
        raise Failure.new(:offline, ipc_issue: @voice_buffer.empty? ? :empty_read : :partial_reply) if chunk.empty?
        @voice_buffer << chunk.force_encoding(Encoding::BINARY)
      end
      finish = @voice_buffer.index("\n")
      if (finish || @voice_buffer.bytesize) >= VOICE_REPLY_LIMIT
        close
        raise Failure.new(:format, ipc_issue: :response_limit)
      end
      return unless finish
      line = @voice_buffer.slice!(0, finish + 1)
      decode(line)
    ensure
      Secrets.erase(chunk)
      Secrets.erase(line)
    end
  end
end

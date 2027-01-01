require "socket"

module Communicator
  class OAuthCallback
    attr_reader :redirect_uri

    def initialize(diagnostics)
      @diagnostics = diagnostics
      @server = TCPServer.new("127.0.0.1", 0)
      @authority = "127.0.0.1:#{@server.local_address.ip_port}"
      @redirect_uri = "http://#{@authority}/oauth/callback"
    rescue SystemCallError, IOError
      close
      raise Failure.new(:listener)
    end

    def close
      @server&.close unless @server&.closed?
    end

    def wait(state, token, timeout: 120)
      deadline = now + timeout
      loop do
        token.raise_if_cancelled!
        raise Failure.new(:timeout) if now >= deadline
        next unless IO.select([@server], nil, nil, 0.1)
        socket = @server.accept_nonblock(exception: false)
        next if socket == :wait_readable
        begin
          request = read_request(socket, token, [now + 1.5, deadline].min)
          result, code = decode(request, state)
          @diagnostics.record(:callback, result)
          respond(socket, result)
          return code if result == :ok
          raise Failure.new(:denied) if result == :denied
        rescue IOError, SystemCallError => e
          @diagnostics.detail(:auth_callback, :invalid_callback, network: :beeper, phase: :before,
            callback_issue: :read_failed, handled: true, error: e)
          @diagnostics.record(:callback, :invalid_callback)
        ensure
          Secrets.erase(request)
          socket.close unless socket.closed?
        end
      end
    ensure
      close
    end

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def read_request(socket, token, deadline)
      data = +"".b
      while data.bytesize < 16384 && now < deadline
        token.raise_if_cancelled!
        next unless IO.select([socket], nil, nil, 0.1)
        chunk = socket.read_nonblock(2048, exception: false)
        next if chunk == :wait_readable
        break if chunk.nil?
        data << chunk
        Secrets.erase(chunk)
        end_at = data.index("\r\n\r\n")
        return data.slice!(0, end_at) if end_at && data.bytesize <= 16384
      end
      ""
    ensure
      Secrets.erase(data)
    end

    def rejected_callback(issue, result = :invalid_callback, error: nil)
      @diagnostics.detail(:auth_callback, result, network: :beeper, phase: :check,
        callback_issue: issue, handled: true, error: error, location: caller_locations(1, 1).first)
      [result]
    end

    def decode(request, state)
      return rejected_callback(:incomplete) if request.empty?
      lines = request.split("\r\n")
      match = /\AGET \/oauth\/callback\?([!-~]+) HTTP\/1\.[01]\z/.match(lines.first.to_s)
      hosts = lines.grep(/\AHost:/i).map { |line| line.split(":", 2).last.strip }
      return rejected_callback(:malformed) unless match
      return rejected_callback(:wrong_host) unless hosts == [@authority]
      params = URI.decode_www_form(match[1])
      return rejected_callback(:duplicate) unless params.size == params.to_h.size
      values = params.to_h
      return rejected_callback(:state, :state) unless values["state"] == state
      return rejected_callback(:conflict) if values.key?("code") && values.key?("error")
      return [:denied] if values.key?("error")
      code = values["code"]
      return rejected_callback(:missing_code) unless code
      return rejected_callback(:invalid_code) unless code.match?(/\A[!-~]{1,4096}\z/)
      accepted = true
      [:ok, code]
    rescue ArgumentError => error
      rejected_callback(:invalid_encoding, error: error)
    ensure
      lines&.each { |line| Secrets.erase(line) }
      params&.each { |_, value| Secrets.erase(value) unless accepted && value.equal?(code) }
    end

    def respond(socket, result)
      valid = [:ok, :denied].include?(result)
      status = valid ? "200 OK" : "400 Bad Request"
      body = valid ? Language.text("Return to Elten to check whether you have signed in. You can close this tab.") :
        Language.text("Response rejected. Return to Elten.")
      headers = ["HTTP/1.1 #{status}", "Content-Type: text/plain; charset=utf-8",
        "Content-Length: #{body.bytesize}", "Connection: close", "Cache-Control: no-store",
        "Referrer-Policy: no-referrer", "Content-Security-Policy: default-src 'none'",
        "X-Content-Type-Options: nosniff"]
      response = headers.join("\r\n") + "\r\n\r\n" + body
      written = socket.write_nonblock(response, exception: false)
      if written != response.bytesize
        @diagnostics.detail(:auth_callback, :unconfirmed, network: :beeper, phase: :response,
          callback_issue: written == :wait_writable ? :write_blocked : :short_write, handled: true)
      end
      written
    rescue IOError, SystemCallError => error
      @diagnostics.detail(:auth_callback, :unconfirmed, network: :beeper, phase: :response,
        callback_issue: :write_failed, handled: true, error: error)
      nil
    end
  end
end

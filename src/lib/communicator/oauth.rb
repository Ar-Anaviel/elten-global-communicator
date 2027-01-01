require "securerandom"
require "digest/sha2"

module Communicator
  class OAuth < LocalTransport
    METADATA = "/.well-known/oauth-authorization-server"
    ENDPOINTS = { "authorization_endpoint" => "authorize", "registration_endpoint" => "register",
      "token_endpoint" => "token" }.freeze

    def check_pkce
      input = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
      expected = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
      raise Failure.new(:unsupported) unless challenge(input) == expected &&
        SecureRandom.urlsafe_base64(32, false).match?(/\A[A-Za-z0-9_-]{43}\z/)
      true
    end

    def discover(token)
      @diagnostics.track(:discovery) do |step|
        data = exchange(METADATA, token, step)
        raise Failure.new(:format) unless data.is_a?(Hash)
        if data.key?("issuer") && !data["issuer"].to_s.match?(%r{\Ahttp://(?:localhost|127\.0\.0\.1):23373/?\z})
          raise Failure.new(:unsafe)
        end
        { "code_challenge_methods_supported" => "S256", "response_types_supported" => "code",
          "grant_types_supported" => "authorization_code", "token_endpoint_auth_methods_supported" => "none" }.each do |key, value|
          raise Failure.new(:unsupported) if data.key?(key) && !Array(data[key]).include?(value)
        end
        ENDPOINTS.to_h do |name, action|
          url = data[name]
          raise Failure.new(:unsupported) unless url.is_a?(String)
          unless url.match?(%r{\Ahttp://(?:localhost|127\.0\.0\.1):23373/(?:oauth2?/)?#{action}/?\z})
            raise Failure.new(:unsafe)
          end
          [name, url]
        end
      end
    end

    def authorize(token, &open_browser)
      endpoints = discover(token)
      verifier = SecureRandom.urlsafe_base64(32, false)
      state = SecureRandom.urlsafe_base64(32, false)
      callback = @diagnostics.track(:listener) { OAuthCallback.new(@diagnostics) }
      redirect = callback.redirect_uri
      client_id = register(URI.parse(endpoints.fetch("registration_endpoint")).path, redirect, token)
      query = URI.encode_www_form("client_id" => client_id, "response_type" => "code", "redirect_uri" => redirect,
        "state" => state, "code_challenge" => challenge(verifier), "code_challenge_method" => "S256")
      @diagnostics.track(:browser) do
        token.raise_if_cancelled!
        raise Failure.new(:browser) unless open_browser.call(endpoints.fetch("authorization_endpoint") + "?" + query)
      end
      code = @diagnostics.track(:consent) { callback.wait(state, token) }
      @diagnostics.track(:exchange) do |step|
        data = exchange(URI.parse(endpoints.fetch("token_endpoint")).path, token, step,
          body: { "grant_type" => "authorization_code", "code" => code, "client_id" => client_id,
            "redirect_uri" => redirect, "code_verifier" => verifier }, form: true)
        unless data.is_a?(Hash) && data["token_type"].to_s.downcase == "bearer"
          raise Failure.new(:format)
        end
        token.raise_if_cancelled!
        LocalAPI.new(data["access_token"], @diagnostics, expires_in: data["expires_in"])
      ensure
        if data.is_a?(Hash)
          [data["access_token"], data["refresh_token"]].each do |value|
            Secrets.erase(value)
          end
        end
      end
    ensure
      callback&.close
      [verifier, state, code, query].each { |value| Secrets.erase(value) }
    end

    private

    def challenge(verifier)
      [Digest::SHA256.digest(verifier)].pack("m0").tr("+/", "-_").delete("=")
    end

    def register(path, redirect, token)
      @diagnostics.track(:registration) do |step|
        result = exchange(path, token, step, body: {
          "client_name" => "Elten Global Communicator", "redirect_uris" => [redirect],
          "token_endpoint_auth_method" => "none", "response_types" => ["code"],
          "grant_types" => ["authorization_code"]
        })
        raise Failure.new(:format) unless result.is_a?(Hash)
        id = result["client_id"]
        raise Failure.new(:format) unless id.is_a?(String) && id.match?(/\A[!-~]{1,512}\z/)
        if result.fetch("token_endpoint_auth_method", "none") != "none" ||
            result.fetch("redirect_uris", [redirect]) != [redirect]
          raise Failure.new(:unsupported)
        end
        id
      end
    end
  end
end

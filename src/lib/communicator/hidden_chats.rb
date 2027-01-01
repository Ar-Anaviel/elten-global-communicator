require "digest/sha2"
require "json"

module Communicator
  # Store only account-scoped fingerprints and the time of the user's action.
  # A page of conversations is not a complete list of an account's threads.
  class HiddenChats
    OutsidePage = Data.define(:account, :token, :time)

    def initialize(host, profile, diagnostics: nil, &connections)
      @host = host
      @log = diagnostics
      @profile = profile
      @path = "hidden-#{profile}"
      @connections = connections
      @saved = @host.read_json(@path, default: nil)
      @saved = {} if @saved.nil? && !file_exists?
      unless valid?(@saved)
        @log&.detail(:hidden_storage, :hidden_storage, phase: :before, reason: @saved.nil? ? :unreadable : :wrong_type)
        @saved = nil
      end
    rescue IOError, SystemCallError, JSON::ParserError => error
      @log&.detail(:hidden_storage, :hidden_storage, phase: :before, reason: :unreadable, error: error)
      @saved = nil
    end

    def unreadable? = @saved.nil?

    def include?(key, account)
      return false if !@saved || @saved.empty?
      sources = @connections.call
      return false unless sources
      account ||= sources.accounts.find { |item| item.network == key[0] && item.id == key[1] }
      return false unless account
      scope = account_key(sources, account)
      @saved.key?(scope) && @saved[scope].key?(fingerprint(scope, key.last))
    end

    def change(chat, hide)
      scope = account_key(@connections.call, chat.account)
      token = fingerprint(scope, chat.id)
      update(scope, token, hide ? Time.now.to_i : nil)
    end

    def outside_page(loaded)
      return [] if !@saved || @saved.empty?
      sources = @connections.call
      return [] unless sources
      by_account = loaded.group_by(&:account)
      sources.accounts.flat_map do |account|
        scope = account_key(sources, account)
        next [] unless @saved.key?(scope)
        known = by_account.fetch(account, []).map { |chat| fingerprint(scope, chat.id) }
        @saved[scope].except(*known).map { |token, time| OutsidePage.new(account, token, time) }
      end.sort_by(&:time).reverse
    end

    def restore(entry)
      sources = @connections.call
      raise Failure.new(:unavailable) unless sources && sources.accounts.include?(entry.account)
      update(account_key(sources, entry.account), entry.token, nil, expected: entry.time)
    end

    private

    def file_exists?
      @host.respond_to?(:data_path) && File.exist?(@host.data_path(@path))
    end

    def fingerprint(*parts)
      Digest::SHA256.hexdigest(JSON.generate(parts))
    end

    def account_key(sources, account)
      network = account.network
      raise Failure.new(:unavailable) unless sources&.for_network(network)
      # Beeper can reuse a local account ID after the linked user changes.
      beeper = sources.via_beeper.include?(network)
      fingerprint(@path, network, beeper ? "beeper" : "direct", account.id, beeper ? account.name : nil)
    end

    def valid?(data)
      data.is_a?(Hash) && data.all? do |scope, chats|
        scope.is_a?(String) && scope.match?(/\A[0-9a-f]{64}\z/) && chats.is_a?(Hash) && chats.all? do |token, time|
          token.is_a?(String) && token.match?(/\A[0-9a-f]{64}\z/) && time.is_a?(Integer) && time.positive?
        end
      end
    end

    def update(scope, token, time, expected: nil)
      raise Failure.new(:interrupted) unless @profile == SessionFiles.settings_path
      raise Failure.new(:hidden_storage) unless @saved
      # Elten uses the default both for an absent file and for a read error.
      # Never substitute a blank document for an existing list.
      initial = {} if @saved.empty? && !file_exists?
      result = @host.update_json(@path, default: initial) do |data|
        unless valid?(data)
          @log&.detail(:hidden_storage, :hidden_storage, phase: :check, reason: data.nil? ? :unreadable : :wrong_type)
          raise Failure.new(:hidden_storage)
        end
        if time
          (data[scope] ||= {})[token] = time
        else
          old = data.dig(scope, token)
          raise Failure.new(:unavailable) unless old && (!expected || expected == old)
          data[scope].delete(token)
          data.delete(scope) if data[scope].empty?
        end
      end
      unless result
        @log&.detail(:hidden_storage, :hidden_storage, phase: :finish, reason: :missing_result)
        raise Failure.new(:hidden_storage)
      end
      @saved = result
    rescue Failure
      raise
    rescue StandardError => error
      @log&.detail(:hidden_storage, :hidden_storage, phase: :apply, reason: :exception, error: error, handled: true)
      raise Failure.new(:hidden_storage), cause: nil
    end
  end
end

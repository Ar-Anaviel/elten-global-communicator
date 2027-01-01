require "openssl"
require "securerandom"
require "json"

module Communicator
  ScheduledMessage = Data.define(:id, :key, :route, :title, :group, :text, :due, :state) do
    def inspect = "#<ScheduledMessage>"
    def network = key.first
    def online? = due.nil?
    def alert? = text.nil?

    def self.route_for(chat, source)
      source.direct_client(chat.account.network) ? "direct" : "beeper/#{chat.account.name}"
    end

    def matches?(chat, source)
      chat && chat.key == key && chat.group == group && chat.title == title &&
        route == self.class.route_for(chat, source) && source.accounts.include?(chat.account)
    end

    def self.from_data(row)
      raise IOError unless row.is_a?(Hash) && row.keys.sort == members.map(&:to_s).sort
      item = new(*members.map { |field| row.fetch(field.to_s) })
      raise IOError unless item.id.is_a?(String) && item.id.match?(/\A[0-9a-f]{32}\z/) &&
        item.key.is_a?(Array) && item.key.size == 3 && NETWORKS.key?(item.network) &&
        [*item.key, item.title, item.route].all? { |s| s.is_a?(String) && !s.empty? } &&
        [true, false].include?(item.group) && %w[waiting missed uncertain failed].include?(item.state) &&
        (item.online? ? (!item.group && item.route == "direct" && %w[whatsapp telegram].include?(item.network)) :
          (item.due.is_a?(Integer) && item.due.positive?)) &&
        ((item.alert? && item.online?) || (item.text.is_a?(String) && !item.text.strip.empty?))
      item
    end
  end

  class ScheduleStore
    include StorageChecks
    LIMIT = 100
    MAX_BYTES = 16 * 1024 * 1024

    def initialize(host, profile)
      @host, @profile = host, profile
    end

    def inspect = "#<ScheduleStore>"

    def items
      @items ||= protect do
        next [].freeze unless @host.respond_to?(:data_path) && File.exist?(path)
        with_lock do |key|
          blob = read_blob
          @revision = Digest::SHA256.digest(blob)
          cipher = OpenSSL::Cipher.new("aes-256-gcm").decrypt
          cipher.key = key
          cipher.iv = blob.byteslice(0, 12)
          cipher.auth_tag = blob.byteslice(12, 16)
          cipher.auth_data = @profile
          rows = JSON.parse(cipher.update(blob.byteslice(28..)) + cipher.final)
          raise IOError unless rows.is_a?(Array) && rows.size <= LIMIT
          entries = rows.map { |row| ScheduledMessage.from_data(row) }
          raise IOError unless entries.uniq(&:id).size == entries.size
          entries.freeze
        end
      end
    end

    def replace(previous, item)
      rows = items.dup
      if previous
        index = rows.index { |row| row.equal?(previous) }
        raise Failure.new(:unavailable) unless index
        rows.delete_at(index)
      end
      rows << item if item
      raise Failure.new(:schedule_full) if rows.size > LIMIT
      protect do
        with_lock(create: @revision.nil?) do |key|
          current = Digest::SHA256.digest(read_blob) if File.exist?(path)
          raise IOError unless current == @revision
          cipher = OpenSSL::Cipher.new("aes-256-gcm").encrypt
          cipher.key = key
          iv = cipher.random_iv
          cipher.auth_data = @profile
          encrypted = cipher.update(JSON.generate(rows.map(&:to_h))) + cipher.final
          blob = iv + cipher.auth_tag + encrypted
          raise Failure.new(:schedule_full) if blob.bytesize > MAX_BYTES
          tmp = "#{path}.#{SecureRandom.hex(12)}"
          begin
            File.open(tmp, "wbx", 0o600) do |out|
              raise IOError unless out.write(blob) == blob.bytesize
              out.fsync
            end
            File.rename(tmp, path)
          ensure
            File.unlink(tmp) if File.file?(tmp)
          end
          @revision = Digest::SHA256.digest(blob)
          @items = rows.freeze
        end
      end
      item
    end

    private

    def path
      @path ||= @host.data_path("schedule-#{Digest::SHA256.hexdigest(@profile)}.bin")
    end

    def read_blob
      stat = check_file(path)
      raise IOError unless stat.size.between?(30, MAX_BYTES)
      File.binread(path, stat.size)
    end

    def with_lock(create: false)
      dir = File.dirname(path)
      Dir.mkdir(dir, 0o700) if create && !File.exist?(dir)
      SessionFiles.secure_linux_directory(dir) if Communicator.linux?
      check_directory(dir, 0o022)
      secret = "#{path}.key"
      if create && !File.exist?(path) && !File.exist?(secret)
        File.open(secret, "wbx", 0o600) { |io| io.write(SecureRandom.random_bytes(32)) }
      end
      raise IOError unless check_file(secret).size == 32
      File.open(secret, "r+b") do |io|
        raise IOError unless File.identical?(secret, io) && io.flock(File::LOCK_EX | File::LOCK_NB)
        key = io.read(32)
        begin
          yield key
        ensure
          Secrets.erase(key)
        end
      end
    end

    def protect
      yield
    rescue Failure
      raise
    rescue StandardError
      raise Failure.new(:schedule_storage), cause: nil
    end
  end
end

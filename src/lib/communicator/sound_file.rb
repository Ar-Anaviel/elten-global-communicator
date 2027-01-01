require "digest/sha2"

module Communicator
  class SoundFile
    EXTENSIONS = %w[.mp3 .wav .ogg .opus .flac].freeze
    MAX_BYTES = 2 * 1024 * 1024
    MAX_SECONDS = 10

    def initialize(host)
      @host = host
    end

    def pick
      tree = file_tree
      ok = Button.new(Language.text("OK"))
      cancel = Button.new(Language.text("Cancel"))
      form = Form.new([tree, ok, cancel], quiet: true)
      form.accept_button = ok
      form.cancel_button = cancel
      bytes = nil
      attempts = 0
      ok.on(:press) do
        attempts += 1
        log&.detail(:sound_select, :pending, phase: :retry, attempts: attempts) if attempts > 1
        bytes = selected_audio(tree.selected)
        if bytes
          form.resume
        else
          alert(Language.text("Select a local MP3, WAV, OGG, Opus or FLAC file no longer than 10 seconds and no larger than 2 MiB."))
        end
      end
      cancel.on(:press) { form.resume }
      form.wait
      bytes
    ensure
      tree&.close_preview
    end

    def preview(bytes)
      sound = decode(bytes)
      unless sound
        log&.detail(:sound_preview, :open_failed)
        return false
      end
      sound.volume = preview_volume
      @host.sound_pool.play(sound)
      sound = nil
      true
    rescue StandardError => e
      log&.detail(:sound_preview, :open_failed, error: e)
      false
    ensure
      sound&.close
    end

    def store(network, bytes)
      raise IOError unless NETWORKS.key?(network)
      log&.detail(:sound_store, :start, network: network, size_bucket: Diagnostics.size_bucket(bytes.bytesize)) if bytes.is_a?(String)
      sound = decode(bytes)
      raise IOError unless sound
      token = token_for(bytes)
      name = filename(network, token)
      file = @host.data_path(name)
      raise IOError if File.symlink?(file)
      if File.exist?(file)
        raise IOError unless File.lstat(file).nlink == 1 && path(network, token)
        log&.detail(:sound_store, :ok, network: network, cached: true)
        return token
      end
      raise IOError unless @host.write_binary(name, bytes)
      log&.detail(:sound_store, :ok, network: network, cached: false)
      token
    rescue IOError, SystemCallError => e
      log&.detail(:sound_store, :save_failed, network: network, error: e)
      raise
    ensure
      sound&.close
    end

    def valid_token?(token)
      token.is_a?(String) && token.ascii_only? && token.match?(/\Acustom-[0-9a-f]{64}\.(?:mp3|wav|ogg|opus|flac)\z/)
    end

    def path(network, token)
      return unless NETWORKS.key?(network) && valid_token?(token)
      file = @host.data_path(filename(network, token))
      unless File.lstat(file).nlink == 1
        log&.detail(:sound_lookup, :unsafe, network: network, reason: :link)
        return
      end
      bytes = LocalFile.read(file, MAX_BYTES)
      return file if bytes && token_for(bytes) == token
      log&.detail(:sound_lookup, :missing, network: network, reason: bytes ? :integrity : :unreadable)
      nil
    rescue IOError, SystemCallError, ArgumentError => e
      log&.detail(:sound_lookup, :missing, network: network, reason: :unreadable, error: e)
      nil
    end

    private

    def log
      @host.hub&.diagnostics if @host.respond_to?(:hub)
    end

    def file_tree
      FilesTree.new(Language.text("Select a notification sound"), extensions: EXTENSIONS, quiet: true, handle_file_previews: false)
    end

    def selected_audio(file)
      unless file.is_a?(String) && EXTENSIONS.include?(File.extname(file).downcase)
        log&.detail(:sound_select, :format, reason: :format)
        return
      end
      bytes = LocalFile.read(file, MAX_BYTES)
      unless bytes
        log&.detail(:sound_select, :unavailable, reason: :unreadable)
        return
      end
      sound = decode(bytes)
      bytes.freeze if sound
    rescue IOError, SystemCallError, ArgumentError => e
      log&.detail(:sound_select, :unavailable, reason: :unreadable, error: e)
      nil
    ensure
      sound&.close
    end

    def filename(network, token)
      "#{network}-#{token}"
    end

    def token_for(bytes)
      kind = format_name(bytes)
      "custom-#{Digest::SHA256.hexdigest(bytes)}.#{kind}" if kind
    end

    def format_name(bytes)
      return unless bytes.is_a?(String) && bytes.bytesize.between?(4, MAX_BYTES)
      return "wav" if bytes.start_with?("RIFF") && bytes.byteslice(8, 4) == "WAVE"
      return "flac" if bytes.start_with?("fLaC")
      return "opus" if bytes.start_with?("OggS") && bytes.byteslice(28, 8) == "OpusHead"
      return "ogg" if bytes.start_with?("OggS")
      "mp3" if bytes.start_with?("ID3") || (bytes.getbyte(0) == 255 && bytes.getbyte(1) >= 224)
    end

    def decode(bytes)
      unless format_name(bytes)
        log&.detail(:sound_decode, :format, reason: :format)
        return
      end
      sound = open_sound(bytes)
      opened = sound.opened?
      if opened && sound.length.positive? && sound.length <= MAX_SECONDS
        log&.detail(:sound_decode, :ok)
        sound
      else
        log&.detail(:sound_decode, :open_failed, reason: opened ? :duration : :format)
        sound.close
        nil
      end
    rescue StandardError => e
      log&.detail(:sound_decode, :open_failed, error: e)
      sound&.close
      nil
    end

    def open_sound(bytes)
      Sound.new(stream: bytes.dup)
    end

    def preview_volume
      Configuration.volume.to_f.clamp(0, 100) / 200.0
    end
  end
end

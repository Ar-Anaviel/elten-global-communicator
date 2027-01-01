module Communicator
  class Poll < Data.define(:question, :options, :multiple)
    LIMITS = { "whatsapp" => [255, 12], "telegram" => [255, 10], "messenger" => [200, 10] }.freeze

    def self.valid?(network, question, options, multiple)
      limits = LIMITS[network]
      return false unless limits && (multiple == true || (multiple == false && network != "messenger"))
      valid_text?(question, limits.first) && options.is_a?(Array) && options.length.between?(2, limits.last) &&
        options.all? { |option| valid_text?(option, 100) } &&
        options.map { |option| option.strip.downcase }.uniq.length == options.length
    end

    def self.valid_text?(text, limit)
      text.is_a?(String) && text.valid_encoding? && text.length <= limit && !text.strip.empty? &&
        !text.match?(/[[:cntrl:]]/)
    end

    def inspect = "#<Poll>"
    alias to_s inspect
  end

  # Read a bounded snapshot from the same local file selected by the user.
  module LocalFile
    # Record the cause before returning nil or mapping it to a public error.
    # The diagnostic filters the exception, including OS errors with paths.
    def self.issue(step, result, reason, error: nil)
      Diagnostics.current&.log&.detail(:file_io, result, file_step: step, reason: reason,
        error: error, location: caller_locations(1, 1).first)
      nil
    end

    def self.read(path, limit)
      pattern = File::ALT_SEPARATOR ? %r{\A[A-Za-z]:[\\/][^:\x00-\x1f?*|"<>]+\z} : %r{\A/(?!/)[^\x00-\x1f]+\z}
      unless path.is_a?(String) && path.valid_encoding? && path.match?(pattern)
        return LocalFile.issue(:read, :unsafe, :invalid_path)
      end
      before = File.lstat(path)
      return LocalFile.issue(:read, :unsafe, before.symlink? ? :link : :wrong_type) unless before.file?
      return LocalFile.issue(:read, :format, :size_mismatch) unless before.size.between?(1, limit)
      return LocalFile.issue(:read, :unsafe, :link) if File.symlink?(path)
      flags = File::RDONLY | File::BINARY
      flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
      flags |= File::NONBLOCK unless File::ALT_SEPARATOR
      File.open(path, flags) do |handle|
        stat = handle.stat
        # Ruby on Windows reports zero for fstat.dev even on a local disk.
        unless stat.file? && (File::ALT_SEPARATOR || stat.dev == before.dev) && stat.ino == before.ino &&
            stat.size == before.size && stat.mtime == before.mtime
          return LocalFile.issue(:read, :changed, :source_changed)
        end
        data = handle.read(limit + 1)
        return LocalFile.issue(:read, :changed, :size_mismatch) unless data && data.bytesize == stat.size
        unless handle.stat.mtime == stat.mtime && !File.symlink?(path) && File.identical?(handle, path)
          return LocalFile.issue(:verify, :changed, :source_changed)
        end
        data
      end
    rescue IOError, SystemCallError, ArgumentError, EncodingError => e
      LocalFile.issue(:read, :storage, :unreadable, error: e)
    end
  end

  class Document < Data.define(:name, :bytes, :media_kind)
    # Maximum body in a single JSON frame. Larger documents use a private file.
    MAX_BYTES = 6 * 1024 * 1024
    MAX_BASE64_BYTES = ((MAX_BYTES + 2) / 3) * 4
    EXTENSIONS = %w[.txt .pdf .docx .xlsx .pptx .odt .ods .odp .rtf .csv .epub .jpg .jpeg .png
      .mp3 .ogg .opus .wav .flac .mp4 .zip].freeze
    TYPES_BY_KIND = { document: EXTENSIONS, image: %w[.jpg .jpeg .png].freeze, video: %w[.mp4].freeze }.freeze

    def initialize(name:, bytes:, media_kind: :document)
      super
    end

    def as_media(kind)
      extensions = TYPES_BY_KIND[kind]
      raise Failure.new(:format) unless extensions && Document.valid_name?(name, extensions)
      kind == media_kind ? self : with(media_kind: kind)
    end

    def upload_fields
      fields = { "name" => name }
      fields["media_kind"] = media_kind.to_s unless media_kind == :document
      fields
    end

    def inspect = "#<Document>"
    alias to_s inspect

    def self.selection_labels(files)
      counts = files.map { |file| file.name.downcase }.tally
      files.each_with_index.map do |file, index|
        next file.name if counts[file.name.downcase] == 1
        Language.text("%{file}. Position %{number}. Size %{size}.") %
          { file: file.name, number: index + 1, size: MediaSize.text(file.size) }
      end
    end

    def self.valid_name?(name, extensions = EXTENSIONS)
      valid_leaf?(name) && extensions.include?(File.extname(name).downcase)
    end

    def self.valid_leaf?(name)
      name.is_a?(String) && name.valid_encoding? && name.bytesize.between?(1, 180) &&
        name == name.strip && !name.match?(%r{[[:cntrl:]\\/:*?"<>|\p{Cf}\p{Zl}\p{Zp}]}) &&
        !name.match?(/[^\p{L}\p{N}\p{P}\p{S}\p{M} ]|[\u034f\ufe00-\ufe0f\ufffd]/) &&
        !name.match?(/\A[. ]+\.[^.]+\z/) &&
        !name.match?(/\A(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³]) *(?:\.|\z)/i)
    end

    def size = bytes.bytesize

    def valid?
      return false unless self.class.valid_name?(name)
      return false unless TYPES_BY_KIND.key?(media_kind)
      return false unless media_kind == :document || Document.valid_name?(name, TYPES_BY_KIND.fetch(media_kind))
      return bytes.valid? if bytes.is_a?(AttachmentTransfer) || bytes.is_a?(SelectedFile)
      bytes.is_a?(String) && bytes.bytesize.between?(1, MAX_BYTES)
    end

    def with_snapshot(token)
      return yield self unless bytes.is_a?(SelectedFile)
      snapshot = disk_snapshot(token)
      yield with(bytes: snapshot)
    ensure
      MediaTrace.cleanup(snapshot, media_kind) if snapshot
    end

    def disk_snapshot(token, album_index: nil)
      MediaTrace.phase(:media_snapshot, kind: media_kind, storage: :disk, album_index: album_index,
          size_bucket: Diagnostics.size_bucket(size)) do
        next bytes.snapshot(token) if bytes.is_a?(SelectedFile)
        raise Failure.new(:format) unless bytes.is_a?(String) && valid?
        transfer = AttachmentTransfer.new
        transfer.write { |out| LocalExport.write(out, bytes) }
        token.raise_if_cancelled!
        result = transfer.finish(size)
      ensure
        transfer&.close unless result
      end
    end

    def self.read(path, defer: false)
      unless path.is_a?(String) && path.valid_encoding? && LocalExport.local_folder?(path)
        return LocalFile.issue(:select, :unsafe, :invalid_path)
      end
      name = File.basename(path)
      return LocalFile.issue(:select, :invalid_name, :format) unless valid_name?(name)
      stat = File.lstat(path)
      return LocalFile.issue(:select, :unsafe, stat.symlink? ? :link : :wrong_type) unless stat.file?
      return LocalFile.issue(:select, :empty, :size_mismatch) unless stat.size.positive?
      return new(name.freeze, SelectedFile.new(path, stat)) if defer || stat.size > MAX_BYTES
      data = MediaTrace.phase(:media_snapshot, storage: :memory, size_bucket: Diagnostics.size_bucket(stat.size)) do |step|
        content = LocalFile.read(path, MAX_BYTES)
        step.result = :unavailable if step && !content
        content
      end
      new(name.freeze, data.freeze) if data
    rescue IOError, SystemCallError, ArgumentError, EncodingError => e
      LocalFile.issue(:select, :storage, :unreadable, error: e)
    end
  end

  class DownloadedFile < Document
    def initialize(name:, bytes:, media_kind: :document)
      @preview = []
      super
    end

    def close
      return bytes.close if bytes.is_a?(AttachmentTransfer)
      @preview.empty? || @preview.pop.close
    end

    def playback_path
      raise Failure.new(:format) unless valid? && (VideoFile.name?(name) || self.class.audio_name?(name))
      ext = File.extname(name).downcase
      return bytes.playback_path(ext) if bytes.is_a?(AttachmentTransfer)
      return @preview.first.playback_path(ext) unless @preview.empty?
      file = AttachmentTransfer.new
      file.write { |out| LocalExport.write(out, bytes) }
      @preview << file.finish(size)
      file.playback_path(ext)
    ensure
      file&.close if @preview.empty?
    end

    TYPES = (EXTENSIONS + %w[.m4a .webp]).freeze
    PREVIEW_BYTES = 2 * 1024 * 1024
    AUDIO_EXTENSIONS = %w[.mp3 .ogg .opus .wav .flac .m4a].freeze

    def self.audio_name?(name)
      valid_name?(name) && AUDIO_EXTENSIONS.include?(File.extname(name).downcase)
    end

    def self.preview_kind(name, size, kind = "document")
      return unless size.is_a?(Integer) && size.between?(1, PREVIEW_BYTES)
      # WhatsApp supplies the file name of a non-voice audio clip only
      # after the download. Validate it again against the actual bytes.
      return :audio if kind == "audio" && name.nil?
      return unless %w[document file audio].include?(kind) && valid_name?(name)
      extension = File.extname(name).downcase
      return :audio if AUDIO_EXTENSIONS.include?(extension)
      :text if kind != "audio" && %w[.txt .csv].include?(extension)
    end

    def preview_kind
      self.class.preview_kind(name, size) if valid? && bytes.is_a?(String)
    end

    def preview_text
      return unless preview_kind == :text
      text = bytes.dup.force_encoding(Encoding::UTF_8)
      return unless text.valid_encoding?
      text.delete_prefix!("\uFEFF")
      return if text.empty? || text.match?(/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F-\u009F\u202A-\u202E\u2066-\u2069]/)
      text
    end

    def self.valid_name?(name, video: true)
      super(name, TYPES) || (video && VideoFile.name?(name))
    end

    def self.decode(name, data, size)
      unless valid_name?(name)
        LocalFile.issue(:decode, :invalid_name, :format)
        raise Failure.new(:format)
      end
      new(name.dup.freeze, decode_sized_bytes(data, size).freeze)
    end

    def self.decode_sized_bytes(data, size)
      unless size.is_a?(Integer) && size.between?(1, MAX_BYTES) &&
          data.is_a?(String) && data.bytesize == ((size + 2) / 3) * 4
        LocalFile.issue(:decode, :format, :size_mismatch)
        raise Failure.new(:format)
      end
      bytes = decode_bytes(data)
      unless bytes.bytesize == size
        LocalFile.issue(:verify, :format, :size_mismatch)
        raise Failure.new(:format)
      end
      bytes
    end

    def self.decode_bytes(data)
      unless data.is_a?(String) && data.bytesize.between?(4, MAX_BASE64_BYTES)
        LocalFile.issue(:decode, :format, :size_mismatch)
        raise Failure.new(:format)
      end
      data.unpack1("m0")
    rescue ArgumentError => e
      LocalFile.issue(:decode, :format, :format, error: e)
      raise Failure.new(:format), cause: nil
    end

    def self.ogg_opus?(bytes)
      bytes.bytesize >= 47 && bytes.start_with?("OggS\x00".b) && bytes.getbyte(26).positive? &&
        bytes.byteslice(27 + bytes.getbyte(26), 8) == "OpusHead"
    end

    def self.save_name(value, original = nil)
      return unless valid_leaf?(value) && !value.start_with?(".") && !value.end_with?(".")
      ext = File.extname(original.to_s)
      typed = File.extname(value)
      return if !typed.empty? && !ext.empty? && !typed.casecmp?(ext)
      # For photos the exact extension is known only after the transfer.
      return value if typed.empty? && ext.empty?
      value += ext if typed.empty?
      value if valid_name?(value)
    end

    def renamed(value)
      leaf = self.class.save_name(value, name)
      with(name: leaf.dup.freeze) if leaf
    end

    def save_in(directory, token: nil, progress: nil)
      raise Failure.new(:format) unless valid?
      token&.raise_if_cancelled!
      LocalExport.save(directory, name) do |file|
        if bytes.is_a?(AttachmentTransfer)
          bytes.read do |input|
            copied = 0
            while copied < size
              token&.raise_if_cancelled!
              count = [size - copied, AttachmentTransfer::CHUNK].min
              unless IO.copy_stream(input, file, count) == count
                LocalFile.issue(:save, :save_failed, :size_mismatch)
                raise IOError
              end
              copied += count
              progress&.update(copied, total: size)
            end
            unless input.eof?
              LocalFile.issue(:save, :save_failed, :size_mismatch)
              raise IOError
            end
            raise IOError unless bytes.valid?
          end
        else
          LocalExport.write(file, bytes)
        end
        token&.raise_if_cancelled!
        unless File.identical?(file, file.path) && !File.symlink?(file.path)
          LocalFile.issue(:save, :save_failed, :target_changed)
          raise IOError
        end
      end
    end
  end

  module LocalExport
    module_function

    def write(file, bytes)
      raise IOError unless file.write(bytes) == bytes.bytesize
    end

    def save(directory, name, &writer)
      raise ArgumentError unless DownloadedFile.valid_name?(name)
      raise ArgumentError unless directory.is_a?(String) && local_folder?(directory) &&
        File.directory?(directory) && !File.symlink?(directory)
      ext = File.extname(name)
      100.times do |index|
        leaf = index.zero? ? name : "#{name.delete_suffix(ext)} (#{index})#{ext}"
        path = File.join(directory, leaf)
        begin
          file = File.open(path, "wbx", 0o600)
        rescue Errno::EEXIST
          next
        end
        write_new_file(file, path, &writer)
        return path
      end
      LocalFile.issue(:save, :save_failed, :duplicate)
      raise Errno::EEXIST
    end

    def write_new_file(file, path)
      stat = File.lstat(path)
      unless stat.file? && stat.nlink == 1 && File.identical?(file, path)
        LocalFile.issue(:save, :save_failed, :target_changed)
        raise IOError
      end
      created = stat
      yield file
      # A failed final flush can leave the descriptor closed.
      begin
        file.close
      rescue SystemCallError, IOError => e
        LocalFile.issue(:save, :save_failed, :exception, error: e)
        raise
      end
      complete = true
    ensure
      begin
        file.close unless file.closed?
      rescue SystemCallError, IOError => e
        LocalFile.issue(:cleanup, :cleanup_failed, :exception, error: e)
        raise
      ensure
        remove_incomplete(path, created) if created && !complete
      end
    end

    def remove_incomplete(path, created)
      current = File.lstat(path)
      unless current.file? && current.nlink == 1 && current.dev == created.dev && current.ino == created.ino
        return LocalFile.issue(:cleanup, :skipped, :target_changed)
      end
      File.delete(path)
    rescue Errno::ENOENT
      nil
    rescue SystemCallError => e
      LocalFile.issue(:cleanup, :cleanup_failed, :exception, error: e)
      raise
    end

    def local_folder?(directory)
      if Communicator.posix?
        directory.match?(%r{\A/(?!/)[^\x00-\x1f]*\z})
      else
        directory.match?(%r{\A[A-Za-z]:[\\/][^:\x00-\x1f?*|"<>]*\z})
      end
    end
    private_class_method :write_new_file, :remove_incomplete
  end

  module DocumentSending
    private

    def pick_document(media_kind:)
      DocumentPicker.new.pick(media_kind: media_kind)
    end

    def choose_attachment_type(polls)
      options = [polls ? Language.text("Document/Poll") : Language.text("Documents"), Language.text("Photo"), Language.text("Video")]
      index = choose_index(options, header: Language.text("What would you like to attach?"))
      %i[document image video][index] if index && index >= 0
    end

    def document_available?
      @edit && !@recording && @chat.writable? && @hub.document_supported?(@chat, reply_to: @reply_to)
    end

    def place_document_button(fields)
      fields.delete(@attach_file) if @attach_file
      return unless document_available?
      @attach_file ||= build_document_button
      fields.insert((fields.index(@submit) || fields.index(@voice_button)) + 1, @attach_file)
    end

    def build_document_button
      button = Button.new(Language.text("Attach"))
      button.on(:press) do
        next if @closed || @sending_recording || !@form.fields.include?(button)
        operate do
          media_action(:document_send, trigger: :button, surface: :composer) do |step|
            raise Failure.new(:unavailable) unless @hub.active == @key && document_available?
            send_document(step)
          end
        end
      end
      button
    end

    def check_document_recipient(destination)
      unless valid? && @chat.key == destination.key && @chat.account == destination.account &&
          @chat.title == destination.title && @chat.writable?
        raise Failure.new(:unavailable)
      end
    end

    def send_document(step)
      destination = @chat
      network = @hub.direct_network(destination)
      polls = !@reply_to && network && @hub.poll_supported?(destination)
      kind = media_choice(step, :attachment_type) { choose_attachment_type(polls) }
      return unless kind
      check_document_recipient(destination)
      open_batch(destination, network, kind, kind == :document && polls, step)
    end

    def album_prompt(destination, files)
      text = if files.first.media_kind == :image
        Language.text("Send the photos as an album via %{service}?") % { service: NETWORKS[destination.account.network] }
      else
        Language.text("Send the videos as an album via %{service}?") % { service: NETWORKS[destination.account.network] }
      end
      summary = Language.text("Conversation. %{chat}. Number of files. %{count}. Total size %{size}.") %
        { chat: @view.chat_name(destination), count: files.size, size: MediaSize.text(files.sum(&:size)) }
      note = Language.text("The files may contain metadata, including location information. The draft and quoted message will remain in the conversation window.")
      [text, summary, *Document.selection_labels(files), note].join(" ")
    end

    def single_file_prompt(destination, doc)
      kind = doc.media_kind
      service = NETWORKS[destination.account.network]
      prompt = if kind == :image
        Language.text("Send as a photo via %{service}? The photo may contain metadata, including location information.") % { service: service }
      elsif kind == :video
        Language.text("Send as a video via %{service}? The video may contain metadata, including location information.") % { service: service }
      else
        Language.text("Send the original file as a document via %{service}, including its name and metadata?") % { service: service }
      end
      summary = Language.text("%{file}. Size %{size}. Conversation. %{chat}.") %
        { file: doc.name, size: MediaSize.text(doc.size), chat: @view.chat_name(destination) }
      note = Language.text("The draft and quoted message will remain in the conversation window.")
      [prompt, summary, note].join(" ")
    end
  end
end

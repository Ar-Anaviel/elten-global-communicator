module Communicator
  class TechnicalLog
    include StorageChecks

    MAX_BYTES = 2 * 1024 * 1024
    LINE_START = /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}[+-]\d{4}[ ](?:DEBUG|INFO|WARNING|ERROR|CRITICAL)
      [ ]op=[a-f0-9]+-\d+[ ]module=\w+[ ]egk=\d+(?:\.\d+)+[ ]stage=\w+[ ](?:bridge=\w+[ ])?result=\w+\b/x
    FILES = %w[egk.log egk.old.log].freeze
    LEVELS = %w[DEBUG INFO WARNING ERROR CRITICAL].each(&:freeze).freeze
    NETWORKS = %w[whatsapp messenger telegram beeper egk].each(&:freeze).freeze
    MEDIA_ERRORS = %w[unavailable busy timeout media_host media_network media_response media_missing media_request
      media_phone media_mismatch offline expired service format denied retry_send retry_timeout retry_unavailable
      retry_invalid retry_rejected retry_path retry_not_found download_integrity media_storage media_kind_unsupported uncertain].freeze
    MEDIA_DURATIONS = %w[wait_ms elapsed_ms prepare_ms upload_ms send_ms ack_ms download_ms verify_ms http_ms].freeze
    MEDIA_FIELDS = { "origin" => %w[live stored metadata upload], "recovery" => %w[copy retry copy_retry],
      "error_type" => MEDIA_ERRORS }.freeze
    LOCK = Mutex.new

    def self.elten_version
      return unless defined?(::Elten) && ::Elten.respond_to?(:version)
      version = ::Elten.version.to_s.sub(/\AELTEN /i, "")
      version if version.match?(/\A\d{1,2}(?:\.\d{1,3}){1,3}(?:[- .]?(?:alpha|beta|dev|rc)[- .]?\d{0,3})?\z/i)
    end

    def self.runtime
      target = Communicator.binary_target
      fields = ["platform=#{target}", "ruby=#{RUBY_VERSION}"]
      version = elten_version
      fields << "elten=#{version.tr(' ', '_')}" if version
      fields << "messagix=#{MessengerBuild::VERSION}" if defined?(MessengerBuild::VERSION)
      fields << "tdlib=#{TelegramBuild.version(target)}" if defined?(TelegramBuild)
      fields << "whatsmeow=#{WhatsAppBuild::WHATSMEOW}" if defined?(WhatsAppBuild::WHATSMEOW)
      fields << "meowcaller=#{WhatsAppBuild::MEOWCALLER}" if defined?(WhatsAppBuild::MEOWCALLER)
      fields.join(" ").freeze
    rescue Failure, KeyError
      "platform=unknown".freeze
    end

    def self.media_fields(trace)
      return [] unless trace.is_a?(Hash)
      fields = []
      MEDIA_FIELDS.each do |name, values|
        value = trace[name]
        fields << "#{name}=#{value}" if values.include?(value)
      end
      MEDIA_DURATIONS.each do |name|
        value = trace[name]
        fields << "go_#{name}=#{value}" if value.is_a?(Integer) && value.between?(0, 7_200_000)
      end
      status, attempts = trace.values_at("http", "http_attempts")
      fields << "go_http=#{status}" if status.is_a?(Integer) && status.between?(100, 599)
      fields << "go_http_attempts=#{attempts}" if attempts.is_a?(Integer) && attempts.between?(0, 10_000)
      site = trace["source"]
      fields << "go=#{site}" if site.is_a?(String) && site.match?(/\A(?:voice|media_retry|media_restore|document|transfer|forward|album)\.go:\d{1,5}\z/)
      fields
    end

    # Elten evaluates this programme under its own eltenapp:// URI. Other
    # evaluated code can provide an arbitrary filename, even an absolute one.
    SOURCE_ROOT = __FILE__.tr("\\", "/").delete_suffix("lib/communicator/technical_log.rb").freeze
    TEST_ROOT = (SOURCE_ROOT.delete_suffix("src/") + "tests/").freeze if SOURCE_ROOT.end_with?("/src/")
    HOST_PATH = %r{src/(?:main|(?:eapi|ui|scenes|ri|eltenlink|platforms)/(?:[a-z0-9_]+/)*[a-z0-9_]+)\.rb\z}i
    HOST_SOURCE = %r{(?:\A|/)#{HOST_PATH}}
    BUNDLED_HOST = %r{\A#{HOST_PATH}}
    RUBY_SOURCE = %r{/(?:lib/ruby/\d+\.\d+\.\d+|gems/(?:rubyzip|openssl|net-http|net-protocol|timeout|uri|json)-[\d.]+/lib)/
      (?:json|net|uri|openssl|zip|digest|socket|timeout|tempfile|fileutils|securerandom)(?:/[a-z0-9_/]+)?\.rb\z}ix
    LOCATION = Thread::Backtrace::Location
    FRAME_PATH = LOCATION.instance_method(:absolute_path)
    FRAME_FILE = LOCATION.instance_method(:path)
    FRAME_LINE = LOCATION.instance_method(:lineno)
    FRAME_LABEL = LOCATION.instance_method(:base_label)

    def self.frame(location)
      return unless LOCATION === location
      path = FRAME_PATH.bind_call(location)
      if !path
        return unless SOURCE_ROOT.start_with?("eltenapp://")
        path = FRAME_FILE.bind_call(location)
        # Elten's own bundled sources have no absolute path either. In the
        # installed host these locations look like src/eapi/tasks.rb.
        return unless path && (path.start_with?(SOURCE_ROOT) || BUNDLED_HOST.match?(path))
      end
      path = path.tr("\\", "/")
      if path.start_with?(SOURCE_ROOT)
        return unless path.delete_prefix(SOURCE_ROOT).match?(%r{\A(?:__app|lib/communicator/[a-z_][a-z0-9_]{0,64})\.rb\z}i)
      elsif !(defined?(TEST_ROOT) && path.start_with?(TEST_ROOT)) && !HOST_SOURCE.match?(path) && !RUBY_SOURCE.match?(path)
        return
      end
      file = File.basename(path)
      line = FRAME_LINE.bind_call(location)
      return unless file.match?(/\A[a-z_][a-z0-9_]{0,64}\.rb\z/i) && line.is_a?(Integer) && line.positive?
      name = FRAME_LABEL.bind_call(location)
      name = "block" unless name&.match?(/\A[a-z_][a-z0-9_]{0,79}[?!=]?\z/i)
      "#{file}:#{line}:#{name}"
    rescue StandardError
      nil
    end

    def self.thread_frames(source)
      locations = case source
      when Thread then Thread.instance_method(:backtrace_locations).bind_call(source, 0, 12)
      when Array then Array.instance_method(:first).bind_call(source, 12)
      end
      frames = locations&.filter_map { |loc| frame(loc) }
      frames.join(" <- ") if frames && !frames.empty?
    rescue StandardError
      nil
    end

    # A library can override exception accessors or generate classes named
    # after inputs. Read only Ruby's own metadata and known exception names.
    EXCEPTIONS = (%w[Exception StandardError RuntimeError ArgumentError TypeError IndexError KeyError RangeError
      NameError NoMethodError FrozenError LocalJumpError ThreadError ClosedQueueError ZeroDivisionError FloatDomainError
      IOError EOFError SystemCallError LoadError SyntaxError NotImplementedError SecurityError EncodingError ClipboardError
      Encoding::CompatibilityError Encoding::InvalidByteSequenceError Encoding::UndefinedConversionError
      Encoding::ConverterNotFoundError SocketError Timeout::Error JSON::JSONError JSON::ParserError JSON::GeneratorError
      JSON::NestingError URI::Error URI::InvalidURIError URI::InvalidComponentError Net::HTTPBadResponse
      Net::HTTPHeaderSyntaxError Net::ProtocolError Net::OpenTimeout Net::ReadTimeout Net::WriteTimeout
      OpenSSL::OpenSSLError OpenSSL::SSL::SSLError Zip::Error Zlib::Error Zlib::DataError Fiddle::DLError
      EltenAPI::Tasks::Busy EltenAPI::Tasks::Cancelled EltenAPI::Tasks::TimedOut Programs::ProgramError
      Audio::Error Audio::DecodeError Audio::FormatMismatch Audio::EncodingError Audio::UnsupportedOperation
      Sound::UnsupportedOperation] + Errno.constants(false).map { |name| "Errno::#{name}" }).to_h { |name| [name, name.freeze] }.freeze

    def self.exception_type(error)
      return "Communicator::VerifiedDownload::IntegrityError" if defined?(VerifiedDownload::IntegrityError) && VerifiedDownload::IntegrityError === error
      return "Communicator::MessageLimits::TooLong" if defined?(MessageLimits::TooLong) && MessageLimits::TooLong === error
      return "Communicator::Failure" if defined?(Failure) && Failure === error
      klass = Object.instance_method(:class).bind_call(error)
      EXCEPTIONS.fetch(Module.instance_method(:name).bind_call(klass), "Exception")
    end

    # A handle can replace a failure with a timeout before the UI observes
    # either. Retain the filtered fields only, never the exception, request,
    # or its Ruby backtrace locations (which can retain the original data).
    class ExceptionSnapshot
      attr_reader :fields

      def initialize(error)
        @fields = TechnicalLog.exception_fields(error).each(&:freeze).freeze
        freeze
      end
    end
    private_constant :ExceptionSnapshot

    def self.snapshot_exception(error)
      ExceptionSnapshot.new(error) if Exception === error
    end

    def self.exception_fields(error)
      return error.fields if ExceptionSnapshot === error
      return [] unless Exception === error
      fields = ["exception=#{exception_type(error)}"]
      if SystemCallError === error
        code = SystemCallError.instance_method(:errno).bind_call(error)
        fields << "errno=#{code}" if code.is_a?(Integer) && code.between?(0, 65_535)
      end
      locations = Exception.instance_method(:backtrace_locations)
      stack = locations.bind_call(error)&.first(48)&.filter_map { |loc| frame(loc) }
      fields << "backtrace=#{stack.join(' <- ')}" if stack && !stack.empty?
      cause = error
      3.times do |index|
        cause = Exception.instance_method(:cause).bind_call(cause)
        break unless Exception === cause && !cause.equal?(error)
        site = locations.bind_call(cause)&.first(8)&.filter_map { |loc| frame(loc) }&.first
        fields << "cause#{index + 1}=#{[exception_type(cause), site].compact.join('@')}"
      end
      fields
    rescue StandardError
      fields || []
    end

    def initialize(host)
      root = File.expand_path(host.data_path(""))
      profile = SessionFiles.settings_path[/\Asettings-([a-f0-9]{64})\.json\z/, 1]
      return unless profile
      @root = root
      @directory = File.join(root, "logs-#{profile}")
      @paths = FILES.map { |name| File.join(@directory, name) }
      @new_session = true
    end

    def available? = !!@paths

    def append(line)
      return unless available?
      LOCK.synchronize do
        prepare
        bytes = (line + "\n").b
        raise IOError if bytes.bytesize > MAX_BYTES
        size = check_file(@paths.first)&.size.to_i
        if size.positive? && (@new_session || size + bytes.size > MAX_BYTES)
          check_file(@paths.last)
          File.rename(@paths.first, @paths.last)
        end
        open_checked(@paths.first, File::WRONLY | File::APPEND | File::CREAT) do |io|
          # A failed write or close can leave a torn line. Never concatenate
          # the next batch onto that fragment and export it as a valid row.
          @new_session = true
          raise IOError unless io.write(bytes) == bytes.bytesize
        end
        @new_session = false
      end
    end

    def lines(previous)
      LOCK.synchronize do
        prepare
        path = @paths[previous ? 1 : 0]
        return [] unless check_file(path)
        open_checked(path, File::RDONLY) do |io|
          text = io.read(MAX_BYTES + 1).to_s.b
          @new_session = true unless previous || text.empty? || text.end_with?("\n")
          partial = text.bytesize > MAX_BYTES
          rows = text.byteslice(0, MAX_BYTES).each_line.filter_map do |raw|
            line = raw.chomp.force_encoding(Encoding::UTF_8)
            if raw.end_with?("\n") && line.valid_encoding? && line.match?(LINE_START) && !line.match?(/[[:cntrl:]]/)
              line
            else
              partial = true
              nil
            end
          end
          yield if partial && block_given?
          rows
        end
      end
    end

    def clear
      LOCK.synchronize do
        prepare
        @paths.each { |path| File.unlink(path) if check_file(path) }
        @new_session = false
      end
    end

    private

    def prepare
      SessionFiles.secure_linux_directory(@root) if Communicator.linux?
      check_directory(@root, 0o022)
      Dir.mkdir(@directory, 0o700) unless File.exist?(@directory)
      check_directory(@directory, 0o077)
    end

    def check_file(path)
      super
    rescue Errno::ENOENT
      nil
    end

    def open_checked(path, flags)
      flags |= File::NOFOLLOW | File::NONBLOCK if Communicator.posix?
      File.open(path, flags | File::BINARY, 0o600) do |io|
        raise IOError unless check_file(path) && File.identical?(path, io)
        yield io
      end
    end
  end
end

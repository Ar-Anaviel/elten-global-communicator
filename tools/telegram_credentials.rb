# frozen_string_literal: true

module EgkTelegramCredentials
  ENTRY = "lib/communicator/telegram_credentials.rb"
  ROOT = File.realpath("..", __dir__)
  LOCAL_REGISTRATION = File.join(ROOT, "Private", "EGK_Telegram_Parameters.txt").freeze
  TEMPLATE = File.binread(File.join(ROOT, "src", ENTRY)).freeze
  CONSENT = "share-with-package-recipients"
  PRIVATE = "Telegram application registration missing or invalid. This package is for private testing only."
  unless TEMPLATE.include?("API_ID = nil") && TEMPLATE.include?("api_hash = nil")
    raise "Keep Telegram credentials outside the source tree"
  end

  module_function

  def render(id, hash)
    unless id.match?(/\A[1-9][0-9]{0,9}\z/) && id.to_i < (1 << 31) && id != "17349" &&
        hash.match?(/\A[0-9a-fA-F]{32}\z/) && hash != "0" * 32
      raise PRIVATE
    end
    TEMPLATE.sub("API_ID = nil", "API_ID = #{id}").sub("api_hash = nil", %(api_hash = +"#{hash}"))
  end

  def read_registration(path)
    raise PRIVATE unless path.is_a?(String) && File.absolute_path?(path) && !path.start_with?("//", "\\\\")
    requested = File.expand_path(path)
    local = requested == LOCAL_REGISTRATION
    raise PRIVATE if !local && requested.downcase.start_with?(ROOT.downcase + "/")
    file = File.realpath(path)
    if local
      raise PRIVATE unless file == LOCAL_REGISTRATION
    elsif file.downcase.start_with?(ROOT.downcase + "/")
      raise PRIVATE
    end
    raise PRIVATE if File.symlink?(path) || !File.file?(file)
    bytes = File.open(file, "rb") do |input|
      stat = input.stat
      raise PRIVATE unless stat.file? && stat.nlink == 1 && stat.size.between?(1, 64) && File.identical?(path, input)
      input.read(65)
    end
    raise PRIVATE unless bytes && bytes.bytesize <= 64
    id, hash, extra = bytes.lines(chomp: true)
    raise PRIVATE unless id && hash && !extra
    render(id, hash)
  rescue SystemCallError, ArgumentError
    raise PRIVATE, cause: nil
  ensure
    bytes&.clear
    hash&.clear
  end

  def stage!(directory, env = ENV)
    path = env["EGK_TELEGRAM_FILE"]
    consent = env["EGK_TELEGRAM_DISTRIBUTION"]
    return if path.nil? && consent.nil?
    raise "Telegram distribution requires explicit consent" unless consent == CONSENT
    target = File.join(directory, ENTRY)
    raise PRIVATE unless File.realpath(target) == File.join(File.realpath(directory), ENTRY) && File.file?(target)
    raise PRIVATE if File.symlink?(target) || File.identical?(target, File.join(ROOT, "src", ENTRY))
    source = read_registration(path)
    verify!(ENTRY => source)
    File.open(target, "r+b") do |output|
      raise PRIVATE unless output.stat.nlink == 1 && File.identical?(target, output) && output.read(TEMPLATE.bytesize + 1) == TEMPLATE
      output.rewind
      output.write(source)
      output.truncate(output.pos)
    end
  ensure
    source&.clear
  end

  def verify!(code_files)
    source = code_files[ENTRY]
    id = source&.[](/API_ID = ([0-9]{1,10})/, 1)
    hash = source&.[](/api_hash = \+"([0-9a-fA-F]{32})"/, 1)
    raise PRIVATE unless id && hash && source == render(id, hash)
    true
  ensure
    hash&.clear
  end

  def verify_closed_test!(code_files)
    raise "Unexpected Telegram credentials in the closed beta" unless code_files[ENTRY] == TEMPLATE
    true
  end

  def verify_public_registration!(code_files, registration)
    verify!(code_files)
    expected = read_registration(registration)
    raise PRIVATE unless code_files.fetch(ENTRY) == expected
    true
  ensure
    expected&.clear
  end

  def verify_package!(file, info, closed_test: false, registration: nil)
    require "tempfile"
    require "zip"
    Tempfile.create(["egk-telegram-", ".eltenapp"], binmode: true) do |tmp|
      Zip::File.open(file) do |zip|
        entry = zip.find_entry(info.fetch(:entry))
        raise PRIVATE unless entry&.file? && entry.size.between?(1, 16 * 1024 * 1024)
        entry.get_input_stream { |io| IO.copy_stream(io, tmp, entry.size) }
      end
      tmp.close
      app = Programs::EltenAppPackage.new(tmp.path)
      raise PRIVATE unless app.signature_info && app.manifest.raw == info.fetch(:manifest).raw
      if closed_test
        verify_closed_test!(app.code_files)
      elsif registration
        verify_public_registration!(app.code_files, registration)
      else
        verify!(app.code_files)
      end
        yield app if block_given?
        true
    end
  end
end

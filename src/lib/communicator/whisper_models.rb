require "digest/sha2"
require "securerandom"

module Communicator
  # The executable comes from the signed application. Model downloads are
  # data only. Pin a repository revision as well as the bytes of every file.
  class WhisperModels
    CPP_REV = "5359861c739e955e79d9a303bcbc70fb988958b1".freeze
    CPP = {
      "tiny" => [32_152_673, "818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7"],
      "base" => [59_707_625, "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898"],
      "small" => [190_085_487, "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb"]
    }.freeze
    FASTER = {
      "tiny" => ["d90ca5fe260221311c53c58e660288d3deb8d356",
        [75_538_270, "dcb76c6586fc06cbdac6dd21f14cfd129cc4cdd9dce19bf4ffa62e59cbe6e6d1"],
        [2249, "a73a28cdfe1c43ccc7202fa333d1f89c202477271407ae9a7f19afa52039cac8"]],
      "base" => ["ebe41f70d5b6dfa9166e2c581c45c9c0cfc57b66",
        [145_217_532, "d01c3014881c9c6f3133c182f3d2887eb6ca1c789a7538c5c007196857a0a6a9"],
        [2309, "56a6d8110d311f19c8f0471e562832c7527f146b567275bfca59fcf7c184da9a"]],
      "small" => ["536b0662742c02347bc0e980a01041f333bce120",
        [483_546_902, "3e305921506d8872816023e4c273e75d2419fb89b24da97b4fe7bce14170d671"],
        [2370, "b55496ac7940a7ae47d2c01eab40edfd8701feec1229d9cce3b40014383fb828"]]
    }.freeze

    def initialize(host, size, faster)
      @faster = faster
      if faster
        revision, model, config = FASTER.fetch(size)
        repository = "Systran/faster-whisper-#{size}"
        @files = { "model.bin" => model, "config.json" => config,
          "tokenizer.json" => [2_203_239, "fb7b63191e9bb045082c79fd742a3106a12c99513ab30df4a0d47fa6cb6fd0ab"],
          "vocabulary.txt" => [459_861, "34ce3fe1c5041027b3f8d42912270993f986dbc4bb34cf27f951e34a1e453913"] }
      else
        revision = CPP_REV
        repository = "ggerganov/whisper.cpp"
        @files = { "ggml-#{size}-q5_1.bin" => CPP.fetch(size) }
      end
      @url = "https://huggingface.co/#{repository}/resolve/#{revision}/"
      @directory = File.join(File.realpath(host.cache_path("")), "whisper-#{size}-#{revision}").tr("\\", "/")
    end

    def prepare(ui)
      Dir.mkdir(@directory, 0o700) unless File.exist?(@directory)
      check_directory
      missing = @files.keys.reject { |name| File.file?(path(name)) && File.size(path(name)) == @files.fetch(name).first }
      if missing.any?
        mb = (missing.sum { |name| @files.fetch(name).first } / 1_000_000.0).ceil
        return unless ui.method(:confirm).call(Language.text("Download the speech model from Hugging Face? Approximately %{mb} MB. The model will remain on this computer. EGK does not send the recording to this service.") % { mb: mb })
        missing.each { |name| download(ui, name) }
      end
      true
    end

    def verified_path
      check_directory
      @files.each_key do |name|
        next if valid?(name, path(name))
        File.delete(path(name)) if BridgeRuntime.ordinary_file?(path(name))
        raise Failure.new(:whisper_model)
      end
      @faster ? @directory : path(@files.keys.first)
    end

    private

    def check_directory
      raise Failure.new(:whisper_model) unless BridgeRuntime.ordinary?(@directory) &&
        (Dir.children(@directory) - @files.keys).empty?
    end

    def path(name) = File.join(@directory, name)

    def valid?(name, file)
      size, digest = @files.fetch(name)
      BridgeRuntime.ordinary_file?(file) && File.size(file) == size && Digest::SHA256.file(file).hexdigest == digest
    end

    def download(ui, name)
      check_directory
      temp = File.join(File.dirname(@directory), "egk-whisper-#{SecureRandom.hex(16)}.part")
      begin
        ok = ui.method(:download_file).call(@url + name, temp, override: true)
        raise Failure.new(:whisper_download) unless ok && valid?(name, temp)
        check_directory
        File.rename(temp, path(name))
      ensure
        File.delete(temp) if BridgeRuntime.ordinary_file?(temp)
      end
    end
  end
end

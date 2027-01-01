# frozen_string_literal: true

module Communicator
  module VerifiedDownload
    REDIRECTS = {
      "github.com" => "release-assets.githubusercontent.com",
      "downloads.xiph.org" => "ftp.osuosl.org"
    }.freeze
    ORIGINS = %w[github.com codeload.github.com ffmpeg.org downloads.xiph.org proxy.golang.org xorg.freedesktop.org].freeze
    class IntegrityError < StandardError; end

    private

    def request(uri, &block)
      http = Net::HTTP.new(uri.host, 443, nil)
      http.use_ssl = true
      http.verify_mode = OpenSSL::SSL::VERIFY_PEER
      http.open_timeout = 10
      http.read_timeout = 20
      http.max_retries = 0
      headers = {"Accept-Encoding" => "identity", "User-Agent" => "EltenGlobalCommunicator/#{VERSION}"}
      http.request(Net::HTTP::Get.new(uri.request_uri, headers), &block)
    end

    def receive(uri, size, hash, token)
      raise IntegrityError unless safe_uri?(uri) && ORIGINS.include?(uri.host)
      digest = Digest::SHA256.new
      count = 0
      2.times do |step|
        token.raise_if_cancelled!
        redirect = nil
        request(uri) do |response|
          if response.is_a?(Net::HTTPRedirection)
            destination = REDIRECTS[uri.host]
            raise IntegrityError unless step.zero? && destination
            redirect = URI(response["location"].to_s)
            raise IntegrityError unless safe_uri?(redirect) && redirect.host == destination
            break
          end
          raise IOError, "#{uri.host} HTTP #{response.code}" unless response.is_a?(Net::HTTPOK)
          raise IntegrityError if response.content_length && response.content_length != size
          response.read_body do |chunk|
            token.raise_if_cancelled!
            count += chunk.bytesize
            raise IntegrityError if count > size
            digest.update(chunk)
            yield chunk
          end
        end
        break unless redirect
        uri = redirect
      end
      raise IntegrityError unless count == size && digest.hexdigest == hash
    rescue URI::InvalidURIError
      raise IntegrityError
    end

    def safe_uri?(uri)
      uri.is_a?(URI::HTTPS) && uri.host && uri.port == 443 && !uri.userinfo && !uri.fragment
    end
  end

  class SourceMaterials
    include VerifiedDownload

    # Substituted before signing. Neither the network nor the export folder
    # supplies a file name, URL or checksum.
    CATALOGUE = nil
    BRIDGES = "licenses/egk-bridges.zip"
    RECIPE = "licenses/telegram-recipe.zip"

    def initialize(host)
      @host = host
      @assets, @local, @downloads = CATALOGUE
    end

    def available? = !!@assets
    def windows_recipe? = available? && @assets.key?(RECIPE)
    def uses_xorg? = available? && @downloads.values.any? { |url, _, _| url.start_with?("https://xorg.freedesktop.org/") }
    def megabytes = (@downloads.values.sum { |_, size, _| size } + 999_999) / 1_000_000

    def save_bridges(directory)
      DownloadedFile.new(filename("modules"), asset(BRIDGES)).save_in(directory)
    end

    def download(directory, token)
      require "zip"
      require "tempfile"
      token.raise_if_cancelled!
      # No partially verified ZIP in the chosen destination, even if a
      # network request fails after the first few downloads.
      Tempfile.create(anonymous: true) do |tmp|
        tmp.binmode
        buffer = Zip::OutputStream.write_buffer(tmp) do |zip|
          if windows_recipe?
            add_recipe(zip)
          else
            add_references(zip)
          end
          @downloads.each do |name, (url, size, hash)|
            token.raise_if_cancelled!
            zip.put_next_entry(name, nil, nil, Zip::Entry::STORED)
            receive(URI(url), size, hash, token) { |chunk| zip.write(chunk) }
          end
        end
        token.raise_if_cancelled!
        buffer.rewind
        LocalExport.save(directory, filename(windows_recipe? ? "telegram" : "telegram-references")) do |io|
          while (chunk = buffer.read(256 * 1024))
            token.raise_if_cancelled!
            LocalExport.write(io, chunk)
          end
          token.raise_if_cancelled!
        end
      ensure
        buffer.close if buffer && !buffer.equal?(tmp) && !buffer.closed?
      end
    end

    private

    def filename(kind)
      "EGK-#{VERSION}-#{@host.build_id}-#{Communicator.binary_target}-#{kind}.zip"
    end

    def asset(name)
      bytes = LocalFile.read(@host.asset_path(name), Document::MAX_BYTES)
      raise IntegrityError unless bytes && Digest::SHA256.hexdigest(bytes) == @assets.fetch(name)
      bytes
    end

    def add_recipe(zip)
      Zip::File.open_buffer(StringIO.new(asset(BRIDGES))) do |source|
        @local.each do |name|
          zip.put_next_entry(name)
          zip.write(source.read(name))
        end
      end
      Zip::File.open_buffer(StringIO.new(asset(RECIPE))) do |source|
        source.each do |entry|
          zip.put_next_entry(entry.name)
          zip.write(source.read(entry.name))
        end
      end
    end

    def add_references(zip)
      zip.put_next_entry("README.txt")
      zip.write("EGK #{VERSION} / #{@host.build_id} / #{Communicator.binary_target}\n")
      zip.write("Upstream sources and historical build references only. Incomplete for relinking.\n")
      zip.write("See bridge/telegram/BUILDING.md in egk-bridges.zip for additional prerequisites.\n")
      zip.write("The WebRTC source tree and its dependencies are not included.\n")
      zip.write("PyTgCalls SDK v1.92.1 uses Boost sources 1.92.0.\n")
      zip.write("Inspect historical build scripts before use. Some fetch unpinned code from the network.\n")
      if uses_xorg?
        zip.write("X.Org release archives match the input versions, not the exact Git checkout layout.\n")
        zip.write("See licenses/go-notices.txt for corrections to the vendor component list.\n")
      end
      @downloads.each { |name, (url, _, _)| zip.write("#{name}  #{url}\n") }
      zip.put_next_entry("SHA256SUMS")
      @downloads.each { |name, (_, _, hash)| zip.write("#{hash}  #{name}\n") }
    end
  end
end

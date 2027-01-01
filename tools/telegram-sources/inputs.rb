# frozen_string_literal: true

module TelegramSources
  # Relative paths only. Never include a private working tree, a Go cache
  # directory, or arbitrary contents of the developer's SDK.
  module Inputs
    UPSTREAM = {
      "fetch/ntgcalls.zip" => ["upstream/ntgcalls-3.0.7.zip", "324717a937669b242e399151629473062c9749173b037e0e1c7243f12890e90a"],
      "media-work/opus-1.6.1.tar.gz" => [nil, "6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1"],
      "media-work/opus-1.6.1/COPYING" => ["licenses/opus.txt", "01e1167d54a096d123cf6dfbbeb19587278845c6481d2d66d545669846079551"],
      "boost-work/boost-1.92.0-b2-nodocs.tar.gz" => [nil, "e2a814b3a158ab482c7a3d330f8bf5a7a8423d258a4e2fb396996e00fcee2111"],
      "sdk/e2e_api.tl" => [nil, "f4d154dc8cf2b45886b21536d3f00ea19122376eb1bbdfdbccd6866d4e1d72ee"],
      "tools/go/LICENSE" => ["licenses/go.txt", "911f8f5782931320f5b8d1160a76365b83aea6447ee6c04fa6d5591467db9dad"]
    }.freeze
    LEGACY_FFMPEG = {
      "media-work/ffmpeg-9.0.2.tar.xz" => [nil, "8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e"],
      "media-work/ffmpeg-9.0.2.tar.xz.asc" => [nil, "d617fd94ea354dadd2a8bb16243d37c44e1e9729b06b6ad58fe30bfb0fa943f2"],
      "media-work/ffmpeg-9.0.2/COPYING.LGPLv2.1" => ["licenses/lgpl-2.1.txt", "246041b6ecf9bc32d718a62c57877c78b5eb397b6467e74ed7ae2626ab189c30"]
    }.freeze
    WINDOWS = {
      "media-work/ffmpeg-9.0.3.tar.xz" => [nil, "ca9648b3add91f598ae8fecdddc18d8e58adc210efff22fd14a3ed39664aa7da"],
      "media-work/ffmpeg-9.0.3.tar.xz.asc" => [nil, "f3bf04dd2abbc2c2ae6b679eac26164ed44e410da2c6406671003a1b41b19c33"],
      "media-work/ffmpeg-9.0.3/COPYING.LGPLv2.1" => ["licenses/lgpl-2.1.txt", "246041b6ecf9bc32d718a62c57877c78b5eb397b6467e74ed7ae2626ab189c30"],
      "media-work/openh264-1bca62311e447fd9c39fc93de2c4b96cd5ce971c/LICENSE" => ["licenses/openh264-headers.txt", "dd5c1c9668512530fa5a96e4c29ac4033d70a7eeb0eed7a42fddb6dd794ebdbb"],
      "sdk/openh264/src/include/wels/codec_api.h" => [nil, "21f29b20c24f7c7946f2e243d0bc2532fb3542f6c28af338209477e70d9036c9"],
      "sdk/openh264/src/include/wels/codec_app_def.h" => [nil, "a40581a24263866dca19911928f7bc4eb354ff78d9dd56dbf0f55fc4fd923726"],
      "sdk/openh264/src/include/wels/codec_def.h" => [nil, "f974d269b5935e8dc7265b8bfc02f60e5185b4d6165d30541d2758a4506f1979"],
      "sdk/openh264/src/include/wels/codec_ver.h" => [nil, "7064ce53c15b1ed4295740a01293865c3306c23845562fe40bb11c1cea481f36"],
      "sdk/libcxx/include/__config_site" => [nil, "fcac9dc8ea709997ab8b43af6c4e4e2a3674531c6f6303ca42eaf1e3fe189064"],
      "sdk/libcxx/include/__assertion_handler" => [nil, "6f9934bea04c9e23f264a82725925354274af6ca2651a1056a737f96a73d0193"],
      "sdk/libcxx/LICENSE.TXT" => ["licenses/libcxx.txt", "539dd7aed86e8a4f12cbdd0e6c50c189c7d74847e4fecc64ce2c6ee3a01da38b"],
      "sdk/libcxx/BUILDTOOLS-LICENSE" => ["licenses/chromium-buildtools.txt", "ff11d445fb41a1087c7630e120ab15f1a2cb67c1b707173cb494141805fca35e"],
      "sdk/libwebrtc/src/VERSIONS" => ["licenses/webrtc-arm64-versions.txt", "5597ac20c3c76b4cf72b25a19a133fdadef88849245511009d4aef769b079e27"],
      "sdk/boost/THIRD_PARTY_NOTICES.md" => ["licenses/boost-arm64.md", "5efc21dcb4d2fbe9b3b66a168ce3611d46309ce49422c0449844f8cf3b3e18e5"]
    }.freeze
    # Pin all cache files, including the metadata. The Go h1 digests below
    # independently check the extracted sources and go.mod against go.sum.
    MODULES = {
      "github.com/ebitengine/purego" => %w[v0.11.3
        794b433246c662b29a0b48f2f07b1814bfe15ca61744de88f05d18d7795f77c2
        b63c9137b0c2608c4cd43a0234cbaeb777bc0d43a29744f2058c1da82b6d358e
        4e6ae281cbf43c10898b92d312ee2dfc0ec4e12f092b574b404e3a270e5ac2c4],
      "golang.org/x/sys" => %w[v0.51.0
        10f9cb628114e11cc863455fadc93013e1b666dc99267c37eb9125dabab4b02c
        9522f4c9806d1c26586ea80fa56292929bd295865e71981927f52996c6b1c831
        2e5c775ffb47b27d6002265ea698bdbb170be3806c91bee7a29f5958af45e04d]
    }.freeze

    def upstream
      files = UPSTREAM.merge(@legacy ? LEGACY_FFMPEG : WINDOWS)
      files.each do |path, (name, pin)|
        check(path) { file(name || path, @base, path, pin) }
      end
    end

    def go_modules
      mod = data("bridge/telegram/go.mod")
      sums = data("bridge/telegram/go.sum").lines.map(&:strip)
      raise "Review Go modules" unless sums.size == MODULES.size * 2
      MODULES.each do |name, (version, *hashes)|
        check(name) do
          raise "Different Go module" unless mod.lines.map(&:strip).include?("#{name} #{version}")
          source, spec, info = %w[zip mod info].zip(hashes).map do |ext, pin|
            path = "#{name}/@v/#{version}.#{ext}"
            file("go-proxy/#{path}", ENV.fetch("GOMODCACHE"), "cache/download/#{path}", pin)
          end
          raise "Bad version" unless JSON.parse(File.binread(info)).fetch("Version") == version
          root = "#{name}@#{version}/"
          # Go proxy ZIPs have an intentionally unset modification time.
          previous = Zip.warn_invalid_date
          begin
            Zip.warn_invalid_date = false
            Zip::File.open(source) do |zip|
              check_h1(sums, "#{name} #{version}", zip.entries.map(&:name)) { |entry| zip.read(entry) }
              raise "Different go.mod" unless zip.read("#{root}go.mod") == File.binread(spec)
              text("licenses/#{File.basename(name)}.txt", zip.read("#{root}LICENSE"))
            end
          ensure
            Zip.warn_invalid_date = previous
          end
          check_h1(sums, "#{name} #{version}/go.mod", ["go.mod"]) { File.binread(spec) }
        end
      end
    end

    def check_h1(sums, key, names)
      digest = Digest::SHA256.new
      names.sort.each { |name| digest << "#{Digest::SHA256.hexdigest(yield(name))}  #{name}\n" }
      raise "Go content checksum mismatch for #{key}" unless sums.include?("#{key} h1:#{digest.base64digest}")
    end
  end
end

# frozen_string_literal: true

require "digest"
require "zip"

module TelegramSources
  # The vendor updated v9.0.2 on 27 November. Use the earlier CI run.
  module HistoryInputs
    BASE = "preservation/ffmpeg-20261111"
    OPENH264 = "1bca62311e447fd9c39fc93de2c4b96cd5ce971c"
    OPENH264_ZIP = "media-work/openh264-v2.7.0.zip"
    OPENH264_PIN = "b1da7c75c1e6c69637cc27297473e4abe881eead289fec658c1951dce84e6a2d"

    # Pins establish identity, not permission to redistribute build scripts.
    # Use only for local reference until the respective licences are confirmed.
    ARCHIVES = {
      "nv-codec-headers-13.1.15.0.zip" => ["FFmpeg/nv-codec-headers", "0a6fba9a2820628b8103464f4c8753ee05838baa",
        "01f93436056a66b889192d28858eb9e49d69bca7a34ca95f37043a78fbc7c10d"],
      "ffmpeg-build.zip" => ["pytgcalls/ffmpeg", "cdd7483ab2e5d506cb57976f199b64f9667fe175",
        "38e5b07eb89ec2cb9e80f76ad11ded911e040092f67c02145641cbb5f27f9af6"],
      "openh264-build.zip" => ["pytgcalls/openh264", "4724c2f7310c4fb700826e10111088860b4d479e",
        "b744331e23a88e1f94580b0e6d1f9f70402d241c99abf2af15e3f569d1e5947d"],
      "build-toolkit.zip" => ["pytgcalls/build-toolkit", "f0ad2519c1df29cc0940dedf208441051239db0c",
        "5cd588734c782eb0205b3ff99685fd39b2247ad5a9420650a897be0882f6cb01"],
      "boost-build.zip" => ["pytgcalls/boost", "74d994b67a153a8efec6d9526e36f6ba2d96ef18",
        "3b259dbb304d974831ed06d91b44ecbecf46472cedc67e67c7a61a322b9e25c3"],
      "webrtc-build.zip" => ["pytgcalls/webrtc-build", "68ad3945e8fb9c66c0ab28d353243b8e19a8a629",
        "7be7d94d6577fce75511cc45782f8130be25cdba41f5eccf2c6358e76f11923d"],
      "mesa-build.zip" => ["pytgcalls/mesa", "a91039d4c0f0095272409e834774f695d98ff21d",
        "7c299a20932370a55176f38ff46a3d48d348640d21b5ac74addece5b1a198252"]
    }.freeze

    # Source files used by Meson with -Dtests=disabled. Meson still reads
    # test/meson.build. Omit test vectors, Android/Windows Phone samples
    # and prebuilt artefacts. Preserve original bytes, including line endings.
    def self.openh264(sdk)
      return enum_for(__method__, sdk) unless block_given?
      path = File.join(sdk, OPENH264_ZIP)
      raise "Unexpected source path" unless File.realpath(path) == File.realpath(sdk) + "/" + OPENH264_ZIP
      raise "Unexpected OpenH264 archive" unless Digest::SHA256.file(path).hexdigest == OPENH264_PIN
      Zip::File.open(path) do |zip|
        raise "Unexpected OpenH264 revision" unless zip.comment == OPENH264
        prefix = "openh264-#{OPENH264}/"
        zip.each do |entry|
          next if entry.directory?
          raise "Unexpected OpenH264 file" unless entry.file? && entry.name.start_with?(prefix)
          name = entry.name.delete_prefix(prefix)
          next if name.end_with?("/.gitignore", ".vcproj", ".rc")
          next unless %w[LICENSE CONTRIBUTORS README.md meson.build meson_options.txt openh264.def test/meson.build].include?(name) ||
            name.match?(%r{\Acodec/(?:meson[.]build|(?:api|common|console|decoder|encoder|processing)/[\w./+-]+)\z})
          raise "Unexpected source name" if name.split("/").include?("..")
          yield name, zip.read(entry)
        end
      end
    end
  end
end

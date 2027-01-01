# frozen_string_literal: true

require_relative "history_inputs"
require_relative "inputs"

module TelegramSources
  module PosixInputs
    VENDOR = {
      "osx-arm64" => "50e57e657fd97bf2f58fe3ef42b28db8e3192a15d82f641af7c1712f6f386391",
      "linux-x64" => "8e56eb9c49af9d73202ceb954db4cf642f8a0ae5cca70f016237c2b227edcf56",
      "linux-arm64" => "418e5ae805a6a2fd8775c6b36d44f99bc8b4484af57d7b169a82218e2fabb86c"
    }.freeze
    RECIPES = {"webrtc-build.zip" => 376_360, "build-toolkit.zip" => 12_768, "boost-build.zip" => 6441}.freeze
    VENDOR_MEDIA = {"ffmpeg-build.zip" => 6613, "openh264-build.zip" => 8538}.freeze
    VENDOR_LINUX = {"nv-codec-headers-13.1.15.0.zip" => 91_624, "mesa-build.zip" => 5973}.freeze

    # PyTgCalls GLib / libx11 builds 43182465646 and 43182886555.
    # These are downloads from the authors, never redistributed wrappers.
    LINUX_REVISIONS = {
      "references/glib-build.zip" => ["pytgcalls/glib", "d12e38f484b44f1e3427fdbe62ded50ab14ecd98",
        6013, "0bc6af002bf395994fc1d42ddbd9835005347474dd0ec06ef062409542f29d9b"],
      "references/libx11-build.zip" => ["pytgcalls/libx11", "d570a96a3bfee4fb825f0257a5ee4a6bc160923c",
        4977, "a8d6c71f2d61dc646c9a0934ec8452f3867a04a825aaf6eff889bd980f82a0e6"],
      "upstream/glib-2.90.1.zip" => ["GNOME/glib", "e05063ccc6c8f222465a1080927f4c14349f3de6",
        11_876_353, "b0bdcaf94aeae201559c5766aae269821c084dbe48fa1bfa16895806d86cccdd"],
      "upstream/expat-2.9.0.zip" => ["libexpat/libexpat", "a76b1174c1ea52abb639a4c69d52b630a8a106a2",
        8_672_951, "83930d54341440723fb209cf1bb38ad2d560864b80cb5a5a8c6c190260942c76"]
    }.freeze
    # GNOME/glib subprojects/{libffi,pcre2}.wrap. Use the exact Meson
    # patches from the project's releases without executing Meson.
    GLIB_INPUTS = {
      "libffi/libffi/releases/download/v3.5.2/libffi-3.5.2.tar.gz" =>
        [1_423_124, "f3a3082a23b37c293a4fcd1053147b371f2ff91fa7ea1b2a52e335676bac82dc"],
      "mesonbuild/wrapdb/releases/download/libffi_3.5.2-1/libffi_3.5.2-1_patch.zip" =>
        [15_491, "1ee3035d92e4df3541d0b2b8d192d2fa183b46e4a3d68c00d8f71ede354bee74"],
      "PCRE2Project/pcre2/releases/download/pcre2-10.46/pcre2-10.46.tar.bz2" =>
        [2_035_354, "15fbc5aba6beee0b17aecb04602ae39432393aba1ebd8e39b7cabf7db883299f"],
      "mesonbuild/wrapdb/releases/download/pcre2_10.46-1/pcre2_10.46-1_patch.zip" =>
        [4003, "761d16c89b9c13812842916b7ee970650ee7c1810f83bc567351faf7365b66be"]
    }.freeze
    # X.Org release tarballs for every version in libx11/libraries.properties.
    # Release tarballs are not byte-identical to Git checkouts.
    XORG = {
      "lib/libXi-1.8.4" => [422_212, "ddd6057b89a91903bc2f884d55c8467440906945e482c36547260dff28661afc"],
      "lib/libxcb-1.17.0" => [455_208, "599ebf9996710fea71622e6e184f3a8ad5b43d0e5fa8c4e407123c88a59a6d55"],
      "lib/libX11-1.8.14" => [1_897_544, "bbc78c46217174655c2b32b138ad119f3ac15f50808b4d0b3a2677a4b1afc950"],
      "lib/libXau-1.0.12" => [282_624, "74d0e4dfa3d39ad8939e99bda37f5967aba528211076828464d2777d477fc0fb"],
      "lib/libXext-1.3.7" => [347_068, "6c643c7035cdacf67afd68f25d01b90ef889d546c9fcd7c0adf7c2cf91e3a32d"],
      "lib/libXtst-1.2.6" => [299_372, "f94f0b37c07d80d877f3eda2c2405cc7e62aa9842f6310354aa349e3d66a4fe5"],
      "lib/libXrandr-1.5.5" => [288_912, "72b922c2e765434e9e9f0960148070bd4504b288263e2868a4ccce1b7cf2767a"],
      "lib/libXfixes-6.0.2" => [270_896, "39f115d72d9c5f8111e4684164d3d68cc1fd21f9b27ff2401b08fddfc0f409ba"],
      "lib/xtrans-1.6.0" => [177_156, "faafea166bf2451a173d9d593352940ec6404145c5d1da5c213423ce4d359e92"],
      "lib/libXdamage-1.1.7" => [265_336, "127067f521d3ee467b97bcb145aeba1078e2454d448e8748eb984d5b397bde24"],
      "lib/libXrender-0.9.13" => [316_404, "3fe88c609df6782e1e7af2e4de36b2563d70cd70ff7dcb1cda561ad64912bb64"],
      "lib/libXcomposite-0.4.7" => [272_620, "8bdf310967f484503fa51714cf97bff0723d9b673e0eecbf92b3f97c060c8ccb"],
      "util/util-macros-1.20.2" => [83_592, "9ac269eba24f672d7d7b3574e4be5f333d13f04a7712303b1821b2a51ac82e8e"],
      "proto/xcb-proto-1.17.0" => [151_748, "2c1bacd2110f4799f74de6ebb714b94cf6f80fb112316b1219480fd22562148c"],
      "proto/xorgproto-2026.1" => [771_720, "f9bfe4a9ed8c8ab9d2a3b0d49797f046052dadd06b7a8b45dbffaffb137e8290"]
    }.freeze

    module_function

    def linux_files
      files = LINUX_REVISIONS.transform_values do |repo, commit, size, hash|
        ["https://codeload.github.com/#{repo}/zip/#{commit}", size, hash]
      end
      GLIB_INPUTS.each do |path, (size, hash)|
        files["upstream/glib-subprojects/#{File.basename(path)}"] = ["https://github.com/#{path}", size, hash]
      end
      XORG.each do |path, (size, hash)|
        files["upstream/xorg/#{File.basename(path)}.tar.xz"] =
          ["https://xorg.freedesktop.org/archive/individual/#{path}.tar.xz", size, hash]
      end
      files
    end

    def references(target)
      raise ArgumentError, target unless VENDOR.key?(target)
      files = {}
      recipes = RECIPES.dup
      files[HistoryInputs::OPENH264_ZIP] = ["https://codeload.github.com/cisco/openh264/zip/#{HistoryInputs::OPENH264}",
        60_847_662, HistoryInputs::OPENH264_PIN]
      recipes.merge!(VENDOR_MEDIA)
      if target.start_with?("linux-")
        recipes.merge!(VENDOR_LINUX)
        files.merge!(linux_files)
      end
      recipes.each do |name, size|
        repo, commit, pin = HistoryInputs::ARCHIVES.fetch(name)
        files["references/#{name}"] = ["https://codeload.github.com/#{repo}/zip/#{commit}", size, pin]
      end
      files
    end
  end
end

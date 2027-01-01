module Communicator
  module TelegramBuild
    VERSIONS = {
      "windows-x64" => "1.8.73",
      "osx-arm64" => "1.8.73",
      "windows-arm64" => "1.8.72",
      "linux-x64" => "1.8.73",
      "linux-arm64" => "1.8.73"
    }.transform_values(&:freeze).freeze

    def self.version(target = Communicator.binary_target) = VERSIONS.fetch(target)

    def self.modified_library?(target)
      %w[windows-x64 windows-arm64].include?(target) && calls_available?(target)
    end

    def self.calls_available?(target)
      return true if TelegramVoiceLibrary.optional?(target)
      digest = BY_TARGET.dig(target, "ntgcalls.dll")
      digest.is_a?(String) && digest.match?(/\A[0-9a-f]{64}\z/)
    end

    MAC_FILES = {
      "egc-telegram" => "19c468fb854e065a28d6e270116bfb8d46756b8162e9be7f96ca5de7330f8a84".freeze,
      "libtdjson.dylib" => "6a10903ea6e56767df19fcba2bdf74f4a1097d26487fc812626e31cb0115259d".freeze
    }.freeze

    FILES = {
      "egc-telegram.exe" => "7e1643e8564c6a192fed90d9542cc49ff30186865b51f6ae720c823d866105b0".freeze,
      "libtdjson.dll" => "7400f715e033d13e94d785f336805f5da27fd3421361854737580f14d544f944".freeze,
      "ntgcalls.dll" => "b2153cfbc65079a4c82592acd867e55322e0b5b6f59f817dcd390228da7b023a".freeze
    }.freeze

    WINDOWS_ARM64_FILES = {
      "ntgcalls.dll" => "619ecb503719c983a398bc53c6cc2272e842f83242a724131997ab87caba9907".freeze,
      "egc-telegram.exe" => "3019a7cfc9fa11a58845232d6fe5b0ba56f85895534cc6ce566d60747dea1599".freeze,
      "libc++.dll" => "57dfc4b8152b8638fcb3d5cc270553505cb15d5ba0a2d0922fc6825ac16e34ce".freeze,
      "libcrypto-4-arm64.dll" => "1620172521f7d3b2fe5b0e9be357d0eb577957397b8743a1d5e0ca943909bf8e".freeze,
      "libssl-4-arm64.dll" => "c86f3b0c8d9433fbd4f8f1d6775a823a975f623ecde5ebb8a790e0b7b05ba4b5".freeze,
      "libtdjson.dll" => "cb2879b306bbb716622483d766f142a71f781fc91a600a601a448aab4d2c9205".freeze,
      "libz-1.dll" => "362f5c8d0aef11974ad36136ee6d04f6d32b681e3a7289bfa1b65052beaab057".freeze
    }.freeze

    LINUX_X64_FILES = {
      "egc-telegram" => "e2d764c13ac7a01a7afbd110f56486e20a5afa422a6ed87f0f2bccad57bd19fd".freeze,
      "libtdjson.so" => "4c91ca97e50d87330b1569f4a0951cac4a252752899582db53a0eb2d36f63696".freeze
    }.freeze

    LINUX_ARM64_FILES = {
      "egc-telegram" => "eb65287db9381350f213e83bccb69a21b8195c904a89683b835f4cd01323c830".freeze,
      "libtdjson.so" => "1b8a412d47947f0fb334bb66dfd52a18f9fd1ef6ebf13a2d7e9fcdfcb13a49d9".freeze
    }.freeze

    BY_TARGET = {
      "windows-x64" => FILES,
      "osx-arm64" => MAC_FILES,
      "windows-arm64" => WINDOWS_ARM64_FILES,
      "linux-x64" => LINUX_X64_FILES,
      "linux-arm64" => LINUX_ARM64_FILES
    }.freeze
  end
end

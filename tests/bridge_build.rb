require "tmpdir"

class BridgeBuildTest < Minitest::Test
  def test_source_changes_require_a_new_bridge_but_test_changes_do_not
    Dir.mktmpdir do |root|
      files = %w[bridge/whatsapp/go.mod bridge/messenger/go.mod bridge/telegram/go.mod
        bridge/sessionvault/storage.go bridge/messenger/main.go bridge/messenger/main_test.go
        tools/voice_overlay.rb tools/voice/egk_ack.go]
      files.each do |file|
        FileUtils.mkdir_p(File.dirname(File.join(root, file)))
        File.binwrite(File.join(root, file), file)
      end
      target = "windows-x64"
      binaries = EgkBuild.binaries(target)
      records = BridgeBuild::SERVICES.to_h do |name|
        file = BridgeBuild.path(name, target)
        digest = BridgeBuild.source_digest(name, files, root: root)
        [file, BridgeBuild.recipe(name, target, digest).merge("sha256" => binaries.fetch(file))]
      end
      check = -> { BridgeBuild.verify!(target, binaries, files:, root:, records:) }
      assert check.call
      files.each do |file|
        path = File.join(root, file)
        File.binwrite(path, "modified")
        if file.end_with?("_test.go")
          assert check.call
        else
          assert_raises(RuntimeError, &check)
        end
        File.binwrite(path, file)
      end
      records.values.first["arch"] = "arm64"
      assert_raises(RuntimeError, &check)
    end
  end
end

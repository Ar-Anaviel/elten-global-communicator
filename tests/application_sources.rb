require "fileutils"
require "tmpdir"
require_relative "../tools/application_sources"

class ApplicationSourcesTest < Minitest::Test
  Sources = ApplicationSources

  def test_public_sources_need_matching_signed_pins_and_the_full_licence
    require_relative "../tools/source_delivery"
    target = "linux-x64"
    names = SourceDelivery.assets(target)
    paths = Sources.ruby_paths(File.binread(File.join(Sources::ROOT, "src", Sources::ENTRY)))
    code = paths.to_h { |name| [name, File.binread(File.join(Sources::ROOT, "src", name))] }
    Dir.mktmpdir("egk-pins-") do |dir|
      path = File.join(dir, "egk-source.zip")
      Sources.create(path)
      assets = { Sources::ARCHIVE => File.binread(path), BridgeSources::ARCHIVE => "synthetic modules" }
      code[Sources::CATALOGUE] = assets.transform_values { |bytes| Digest::SHA256.hexdigest(bytes) }.inspect
      assets[Sources::GPL] = File.binread(File.join(Sources::ROOT, "src", Sources::GPL))
      verify = ->(list) { SourceDelivery.verify_installer_sources!(target, code, list) { |name| assets.fetch(name) } }
      assert verify.call(names)
      assert_raises(RuntimeError) { verify.call(names - [Sources::ARCHIVE]) }
      assert_raises(RuntimeError) { verify.call(names + ["licenses/extra.zip"]) }
      assets.keys.each do |name|
        previous = assets[name]
        assets[name] = "changed"
        assert_raises(RuntimeError) { verify.call(names) }
        assets[name] = previous
      end
    end
  end

  def with_sources
    Dir.mktmpdir("egk-app-sources-") do |tmp|
      root = File.realpath(tmp)
      entry = "src/#{Sources::ENTRY}"
      Sources::INPUTS.each do |name|
        path = File.join(root, name)
        FileUtils.mkdir_p(File.dirname(path))
        FileUtils.copy_file(File.join(Sources::ROOT, name), path)
      end
      names = (Sources::TEMPLATES - [Sources::ENTRY]) + ["lib/communicator/sample.rb", "lib/communicator/test.rb"]
      contents = names.map { |name| "require_relative \"#{name.delete_suffix('.rb')}\"\n" }.join
      File.binwrite(File.join(root, entry), contents)
      names.last(2).each { |name| File.binwrite(File.join(root, "src", name), "value = 'próba: #{name}'\n") }
      File.binwrite(File.join(root, "tools/local.log"), "local only")
      File.binwrite(File.join(root, "src/lib/communicator/session.rb"), "local only")
      code = (names + [Sources::ENTRY]).to_h { |name| [name, File.binread(File.join(root, "src", name))] }
      Sources::TEMPLATES.each { |name| code[name] = "staged data" }
      code[Sources::CREDENTIALS] = "API_ID = 123456\ndef self.api_hash = +\"#{"a" * 32}\"\n"
      yield root, code, File.join(root, "sources.zip")
    end
  end

  def test_archive_contains_only_templates_and_reviewed_build_materials
    with_sources do |root, code, path|
      Sources.create(path, root: root)
      bytes = File.binread(path)
      assert Sources.verify!(bytes, code_files: code, root: root)
      assert_raises(Errno::EEXIST) { Sources.create(path, root: root) }
      assert_equal bytes, File.binread(path)
      Zip::File.open(path) do |zip|
        names = zip.entries.map(&:name)
        assert_equal (Sources::INPUTS + [Sources::HASHES]).sort, names.sort
        assert_empty names.grep(/private|\.log$|session\.rb|sample\.rb|communicator\/test\.rb/i)
        assert_includes zip.read("LICENSE.md"), "GPL-3.0-only"
        assert_includes zip.read("src/#{Sources::CREDENTIALS}"), "API_ID = nil"
        assert_includes zip.read("src/#{Sources::CATALOGUE}"), "CATALOGUE = nil"
        assert_includes zip.read(Sources::HASHES), Digest::SHA256.hexdigest(code.fetch("lib/communicator/sample.rb"))
      end
      altered = code.merge("lib/communicator/sample.rb" => "different")
      assert_raises(RuntimeError) { Sources.verify!(bytes, code_files: altered, root: root) }
      Zip::File.open(path) { |zip| zip.get_output_stream("extra.txt") { |io| io.write("extra") } }
      assert_raises(RuntimeError) { Sources.verify!(File.binread(path), root: root) }
    end
  end

  def test_licence_and_notice_are_required
    original = File.binread(File.join(Sources::ROOT, "src", Sources::GPL))
    assert Sources.verify_licence!(original)
    assert_raises(RuntimeError) { Sources.verify_licence!(original.delete_suffix("\n").chop) }
    with_sources do |root, _, path|
      File.binwrite(File.join(root, "LICENSE.md"), "No licence")
      assert_raises(RuntimeError) { Sources.create(path, root: root) }
      refute File.exist?(path)
    end
  end

  def test_packaging_refuses_staged_data_and_multiple_links
    with_sources do |root, code, path|
      telegram = File.join(root, "src", Sources::CREDENTIALS)
      blank = File.binread(telegram)
      File.binwrite(telegram, blank + code.fetch(Sources::CREDENTIALS))
      assert_raises(RuntimeError) { Sources.create(path, root: root) }
      File.binwrite(telegram, blank)
      catalogue = File.join(root, "src", Sources::CATALOGUE)
      template = File.binread(catalogue)
      File.binwrite(catalogue, template.sub("CATALOGUE = nil", "CATALOGUE = []"))
      assert_raises(RuntimeError) { Sources.create(path, root: root) }
      File.binwrite(catalogue, template)
      File.link(telegram, File.join(root, "second-copy.rb"))
      assert_raises(RuntimeError) { Sources.create(path, root: root) }
      refute File.exist?(path)
    end
  end

  def test_restore_checks_every_file_before_writing_and_keeps_clean_templates
    with_sources do |root, code, path|
      Sources.create(path, root: root)
      destination = File.join(root, "restored")
      Zip::File.open(path) do |zip|
        zip.each do |entry|
          file = File.join(destination, entry.name)
          FileUtils.mkdir_p(File.dirname(file))
          File.binwrite(file, zip.read(entry.name))
        end
      end
      first, last = (code.keys - Sources::TEMPLATES).map { |name| File.join(destination, "src", name) }
      assert_raises(RuntimeError) { Sources.restore!(code.merge("extra.rb" => "extra"), root: destination) }
      assert_raises(RuntimeError) { Sources.restore!(code.merge("lib/communicator/test.rb" => "changed"), root: destination) }
      File.binwrite(last, "existing file")
      assert_raises(RuntimeError) { Sources.restore!(code, root: destination) }
      assert_equal "existing file", File.binread(last)
      refute File.exist?(first)
      File.delete(last)
      assert_equal 2, Sources.restore!(code, root: destination)
      code.each_key do |name|
        assert_equal File.binread(File.join(root, "src", name)), File.binread(File.join(destination, "src", name))
      end
    end
  end
end

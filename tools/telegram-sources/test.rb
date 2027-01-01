# frozen_string_literal: true

# Small offline regression tests. No SDK, real cache, Go, Git or Elten needed.
require "tmpdir"
require_relative "../telegram_sources"

def rejects(pattern)
  yield
rescue RuntimeError => e
  raise unless pattern.match?(e.message)
else
  raise "Expected failure matching #{pattern}"
end

raise unless TelegramSources::BRIDGE.match?("bridge/telegram/ntg_driver.go")
raise if TelegramSources::BRIDGE.match?("bridge/video/codecfile/codecs.go")

Dir.mktmpdir("egk-telegram-archive-") do |root|
  files = TelegramSources::Collection.new(root)
  files.text("README.md", "Polski tekst. Źródła.\n")
  rejects(/Duplicate/) { files.text("Readme.md", "another entry") }
  %w[/root a//b ../outside sub/.. file. NUL.txt COM1 folder/prn].each do |unsafe|
    rejects(/Invalid source path/) { files.text(unsafe, "test") }
  end
  rejects(/Invalid text/) { files.text("bad", "\xff".b) }
  rejects(/private data/) { files.text("bad", "-----BEGIN PRIVATE KEY-----") }

  test_module = "module example.invalid/test\n"
  hash = Digest::SHA256.base64digest("#{Digest::SHA256.hexdigest(test_module)}  go.mod\n")
  sums = ["example.invalid/test v1.2.3/go.mod h1:#{hash}"]
  files.check_h1(sums, "example.invalid/test v1.2.3/go.mod", ["go.mod"]) { test_module }
  rejects(/checksum mismatch/) do
    files.check_h1(sums, "example.invalid/test v1.2.3/go.mod", ["go.mod"]) { "changed" }
  end

  source = File.join(root, "input.gz")
  File.binwrite(source, ("0" * (256 * 1024)) + "\x00\xff".b)
  pin = Digest::SHA256.file(source).hexdigest
  rejects(/SHA-256 mismatch/) { files.file("wrong", root, "input.gz", "0" * 64) }
  files.file("upstream/input.gz", root, "input.gz", pin)
  zip = File.join(root, "result.zip")
  files.write(zip)
  files.verify(zip)
  rejects(/Existing destination/) { files.write(zip) }

  File.binwrite(source, ("1" * (256 * 1024)) + "\x00\xff".b)
  copy = File.join(root, "changed.zip")
  rejects(/ZIP content mismatch/) { files.write(copy) }
  raise "Unexpected partial output" if File.exist?(copy)
  raise "Unexpected temporary file" unless Dir.children(root).sort == %w[input.gz result.zip]
  Zip::File.open(zip) { |archive| archive.get_output_stream("extra.txt") { |io| io.write("extra") } }
  rejects(/Unexpected ZIP entries/) { files.verify(zip) }
end
puts "Telegram source archive checks passed."

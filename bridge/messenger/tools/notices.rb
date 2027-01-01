# frozen_string_literal: true

require "open3"
require "set"

ROOT = File.expand_path("..", __dir__)
SESSION_VAULT = File.expand_path("../sessionvault", ROOT)
LICENSES = File.expand_path("../../src/licenses", ROOT)
GO = ENV.fetch("GOROOT", "").empty? ? "go" : File.join(ENV.fetch("GOROOT"), "bin", "go")

def read(path)
  data = File.read(path, mode: "r:bom|utf-8")
  abort "Invalid UTF-8 in #{path}" unless data.valid_encoding?
  data = data.gsub(/\r\n?/, "\n").gsub(/[ \t]+$/, "")
  data.lstrip.start_with?("GNU AFFERO GENERAL PUBLIC LICENSE") ? data.rstrip : data.strip
end

def normalise(text)
  text.gsub(/\s+/, " ").strip
end

def dependencies
  modules = {}
  format = "{{if .Module}}{{with .Module.Replace}}{{.Path}}|{{.Version}}|{{.Dir}}{{else}}" \
           "{{.Module.Path}}|{{.Module.Version}}|{{.Module.Dir}}{{end}}|{{.Dir}}|" \
           "{{range .GoFiles}}{{.}},{{end}}{{range .SFiles}}{{.}},{{end}}{{end}}"
  %w[windows/amd64 windows/arm64 darwin/arm64 linux/amd64 linux/arm64].each do |target|
    os, arch = target.split("/")
    env = { "GOOS" => os, "GOARCH" => arch, "CGO_ENABLED" => "0", "GOTOOLCHAIN" => "local",
            "GOWORK" => "off", "GOPROXY" => "off" }
    data, status = Open3.capture2(env, GO, "list", "-mod=readonly", "-deps", "-f", format, ".", chdir: ROOT)
    abort "go list failed for #{target}" unless status.success?
    data.force_encoding("UTF-8").each_line(chomp: true) do |line|
      next if line.empty?
      name, version, dir, package, sources = line.split("|")
      # Only this local replacement belongs to EGK. Keep its dependencies.
      next if File.expand_path(dir) == SESSION_VAULT
      if File.expand_path(dir) == ROOT
        next unless File.expand_path(package) == File.join(ROOT, "libhermes")
        dir = package
        name = "github.com/gklka/Hermes/LibHermes"
        version = "7b6ed3c227adf3c387a9bd73c2dafb3cb5e7aeb6"
      end
      mod = modules[name] ||= { name: name, version: version, dir: File.expand_path(dir), files: Set.new }
      abort "Different versions of #{name}" unless version == mod[:version] && File.expand_path(dir) == mod[:dir]
      sources.to_s.split(",").each { |file| mod[:files] << File.expand_path(file, package) }
    end
  end
  abort "No Messenger library" unless modules.key?("go.mau.fi/mautrix-meta")
  modules.sort.to_h
end

def notices(mod)
  root = mod.fetch(:dir)
  dirs = Set[root]
  mod.fetch(:files).each do |file|
    dir = File.dirname(file)
    until dirs.include?(dir)
      abort "Unexpected module path" unless dir.start_with?(root + "/")
      dirs << dir
      dir = File.dirname(dir)
    end
  end
  dirs.sort.flat_map do |dir|
    Dir.children(dir).sort.filter_map do |name|
      next unless name.match?(/\A(?:LICEN[CS]E|NOTICE|COPYING|CREDITS)(?:[.-](?:md|txt|exceptions|go-license|GO))?\z/i)
      path = File.join(dir, name)
      next unless File.file?(path)
      [path.delete_prefix(root + "/"), read(path)]
    end
  end
end

def copyrights(mod)
  mod.fetch(:files).flat_map do |file|
    head = File.binread(file, 4096).force_encoding("UTF-8").scrub
    head.lines.grep(%r{\A\s*(?://|/\*|\*)\s*Copyright\s}i).map do |line|
      line.sub(%r{\A\s*(?://|/\*|\*)\s*}, "").sub(%r{\s*\*/\s*\z}, "").strip
    end
  end.uniq.sort
end

old = read(File.join(LICENSES, "go-notices.txt"))
shared = normalise(old + " " + read(File.join(LICENSES, "go-third-party.txt")))
references = old.split(/^(?=\[\d+\]$)/).filter_map do |section|
  id = section[/\A\[\d+\]/]
  [id, normalise(section)] if id
end
sections = Hash.new { |hash, key| hash[key] = [] }
clauses = {}
modules = dependencies
modules.each do |name, mod|
  id = "#{name}@#{mod[:version].empty? ? "local" : mod[:version]}"
  if old.lines.any? { |s| s.strip == id }
    sections["Licencje i autorzy w go-notices.txt"].push(id)
    next
  end
  docs = notices(mod)
  if name == "github.com/beeper/poly1305"
    docs << ["Go BSD", "Kod Go na licencji BSD. Warunki w go-notices.txt, jak dla golang.org/x/crypto."]
  end
  abort "Missing licence for #{id}" if docs.empty?
  docs.each do |filename, text|
    label = filename == "LICENSE" ? id : "#{id} (#{filename})"
    if name == "github.com/gklka/Hermes/LibHermes"
      label += "\nhttps://github.com/gklka/Hermes/tree/#{mod[:version]}/LibHermes"
      label += "\nZmiany EGK z 15–31 grudnia 2026 r. obejmują obsługę baz w pamięci, ochronę zapisu, media, połączenia głosowe i adaptację Hermes 2.0.2."
      label += "\nObsługa SFrame dla głosu i obrazu na podstawie MessengerX, MN1356, AGPL-3.0. Zmodyfikowano 21 i 26 grudnia 2026 r."
      label += "\nhttps://github.com/MN1356/MessengerX/blob/7f216034389adbdd6f2f74a65cb48792b764dbac/backend/internal/client/call_sframe.go"
      label += "\nhttps://github.com/MN1356/MessengerX/blob/a88b931b576645f45dc1e9c61e24a1699d76bac3/backend/internal/client/call_sframe.go"
      label += "\nhttps://github.com/MN1356/MessengerX/blob/a88b931b576645f45dc1e9c61e24a1699d76bac3/backend/internal/client/webrtc_call.go"
    end
    if name == "github.com/klauspost/compress" && filename == "LICENSE"
      text = text.split(/^----+/).first.strip
    end
    case text
    when /\AMozilla Public License Version 2\.0/
      text = "Mozilla Public License, wersja 2.0. Pełny tekst w go-mpl-2.0.txt."
    when /\AApache License\s+Version 2\.0/
      text = "Apache License, wersja 2.0. Pełny tekst w bin/windows-x64/telegram/licenses/openssl.txt."
    when /\AGNU GENERAL PUBLIC LICENSE\s+Version 3/
      text = "GNU GPL, wersja 3. Pełny tekst w bin/windows-x64/telegram/licenses/gcc-runtime-gpl3.txt."
    end
    if filename.match?(/\A(?:LICENSE|Go BSD|AGPL)\z/) && !text.match?(/\ACopyright|\AMIT License|\AThe MIT/)
      extra = copyrights(mod).reject { |line| text.include?(line) || shared.include?(line) }
      label += "\n" + extra.join("\n") unless extra.empty?
    end
    header, sep, body = text.partition(/^(?:Permission is hereby granted|Redistribution and use in source and binary forms)/)
    if !sep.empty? && header.size < 512 && !body.include?("### Apache")
      label += "\n" + header.strip unless header.empty?
      text = sep + body
    end
    key = normalise(text)
    reference = references.find { |_, content| content.end_with?(key) } ||
                references.find { |_, content| content.include?(key) }
    if reference
      text = "Wspólne warunki w go-notices.txt, część #{reference.first}."
    end
    sections[clauses[key] ||= text].push(label)
  end
end

result = <<~TEXT
  Elten Global Communicator
  Biblioteki modułu Messengera dla Windows i Linuksa x64 i ARM64 oraz macOS ARM64

  Wykaz obejmuje zależności pięciu wariantów. Informacje o środowisku Go oraz
  wspólne klauzule znajdują się w plikach go-notices.txt i go-third-party.txt.
  Wyjątki licencyjne wymienione w LICENSE.exceptions dotyczą ich adresatów.
  Wykaz nie określa licencji pozostałych części EGK.
  Wersje źródeł bibliotek są określone w bridge/messenger/go.mod i go.sum.

TEXT
result += sections.map { |body, labels| labels.join("\n") + "\n\n" + body }.join("\n\n") + "\n"
abort "Missing AGPL" unless result.include?("GNU AFFERO GENERAL PUBLIC LICENSE")
File.binwrite(File.join(LICENSES, "messenger-notices.txt"), result.encode("UTF-8"))
puts "Messenger notices: #{modules.size} modules, #{result.bytesize} bytes"

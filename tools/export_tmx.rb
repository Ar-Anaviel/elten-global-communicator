# frozen_string_literal: true

require "cgi/escape"
require_relative "../src/lib/communicator/language"

# Export only EGK's own bilingual catalogue, never the active Elten profile.
# Preserve the grammatical context of identical English strings.
module EgkTranslationMemory
  module_function

  def export(io)
    io.puts '<?xml version="1.0" encoding="UTF-8"?>'
    io.puts '<tmx version="1.4">'
    io.puts '  <header creationtool="EGK" creationtoolversion="1" segtype="paragraph" ' \
            'o-tmf="EGK" adminlang="en-GB" srclang="en-GB" datatype="plaintext"/>'
    io.puts "  <body>"
    Communicator::Language::POLISH.each do |key, target|
      context, _, source = key.rpartition("\004")
      io.puts "    <tu>"
      io.puts "      <prop type=\"x-context\">#{CGI.escapeHTML(context)}</prop>" unless context.empty?
      io.puts "      <tuv xml:lang=\"en-GB\"><seg>#{CGI.escapeHTML(source)}</seg></tuv>"
      io.puts "      <tuv xml:lang=\"pl\"><seg>#{CGI.escapeHTML(target)}</seg></tuv>"
      io.puts "    </tu>"
    end
    io.puts "  </body>"
    io.puts "</tmx>"
  end
end

if $PROGRAM_NAME == __FILE__
  abort "Usage: ruby tools/export_tmx.rb OUTPUT.tmx" unless ARGV.length == 1
  File.open(ARGV.first, "wbx:UTF-8") { |file| EgkTranslationMemory.export(file) }
end

# frozen_string_literal: true

# Go refuses overlays within GOMODCACHE. Use local, immutable snapshots of
# exactly the two modules pinned by the WhatsApp bridge. The caller owns an
# empty temporary output directory and removes it after the Go command.
require "digest"
require "fileutils"
require "json"
require "pathname"

module VoiceOverlay
  CALLER = "github.com/purpshell/meowcaller"
  WA = "go.mau.fi/whatsmeow"
  VERSIONS = {
    CALLER => "v0.0.0-20260811012811-27a3c6b18657",
    WA => "v0.0.0-20261222190848-64f7de68a738"
  }.freeze
  SOURCES = File.expand_path("voice", __dir__)
  module_function

  # Match Go's dirhash.Hash1. Refuse a stale, incomplete or locally edited
  # source tree before running any code from it.
  def snapshot(name, source, copy, sums)
    version = VERSIONS.fetch(name)
    prefix = "#{name}@#{version}/"
    hash = Digest::SHA256.new
    files = Dir.glob("**/*", File::FNM_DOTMATCH, base: source).sort
    files.each do |file|
      path = File.join(source, file)
      raise "Invalid module path" if File.symlink?(path) || file.include?("\n")
      next if File.directory?(path)
      raise "Invalid module entry" unless File.file?(path)
      data = File.binread(path)
      hash.update("#{Digest::SHA256.hexdigest(data)}  #{prefix}#{file}\n")
      target = File.join(copy, file)
      FileUtils.mkdir_p(File.dirname(target))
      File.binwrite(target, data)
    end
    expected = "#{name} #{version} h1:#{hash.base64digest}"
    raise "Unexpected #{name} content, verify go.sum" unless sums.lines(chomp: true).include?(expected)
  end

  def edit(code, pattern, replacement = "")
    raise "Unexpected upstream source near #{pattern.inspect}" unless code.scan(pattern).size == 1
    code.sub!(pattern) { replacement }
  end

  def engine(code)
    edit(code, /^\t"reflect"\n/)
    edit(code, /^\t"unsafe"\n/)
    edit(code, %r{^// installCallAckHook injects.*?(?=^// ---- whatsmeow glue)}m)
    edit(code, %r{^// install wires.*?(?=^func \(e \*engine\) sendReaction)}m)
    edit(code, "\trawCallHookErr  error\n", "\trawCallHookErr  error\n\tvoiceGroupHook bool\n")
    edit(code, "\tacceptPending bool\n", "\tacceptPending bool\n\tvoiceAnswering, voiceAnswered, voiceRelaySent, voiceIncompatible, voiceClosing bool\n\tvoiceDevices []types.JID\n\tvoiceGroup types.JID\n\tvoiceOfferID string\n\tvoiceTargets []types.JID\n")
    edit(code, "\tm.from = peerLID\n", "\tm.from = peerLID\n\tm.voiceDevices = append([]types.JID(nil), devices...)\n")
    # A phone (device 0) may win over the relay's preliminary desktop
    # choice. Once accepted, late relay snapshots must not undo the choice.
    edit(code, "answeringPeer = preferQualifiedPeer(current.peerLID, ev.From)", "answeringPeer = ev.From.String()")
    edit(code, "if !rd.peerJID.IsEmpty() {", "if !rd.peerJID.IsEmpty() && !(m.direction == CallDirectionOutgoing && m.voiceAnswered) {")
    edit(code, "m.codec = selectAudioCodec(vs)", "m.codec = selectAudioCodec(vs)\n\tif m.codec != AudioCodecMlow || (vs.FrameMs != 0 && vs.FrameMs != 60) { m.voiceIncompatible = true }")
    edit(code, /\t\t\te\.c\.log\.Warn\(\).*Msg\("failed to rekey media to answering device"\)\n/, "\t\t\te.finishCall(ev.CallID, \"failed\")\n\t\t\treturn\n")
    edit(code, %r{^// answer accepts.*?(?=^// sendAccept sends)}m)
    edit(code, %r{^\tgroupSnapshot, isGroup, groupErr := signaling.ParseGroupInviteSnapshot\(ev.Data\).*?(?=^\t// A "call ended")}m)
    # Only the delayed, verified group path invokes onGroupOffer. Upstream
    # keeps a ringing entry on preaccept failure. Do not let Answer use it.
    edit(code, "\tm.group = true\n\tm.localVideo = isVideo", "\tm.group = true\n\tm.voiceGroup = ev.GroupJID\n\tm.localVideo = isVideo")
    edit(code, "\tif err = e.transmitCallNode(context.Background(), preaccept);",
      "\tctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)\n\tdefer cancel()\n\tif err = e.transmitCallNode(ctx, preaccept);")
    %w[build send].each do |action|
      line = %Q{Msg("#{action} group preaccept failed")\n}
      edit(code, line, line + "\t\te.finishCall(ev.CallID, \"failed\")\n")
    end
    edit(code, %r{^\tgroupUpdate, isGroup, groupErr := signaling.ParseInitialGroupCallAck\(ack\).*?(?=^\tr := findRelay\(ack\))}m,
      "\tif e.voiceGroupAck(ack) { return }\n")
    edit(code, "\tif m := e.calls[callID]; m != nil {\n\t\te.applyVoipSettingsCodec(m, ack, callID)",
      "\tif m := e.calls[callID]; m == nil || m.group {\n\t\te.mu.Unlock()\n\t\treturn\n\t} else {\n\t\te.applyVoipSettingsCodec(m, ack, callID)")
    edit(code, /^\t\tclear\(m.groupRawEpoch\)\n/, "\t\tclear(m.callKey)\n\t\tm.callKey = nil\n\t\tclear(m.groupRawEpoch)\n")
    edit(code, /(\tif err := cli\.DangerousInternals\(\)\.SendNode\(ctx, offer\); err != nil \{\n)/,
      "\tif err := cli.DangerousInternals().SendNode(ctx, offer); err != nil {\n\t\te.finishCall(callID, \"failed\")\n")
    edit(code, /^\tvar callKey \[32\]byte\n/, "\tvar callKey [32]byte\n\tdefer clear(callKey[:])\n")
    edit(code, "m.callKey = callKey[:]", "m.callKey = append([]byte(nil), callKey[:]...)")
    edit(code, "\tvar msg waE2E.Message\n", "\tdefer clear(pt)\n\tvar msg waE2E.Message\n")
    edit(code, "di := cli.DangerousInternals()\n\tenc, needIdentity", "defer clear(pt)\n\tdi := cli.DangerousInternals()\n\tenc, needIdentity")
    edit(code, "if len(key) == 0 {", "if len(key) != 32 {\n\t\tclear(key)")
    edit(code, %r{^\t\te.c.log.Warn\(\).*Msg\("preaccept failed"\)\n}, "\t\te.finishCall(ev.CallID, \"failed\")\n\t\treturn\n")
    # Keep the callee on the same relay it reports to the caller. See the
    # upstream interoperability report at https://github.com/purpshell/meowcaller/pull/74
    edit(code, "type relayEndpoint struct {\n", "type relayEndpoint struct {\n\tcrossRegion bool\n\tlatency uint32\n")
    edit(code, "\t\tep := relayEndpoint{\n", "\t\ttoken, cross := voiceTokenID(child)\n\t\tep := relayEndpoint{\n\t\t\tcrossRegion: cross,\n\t\t\tlatency: attrUint(child, \"c2r_rtt\"),\n")
    edit(code, 'tokenID:     attrUint(child, "token_id")', "tokenID:     token")
    edit(code, %r{^func \(e \*engine\) hangup\(c \*Call\) error \{.*?^\}\n}m,
      "func (e *engine) hangup(c *Call) error { return e.stopVoice(c, \"hangup\") }\n")
    # Diagnostics are disabled. Avoid creating immutable strings of keys even
    # if the upstream optional recorder would normally ignore the events.
    code.gsub!(/^\te\.c\.diag\.Emit\("keying",.*?^\t\}\)\n/m, "")
    raise "Unexpected voice hook" if code.match?(/call_key_hex|reflect\.|unsafe\.|installCallAckHook/)
    code
  end

  # RegisterVoiceHandlers handles scoped audio controls, not arbitrary
  # call links, video, room administration or adding users to a call.
  # Leave the generic raw adapter disabled for all of those paths.
  def group_dial(code)
    edit(code, %r{^\tif err := e\.requireRawCallAdapter\(\); err != nil \{\n\t\treturn nil, err\n\t\}\n(?=\tself := e\.c\.wa\.Store\.GetLID\(\)\n\tif self\.IsEmpty\(\))},
      "\tif e == nil || !e.voiceGroupHook || opts.VerifyGroup == nil || opts.Video || opts.GroupJID == \"\" || len(targets) < 2 || len(targets) > 31 {\n\t\treturn nil, errVoice\n\t}\n")
    edit(code, "\tparticipants, err := e.discoverGroupParticipants(ctx, append([]types.JID{self.ToNonAD()}, selected...))",
      "\tif len(selected) != len(targets) || groupJID.IsEmpty() || groupJID.String() != opts.GroupJID { return nil, errVoice }\n" \
      "\tparticipants, err := e.discoverGroupParticipants(ctx, append([]types.JID{self.ToNonAD()}, selected...))")
    edit(code, "\tnode.Attrs[\"id\"] = e.nextCallNodeID()\n\tcall := &Call{",
      "\tif ctx.Err() != nil || e.c.wa.Store.GetLID() != self || !opts.VerifyGroup() { return nil, errVoice }\n" \
      "\tofferID := e.nextCallNodeID()\n\tnode.Attrs[\"id\"] = offerID\n\tcall := &Call{")
    edit(code, "\tm.group = true\n\tm.localVideo = opts.Video",
      "\tm.group = true\n\tm.voiceOfferID, m.voiceGroup, m.voiceTargets = offerID, groupJID, selected\n\tm.localVideo = opts.Video")
  end

  # Meowcaller also builds an H.264 sender on audio-only calls and processes
  # unsolicited frames. Keep audio, app data and their reports, but never
  # allocate a video sender or send/assemble video in EGK.
  def audio_only(code)
    edit(code, /^\tvideoSelfSsrc, err := .*?(?=^\tappDataSelfSsrc, err := )/m)
    edit(code, /^\t\tStr\("video_ssrc",.*\n/)
    edit(code, '"video_ssrc": videoSelfSsrc, ')
    edit(code, %r{^\t// Video receive uses .*?(?=^\trekeyPeer := )}m)
    edit(code, /^\tvideoReceiveStates := .*\n/)
    edit(code, /^\tlastVideoPLI := .*\n/)
    edit(code, /^\tvar videoWirePacket, videoWireFrame uint64.*?(?=^\ttxAppDataPipe, err := )/m)
    edit(code, /^\t\tvsender\.active = m\.localVideo.*?(?=^\t\tm\.appDataTx = appSender)/m)
    edit(code, "\t\tvsender.mu.Lock()\n\t\tvsender.ch = nil\n\t\tvsender.mu.Unlock()\n")
    edit(code, "\t\t\tm.videoTx = nil\n")
    edit(code, "\tvar videoReception rtp.RtcpReceptionStatsSet\n")
    edit(code, "\t\tvideoReception.Retain(audioReceivers.ActiveVideoSSRCs())\n\t\tactiveParticipantIDs", "\t\tactiveParticipantIDs")
    edit(code, "\t\t\t\t\tvideoReception.Retain(audioReceivers.ActiveVideoSSRCs())\n")
    edit(code, /^\t\t\t\tvideoStats := .*?(?=^\t\t\t\tsent\+\+$)/m)
    edit(code, /^\t\t\t\t\t"video_packets": videoStats\.PacketsSent,\n/)
    edit(code, "vidIn, ")
    edit(code, "videoUnprotectFail, videoFrameIn, videoSinkMissing, ")
    edit(code, /^\t\t\tfor receiver, state := range videoReceiveStates .*?(?=^\t\t\tfor receiver := range appDataReceivers )/m)
    edit(code, /^\t\t\tkeyframe := rtp\.RtcpRequestsKeyframe.*?(?=^\t\t\tif reportSsrc, )/m)
    edit(code, /^\t\t\t\tvideoReception\.ObserveSenderReport.*\n/)
    edit(code, ', "requests_keyframe": keyframe')
    edit(code, %r{^\t\t// Demux H\.264 .*?(?=^\t\tif kind != mediaPayloadAudio )}m,
         "\t\tif kind == mediaPayloadVideo { continue }\n")
  end

  def media(code)
    audio_only(code)
    edit(code, "if m == nil || m.started {", "if m == nil || m.started || m.voiceIncompatible || (m.direction == CallDirectionIncoming && !m.voiceAnswered) {")
    edit(code, "\t\tdefer clear(callKey)\n", "\t\tdefer clear(callKey)\n\t\tdefer e.finishCall(callID, \"media_ended\")\n")
    # Recv does not accept a context. Release the channel on cancellation
    # even when there are no further packets to wake the receiver.
    edit(code, "\tvar relayRx atomic.Uint64\n")
    edit(code, "\tdefer ch.Close()\n",
      "\tvar relayRx atomic.Uint64\n\tdefer e.watchVoiceRelay(ctx, call, &relayRx, ch.Close)()\n")
    # A connection completing after cancellation must have somewhere to
    # release its resources. With an unbuffered channel exactly one branch
    # below owns the connection, even during a simultaneous timeout.
    edit(code, "done := make(chan result, 1)", "done := make(chan result)\n\tabandoned := make(chan struct{})\n\tdefer close(abandoned)")
    edit(code, "done <- result{ch, err}", "select {\n\t\tcase done <- result{ch, err}:\n\t\tcase <-abandoned:\n\t\t\tif ch != nil { ch.Close() }\n\t\t}")
    edit(code, "\t\t\treturn nil, nil, fmt.Errorf(\"relay connect: %w\", r.err)",
      "\t\t\tif r.ch != nil { r.ch.Close() }\n\t\t\treturn nil, nil, fmt.Errorf(\"relay connect: %w\", r.err)")
    edit(code, "\tlog.Info().Str(\"relay_name\", ep.relayName).Str(\"addr\", addr.String()).Msg(\"connecting media transport to relay\")",
      "\tif !publicVoiceRelay(addr) { return nil, nil, errVoice }")
    code
  end

  def generate(out, caller = nil, wa = nil)
    out = File.expand_path(out)
    raise "Use an empty folder for voice overlays" if File.exist?(out) && !Dir.empty?(out)
    mod_path = File.expand_path(ENV.fetch("EGK_VOICE_MOD", File.expand_path("../bridge/whatsapp/go.mod", __dir__)))
    root = Pathname.new(File.dirname(mod_path))
    # Go records replace paths verbatim in debug.BuildInfo, even with
    # -trimpath. Keep the output on the same volume under the source tree.
    workspace = root.parent.parent
    relative = Pathname.new(out).relative_path_from(workspace)
    raise "Use an output folder under the project" if relative.each_filename.first == ".."
    mod = File.binread(mod_path)
    sums = File.binread(mod_path.sub(/\.mod\z/, ".sum"))
    overlay = {}
    { CALLER => caller, WA => wa }.each do |name, source|
      version = VERSIONS.fetch(name)
      unless mod.lines.any? { |line| line.split.first(2) == [name, version] }
        raise "Review #{name} changes before updating voice overlay"
      end
      source ||= File.join(ENV.fetch("GOMODCACHE"), "#{name}@#{version}")
      copy = File.join(out, File.basename(name))
      snapshot(name, source, copy, sums)
      replacement = Pathname.new(copy).relative_path_from(root).to_s.tr("\\", "/")
      replacement = "./#{replacement}" unless replacement.start_with?("../")
      mod << "\nreplace #{name} => #{JSON.generate(replacement)}\n"
      files = name == WA ? %w[egk_ack] : %w[egk_voice egk_group]
      files.flat_map { |file| [file, "#{file}_test"] }.each do |base|
        overlay[File.join(copy, "#{base}.go")] = File.join(SOURCES, "#{base}.go")
      end
      next unless name == CALLER
      generated = %w[engine.go engine_group_api.go engine_media.go client.go livecall.go].map do |base|
        src = File.join(copy, base)
        code = File.binread(src).force_encoding("UTF-8")
        case base
        when "engine.go" then engine(code)
        when "engine_group_api.go" then group_dial(code)
        when "engine_media.go" then media(code)
        when "client.go"
          edit(code, "type GroupCallOptions struct {\n", "type GroupCallOptions struct {\n\tVerifyGroup func() bool\n")
          edit(code, %r{^// NewClient wraps.*?(?=^// Call places)}m)
          edit(code, "return c.eng.placeCall(ctx, target, opts)", "if opts.Video { return nil, errVoice }\n\treturn c.eng.placeCall(ctx, target, opts)")
        when "livecall.go"
          edit(code, "if c.phase == next {", "if c.phase == next || c.phase == CallPhaseEnded {")
        end
        overlay[src] = File.join(out, base)
        File.binwrite(overlay[src], code)
        overlay.fetch(src)
      end
      # Format only generated, regular files. Never pass a directory to gofmt.
      raise "Unexpected overlay output" unless generated.all? { |file| File.file?(file) && !File.symlink?(file) }
      system("gofmt", "-w", *generated, exception: true)
    end
    File.binwrite(File.join(out, "voice.mod"), mod)
    File.binwrite(File.join(out, "voice.sum"), sums)
    File.binwrite(File.join(out, "overlay.json"), JSON.pretty_generate("Replace" => overlay) + "\n")
  end
end

if __FILE__ == $PROGRAM_NAME
  abort "Usage: ruby tools/voice_overlay.rb DEST [MEOWCALLER [WHATSMEOW]]" unless ARGV.length.between?(1, 3)
  VoiceOverlay.generate(*ARGV)
end

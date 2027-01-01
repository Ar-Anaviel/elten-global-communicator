# frozen_string_literal: true

class MediaCacheTest < Minitest::Test
  include Communicator
  LocalStore = Data.define(:root) do
    def cache_path(name) = File.join(root, "cache", name)
    def data_path(name) = File.join(root, "data", name)
  end

  def setup
    @root = Dir.mktmpdir("egk-cache-test-")
    @host = LocalStore.new(@root)
    [@host.cache_path(""), @host.data_path("")].each { |dir| Dir.mkdir(dir, 0o700) }
    @token = EltenAPI::Tasks::CancellationToken.new
    @log = Diagnostics.new(Host.new)
    @options = MediaStorageSettings.settings(nil)
    @cache = store
    @chat = Chat.new(Account.new("whatsapp", "account-one", "Me"), "room", "Room", Time.at(1_730_000_000),
      0, nil, false, false, nil, false, nil, nil, nil, false, nil)
    @media = DownloadableMedia.new("photo", "Secret.jpg", 12, nil, 1)
    @message = Message.new("private-id", "Sender", "Caption", Time.at(1_730_000_000), false, @media,
      nil, false, nil, nil, nil, true, "abcdef")
    @downloads = 0
  end

  def teardown
    @log.close
    FileUtils.remove_entry(@root)
  end

  def store(profile = "a" * 32)
    MediaCache.new(@host, profile, @options, @log)
  end

  def message_info(chat, id, token)
    assert_equal @chat, chat
    assert_equal @message.id, id
    token.raise_if_cancelled!
    MessageInfo.new(@message, nil, [], [])
  end

  def obtain(cache = @cache, &before)
    cache.fetch(self, @chat, @message, @token, voice: !!@message.voice_seconds) do
      @downloads += 1
      before&.call
      @message.voice_seconds ? "private voice".b : DownloadedFile.new(@media.name, "sample bytes".b)
    end
  end

  def paths
    Dir[File.join(@root, "cache", "*", "*.media")]
  end

  def test_profile_account_conversation_service_and_content_boundaries
    obtain
    assert_equal "sample bytes", obtain(store).bytes
    assert_equal 1, @downloads
    obtain(store("b" * 32))
    @chat = @chat.with(account: @chat.account.with(id: "account-two"))
    obtain
    @chat = @chat.with(id: "next")
    obtain
    @chat = @chat.with(account: @chat.account.with(network: "messenger"))
    obtain
    @message = @message.with(text: "other caption")
    obtain
    assert_equal 6, @downloads
    assert_equal 6, paths.size
    assert @cache.clear("messenger")
    assert_equal 4, paths.size
    assert @cache.clear
    assert_equal 1, paths.size
    assert_equal 0, @cache.size
    assert_operator store("b" * 32).size, :>, 0
  end

  def test_encrypted_voice_and_metadata_are_not_reported
    @message = @message.with(attachment: MediaInfo.new("voice", nil, nil, 8, 1), voice_seconds: 8)
    obtain
    @message = @message.with(forward_revision: "new-session")
    assert_equal "private voice", obtain(store)
    assert_equal 1, @downloads
    bytes = File.binread(paths.fetch(0))
    ["private voice", "private-id", "Caption", "account-one"].each do |private_value|
      refute_includes bytes, private_value
      refute_includes @log.report, private_value
    end
    assert_includes @log.report, "point=media_reuse"
    assert_includes @log.report, "point=media_store"
    assert_includes @log.report, "cached=true"
  end

  def test_large_voice_cache_reopens_an_independent_authenticated_transfer
    size = Document::MAX_BYTES + 1
    @message = @message.with(attachment: DownloadableMedia.build("voice", nil, size, 8), voice_seconds: 8)
    first = AttachmentTransfer.new
    first.write { |out| out.write("private recording"); out.truncate(size) }
    first.finish(size)
    assert_same first, @cache.fetch(self, @chat, @message, @token, voice: true) { first }
    first.close
    copy = store.fetch(self, @chat, @message, @token, voice: true) { flunk "unexpected download" }
    assert_instance_of AttachmentTransfer, copy
    refute_equal first.id, copy.id
    assert_equal size, copy.bytesize
    assert_equal "private recording", copy.read { |input| input.read(17) }
    saved = paths.fetch(0)
    refute_includes File.binread(saved), "private recording"
    File.open(saved, "r+b") do |io|
      io.seek(-1, IO::SEEK_END)
      byte = io.getbyte
      io.seek(-1, IO::SEEK_END)
      io.putc(byte ^ 1)
    end
    assert_equal :unavailable, assert_raises(Failure) {
      @cache.fetch(self, @chat, @message, @token, voice: true) { raise Failure.new(:unavailable) }
    }.reason
    assert_empty paths
  ensure
    first&.close
    copy&.close
  end

  def test_retry_releases_only_the_finished_transfer_after_player_lock
    cleanup = TransferCleanup.new(@host.cache_path(""))
    active = AttachmentTransfer.new(cleanup: cleanup)
    active.write { |out| out.write("still open") }
    active.finish(10)
    transfer = AttachmentTransfer.new(cleanup: cleanup)
    transfer.write { |out| out.write("voice") }
    sound = transfer.finish(5).playback_path(".ogg")
    transfer.define_singleton_method(:remove_payload) { raise Errno::EBUSY }
    refute transfer.close
    assert File.file?(File.join(File.dirname(sound), "cancel"))
    assert cleanup.schedule?
    refute cleanup.schedule?
    cleanup.sweep
    refute Dir.exist?(File.dirname(sound))
    assert_equal "still open", active.read(&:read)
    assert active.close
    assert_empty Dir.children(@host.cache_path(""))
  ensure
    active&.close
    cleanup&.sweep
  end

  def test_recovery_after_restart_respects_replaced_files_and_foreign_markers
    cache = @host.cache_path("")
    cleanup = TransferCleanup.new(cache)
    transfer = AttachmentTransfer.new(cleanup: cleanup)
    transfer.write { |out| out.write("voice") }
    sound = transfer.finish(5).playback_path(".aac")
    # Simulate the OS releasing the old lock after a crash.
    transfer.instance_variable_get(:@lock).close
    retained = File.join(@root, "original")
    File.rename(sound, retained)
    File.binwrite(sound, "other")
    unrelated = File.join(cache, "egk-transfer-#{'f' * 32}.lock")
    File.binwrite(unrelated, "#{'f' * 32} unrelated")
    TransferCleanup.new(cache).sweep
    assert_equal "other", File.binread(sound)
    File.delete(sound)
    File.rename(retained, sound)
    TransferCleanup.new(cache).sweep
    refute Dir.exist?(File.dirname(sound))
    assert_equal "#{'f' * 32} unrelated", File.binread(unrelated)
    assert_equal [File.basename(unrelated)], Dir.children(cache)
  ensure
    File.delete(sound) if sound && File.file?(sound)
    Dir.rmdir(File.dirname(sound)) if sound && Dir.exist?(File.dirname(sound)) && Dir.empty?(File.dirname(sound))
  end

  def test_recovery_removes_interrupted_writes_but_preserves_unknown_files
    cache = @host.cache_path("")
    transfer = AttachmentTransfer.new(cleanup: TransferCleanup.new(cache))
    path = transfer.write { |out| out.write("partial"); out.path }
    transfer.instance_variable_get(:@lock).close
    extra = File.join(File.dirname(path), "unrelated")
    File.binwrite(extra, "retain")
    TransferCleanup.new(cache).sweep
    assert_equal "retain", File.binread(extra)
    File.delete(extra)
    TransferCleanup.new(cache).sweep
    refute Dir.exist?(File.dirname(path))
  ensure
    [extra, path].compact.each { |file| File.delete(file) if File.file?(file) }
    Dir.rmdir(File.dirname(path)) if path && Dir.exist?(File.dirname(path)) && Dir.empty?(File.dirname(path))
  end

  def test_recovery_registers_payloads_written_by_the_bridge_before_playback
    cache = @host.cache_path("")
    transfer = AttachmentTransfer.new(cleanup: TransferCleanup.new(cache))
    path = transfer.instance_variable_get(:@path)
    File.binwrite(path, "video")
    path = transfer.finish(5).playback_path(".mp4")
    assert_equal "movie.mp4", File.basename(path)
    TransferCleanup.new(cache).sweep
    assert_equal "video", File.binread(path)
    transfer.instance_variable_get(:@lock).close
    TransferCleanup.new(cache).sweep
    refute Dir.exist?(File.dirname(path))
    assert_empty Dir.children(cache)
  ensure
    File.delete(path) if path && File.file?(path)
    Dir.rmdir(File.dirname(path)) if path && Dir.exist?(File.dirname(path)) && Dir.empty?(File.dirname(path))
  end

  def test_delete_message_forgets_only_its_cached_media_on_this_account
    original = @chat
    obtain
    @chat = @chat.with(account: @chat.account.with(id: "another"))
    obtain
    @cache.forget_message(original, @message)
    assert_equal 1, paths.size
    obtain
    assert_equal 2, @downloads
    @chat = original
    obtain
    assert_equal 3, @downloads
    @message = @message.with(attachment: MediaInfo.new("voice", nil, nil, 8, 1), voice_seconds: 8)
    obtain
    @cache.forget_message(@chat, @message)
    assert_equal 1, paths.size
    obtain
    assert_equal 5, @downloads
  end

  def test_delete_edited_message_forgets_older_revisions_across_cache_instances
    obtain
    @message = @message.with(text: "Edited caption")
    obtain
    assert_equal 2, paths.size
    @message = @message.with(actions: MessageActionsState.new(false, true, false, nil, []), attachment: nil)
    assert store.forget_message(@chat, @message)
    assert_empty paths
  end

  def test_delete_by_id_removes_every_part_and_only_this_account_chat_and_profile
    @chat = @chat.with(account: @chat.account.with(network: "messenger"))
    original = @chat
    obtain(store("b" * 32))
    @chat = original.with(id: "other-room")
    obtain
    @chat = original.with(account: original.account.with(id: "another"))
    obtain
    @chat = original.with(account: original.account.with(network: "telegram"))
    obtain
    @chat = original
    others = paths.sort
    assert_equal 4, others.size
    album = MediaGroup.new(%w[a b].map { |token| MediaGroup::Part.new(@media, token * 32) }, 2)
    @message = @message.with(attachment: album)
    album.parts.each do |part|
      @cache.fetch(self, @chat, @message, @token, part: part) { DownloadedFile.new(@media.name, "sample bytes".b) }
    end
    assert_equal 6, paths.size
    assert store.forget_message_id(@chat, @message.id)
    assert_equal others, paths.sort
  end

  def test_delete_by_ids_preserves_another_message_and_the_same_ids_on_another_account
    original = @chat
    other = original.with(account: original.account.with(id: "account-two"))
    [original, other].each do |chat|
      @chat = chat
      %w[one two three].each do |id|
        @message = @message.with(id: id)
        obtain
      end
    end
    assert_equal 6, paths.size
    assert store.forget_message_ids(original, %w[one two one missing])
    assert_equal 4, paths.size
    @chat = other
    %w[one two three].each do |id|
      @message = @message.with(id: id)
      assert_equal "sample bytes", obtain.bytes
    end
    @chat = original
    @message = @message.with(id: "three")
    assert_equal "sample bytes", obtain.bytes
    assert_equal 6, @downloads
    %w[one two].each do |id|
      @message = @message.with(id: id)
      obtain
    end
    assert_equal 8, @downloads
  end

  def test_delete_during_download_invalidates_only_matching_publications
    original = @chat
    @message = @message.with(attachment: MediaInfo.new("voice", nil, nil, 8, 1), voice_seconds: 8)
    obtain do
      obtain(store) do
        @chat = original.with(id: "other")
        obtain { assert store.forget_message_id(original, @message.id) }
      end
    end
    assert_equal 1, paths.size
    obtain
    assert_equal 3, @downloads
    @chat = original
    obtain
    assert_equal 4, @downloads
    assert_equal 2, paths.size
  end

  def test_expiry_retires_legacy_versions_without_removing_current_or_unrelated_files
    obtain
    current = paths.first
    legacy = File.join(File.dirname(current), "whatsapp-" + "c" * 64 + ".media")
    other = File.join(File.dirname(current), "other-" + "c" * 64 + ".media")
    [legacy, other].each { |path| File.open(path, "wbx", 0o600) { |out| out.write("legacy") } }
    @cache.configure(@options.merge("limit_bytes" => File.size(current)))
    assert @cache.expire
    assert @cache.expire
    assert_equal [current, other].sort, paths.sort
  end

  def test_legacy_cleanup_only_runs_for_the_profile_being_maintained
    second = store("b" * 32)
    obtain
    first_path = paths.fetch(0)
    obtain(second)
    second_path = (paths - [first_path]).fetch(0)
    current = paths.sort
    first_legacy, second_legacy = [first_path, second_path].map do |path|
      %w[whatsapp messenger telegram].map do |network|
        file = File.join(File.dirname(path), network + "-" + "a" * 64 + ".media")
        File.open(file, "wbx", 0o600) { |out| out.write("legacy") }
        file
      end
    end
    saved = File.join(@root, File.basename(first_legacy.first))
    File.binwrite(saved, "saved separately")
    assert @cache.clear("messenger")
    assert_equal (current + first_legacy.values_at(0, 2) + second_legacy).sort, paths.sort
    assert @cache.expire
    assert_equal (current + second_legacy).sort, paths.sort
    assert_equal File.size(second_path), second.size
    assert_equal current, paths.sort
    assert_equal "saved separately", File.binread(saved)
    assert_equal "sample bytes", obtain(store).bytes
    assert_equal "sample bytes", obtain(second).bytes
    assert_equal 2, @downloads
  end

  def test_corrupt_content_is_replaced_without_returning_unverified_bytes
    obtain
    path = paths.fetch(0)
    data = File.binread(path)
    refute_includes data, "Secret.jpg"
    refute_includes data, "sample bytes"
    data.setbyte(-1, data.getbyte(-1) ^ 1)
    File.binwrite(path, data)
    assert_equal "sample bytes", obtain.bytes
    assert_equal "sample bytes", obtain.bytes
    assert_equal 2, @downloads
    assert_equal 1, paths.size
  end

  def test_missing_key_replaces_unreadable_copy_after_one_download
    obtain
    key = Dir[File.join(@root, "data", "*", "whatsapp.key")].fetch(0)
    File.delete(key)
    2.times { assert_equal "sample bytes", obtain(store).bytes }
    assert_equal 2, @downloads
    assert_equal 1, paths.size
  end

  def test_refused_verification_discards_copy_without_redownloading
    obtain
    def self.verify_download(*) = false
    assert_equal :unavailable, assert_raises(Failure) { obtain }.reason
    assert_equal 1, @downloads
    assert_empty paths
  end

  def test_lru_expiry_and_last_use
    cap = 2 * (MediaCacheFile::OVERHEAD + 12)
    @cache.configure(@options.merge("limit_bytes" => cap))
    obtain
    first = paths.first
    old = Time.now - 2 * 86_400
    File.utime(old, old, first)
    @message = @message.with(id: "second")
    obtain
    second = (paths - [first]).first
    File.utime(old + 30, old + 30, second)
    @message = @message.with(id: "private-id")
    obtain
    @message = @message.with(id: "third")
    obtain
    assert_equal cap, @cache.size
    assert File.file?(first)
    refute File.exist?(second)
    past = Time.now - 7 * 86_400
    File.utime(past, past, first)
    assert @cache.expire
    refute File.exist?(first)
    assert_equal 3, @downloads
    @cache.configure(@options.merge("limit_bytes" => 0))
    assert @cache.expire
    assert_equal 0, @cache.size
    2.times { assert_equal "sample bytes", obtain.bytes }
    assert_equal 5, @downloads
    assert_empty paths
  end

  def test_oversize_uses_the_service_normally_and_keeps_other_files
    obtain
    first = paths.first
    @cache.configure(@options.merge("limit_bytes" => 9))
    @message = @message.with(id: "different")
    assert_equal "sample bytes", obtain.bytes
    assert_equal [first], paths
    assert @cache.expire
    assert_empty paths
  end

  def test_clear_and_retire_invalidate_downloads_in_progress
    assert_equal "sample bytes", obtain { @cache.clear }.bytes
    assert_empty paths
    obtain { @cache.retire }
    assert_empty paths
  end

  def test_clear_removes_abandoned_writes_but_ignores_active_writes
    obtain
    dir = File.dirname(paths.first)
    active, abandoned = %w[a b].map { |char| File.join(dir, char * 32 + ".partial") }
    [active, abandoned].each { |path| File.open(path, "wbx", 0o600) { |out| out.write("partial") } }
    MediaCache::LOCK.synchronize { MediaCache::WRITING[active] = true }
    assert @cache.clear
    refute File.exist?(abandoned)
    assert File.exist?(active)
  ensure
    MediaCache::LOCK.synchronize { MediaCache::WRITING.delete(active) }
  end

  def test_cancelled_store_leaves_no_partial_file
    assert_raises(EltenAPI::Tasks::Cancelled) { obtain { @token.cancel } }
    assert_empty Dir[File.join(@root, "cache", "*", "*")]
  end

  def test_clear_ignores_unknown_files_and_rejects_replaced_files
    obtain
    path = paths.first
    foreign = File.join(File.dirname(path), "saved.jpg")
    File.binwrite(foreign, "preserve")
    assert @cache.clear
    assert_equal "preserve", File.binread(foreign)
    File.link(foreign, path)
    refute @cache.clear
    assert_equal "preserve", File.binread(foreign)
    assert_equal "sample bytes", obtain.bytes
    assert_equal 2, @downloads
  end
end

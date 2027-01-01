=begin Elten3AppInfo
{
  "id": "288980ab-d713-4e39-b8d4-4e912110b145",
  "name": "Elten Global Communicator",
  "version": "0.6.61",
  "build_id": 208,
  "EltenAPIVersion": "3.0.5",
  "sources_default_encoding": "UTF-8",
  "author": "Ar-Anaviel",
  "main_language": "en",
  "supported_languages": [
    "en",
    "pl"
  ],
  "main": "__app.rb",
  "main_class": "EltenGlobalCommunicator",
  "platforms": [
    "windows-x64",
    "osx-arm64",
    "windows-arm64",
    "linux-x64",
    "linux-arm64"
  ],
  "menu": {
    "main": "Elten Global Communicator"
  },
  "description": "EGK is an unofficial Telegram client using TDLib. It also supports WhatsApp via whatsmeow and, experimentally, Messenger via Messagix. Available for Windows and Linux on x64 or ARM64 and macOS 26 or later on Apple silicon. Linux requires glibc 2.34 or later, secret-tool and a Secret Service provider. Calls are audio only. Beeper Desktop is optional. The installed application includes integration sources and instructions in licenses/egk-bridges.zip. Additional materials for Telegram calls are available in Developer settings.",
  "localized_descriptions": {
    "pl": "EGK to nieoficjalny klient korzystający z Telegram API przez TDLib. Obsługuje też WhatsApp przez whatsmeow i eksperymentalnie Messenger przez Messagix. Windows i Linux x64 lub ARM64 oraz macOS 26 lub nowszy na Apple Silicon. W Linuksie wymagane są glibc 2.34 lub nowsza, secret-tool i usługa Secret Service. EGK obsługuje wyłącznie rozmowy głosowe. Beeper Desktop jest opcjonalny. Źródła modułów i instrukcje znajdziesz po instalacji w pliku licenses/egk-bridges.zip w katalogu programu. Dodatkowe materiały do rozmów Telegrama można pobrać w Ustawieniach dla programistów."
  }
}
=end Elten3AppInfo

require_relative "lib/communicator/language"
require_relative "lib/communicator/inbox"
require_relative "lib/communicator/message_limits"
require_relative "lib/communicator/storage_checks"
require_relative "lib/communicator/session_files"
require_relative "lib/communicator/hidden_chats"
require_relative "lib/communicator/chat_lists"
require_relative "lib/communicator/media_info"
require_relative "lib/communicator/reactions"
require_relative "lib/communicator/notification_preferences"
require_relative "lib/communicator/message_notices"
require_relative "lib/communicator/message_times"
require_relative "lib/communicator/spoken_duration"
require_relative "lib/communicator/document"
require_relative "lib/communicator/attachment_transfer"
require_relative "lib/communicator/media_cache_file"
require_relative "lib/communicator/media_cache"
require_relative "lib/communicator/media_album"
require_relative "lib/communicator/document_picker"
require_relative "lib/communicator/attachment_list"
require_relative "lib/communicator/technical_log"
require_relative "lib/communicator/diagnostic_trace"
require_relative "lib/communicator/diagnostic_session"
require_relative "lib/communicator/diagnostics"
require_relative "lib/communicator/diagnostic_task"
require_relative "lib/communicator/diagnostic_worker"
require_relative "lib/communicator/source_materials"
require_relative "lib/communicator/telegram_voice_library"
require_relative "lib/communicator/developer_settings"
require_relative "lib/communicator/secret_input"
require_relative "lib/communicator/beeper_actions"
require_relative "lib/communicator/beeper"
require_relative "lib/communicator/oauth_callback"
require_relative "lib/communicator/oauth"
require_relative "lib/communicator/telegram_credentials"
require_relative "lib/communicator/telegram_authorization"
require_relative "lib/communicator/whatsapp_build"
require_relative "lib/communicator/whisper_build"
require_relative "lib/communicator/faster_whisper"
require_relative "lib/communicator/whisper_models"
require_relative "lib/communicator/whisper"
require_relative "lib/communicator/bridge_runtime"
require_relative "lib/communicator/voice_channel"
require_relative "lib/communicator/whatsapp_pipe"
require_relative "lib/communicator/bridge_messages"
require_relative "lib/communicator/telegram_build"
require_relative "lib/communicator/telegram_calls"
require_relative "lib/communicator/telegram_api"
require_relative "lib/communicator/telegram_voice"
require_relative "lib/communicator/telegram_contacts"
require_relative "lib/communicator/telegram_actions"
require_relative "lib/communicator/telegram_uploads"
require_relative "lib/communicator/telegram_albums"
require_relative "lib/communicator/telegram"
require_relative "lib/communicator/telegram_login"
require_relative "lib/communicator/messenger_build"
require_relative "lib/communicator/messenger_probe"
require_relative "lib/communicator/messenger"
require_relative "lib/communicator/messenger_connection"
require_relative "lib/communicator/voice_fetch"
require_relative "lib/communicator/whatsapp_groups"
require_relative "lib/communicator/whatsapp"
require_relative "lib/communicator/connections"
require_relative "lib/communicator/whatsapp_login"
require_relative "lib/communicator/message_reads"
require_relative "lib/communicator/live_history"
require_relative "lib/communicator/new_conversation"
require_relative "lib/communicator/connection_routes"
require_relative "lib/communicator/connection_problems"
require_relative "lib/communicator/resume_signals"
require_relative "lib/communicator/session_resume"
require_relative "lib/communicator/calls"
require_relative "lib/communicator/call_timeline"
require_relative "lib/communicator/call_audio"
require_relative "lib/communicator/call_preferences"
require_relative "lib/communicator/call_input"
require_relative "lib/communicator/voice_stream"
require_relative "lib/communicator/telegram_pcm"
require_relative "lib/communicator/live_calls"
require_relative "lib/communicator/forwarding"
require_relative "lib/communicator/message_deletion"
require_relative "lib/communicator/interrupted_drafts"
require_relative "lib/communicator/schedule_store"
require_relative "lib/communicator/scheduled_messages"
require_relative "lib/communicator/hub"
require_relative "lib/communicator/form_choices"
require_relative "lib/communicator/diagnostic_report"
require_relative "lib/communicator/inbox_view"
require_relative "lib/communicator/inbox_widget"
require_relative "lib/communicator/release_history"
require_relative "lib/communicator/audio_devices"
require_relative "lib/communicator/composer_edits"
require_relative "lib/communicator/composer"
require_relative "lib/communicator/sound_file"
require_relative "lib/communicator/sounds"
require_relative "lib/communicator/new_conversation_view"
require_relative "lib/communicator/schedule_view"
require_relative "lib/communicator/whatsapp_group_view"
require_relative "lib/communicator/media_storage_settings"
require_relative "lib/communicator/module_settings"
require_relative "lib/communicator/about"
require_relative "lib/communicator/inbox_tools"
require_relative "lib/communicator/hidden_chats_view"
require_relative "lib/communicator/connection_status"
require_relative "lib/communicator/call_view"
require_relative "lib/communicator/connection_recovery"
require_relative "lib/communicator/view"
require_relative "lib/communicator/messenger_verification"
require_relative "lib/communicator/messenger_login"
require_relative "lib/communicator/message_links"
require_relative "lib/communicator/thread_actions"
require_relative "lib/communicator/live_call_view"
require_relative "lib/communicator/message_actions"
require_relative "lib/communicator/voice_player"
require_relative "lib/communicator/voice_recording"
require_relative "lib/communicator/thread_media"
require_relative "lib/communicator/thread_attachments"
require_relative "lib/communicator/thread_video"
require_relative "lib/communicator/telegram_upload_metadata"
require_relative "lib/communicator/thread_transcription"
require_relative "lib/communicator/thread_batch"
require_relative "lib/communicator/thread_extras"
require_relative "lib/communicator/thread_forwarding"
require_relative "lib/communicator/thread_selection"
require_relative "lib/communicator/thread_read_timer"
require_relative "lib/communicator/thread_view"

class EltenGlobalCommunicator < Program
  class << self
    attr_reader :hub, :registration

    def activate
      @hub = Communicator::Hub.new(self)
      widget = Communicator::InboxWidget.new(Communicator::View.new(self), self)
      @registration = extension("conversations") do |ext|
        widget.register(ext)
      end
    end

    def open_inbox(key, trigger)
      open(key, inbox_trigger: trigger)
    end

    def open(key, inbox_trigger: nil)
      scene = new
      scene.intent = key
      scene.inbox_trigger = inbox_trigger
      insert_scene(scene, true)
    end
  end

  attr_accessor :intent, :inbox_trigger

  def program_main
    self.class.hub.diagnostics.guard(:program) do
      result = Communicator::View.new(self.class).run(@intent, inbox_trigger: @inbox_trigger)
      # A single widget command returns to Elten just like a notification.
      return finalize(result, reason: :notification) if @intent && ![:home, :inbox].include?(@intent)
      result
    end
  end

  def notification_action(action, notification)
    self.class.hub.diagnostics.guard(:notification) do
      context = nil
      target = self.class.hub.notification_target(action, notification) { |clicked| context = clicked }
      Communicator::View.new(self.class).run(target, notification: context) if target
    end
  end
end

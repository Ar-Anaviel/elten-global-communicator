module Communicator
  class About
    include FormChoices

    def initialize(host)
      @host = host
    end

    def call_licences
      target = Communicator.binary_target
      return [] unless TelegramBuild::BY_TARGET.key?(target)
      notes = [(Language.text("NTgCalls 3.0.7 is available under the LGPLv3. You can find ntgcalls.txt and ntgcalls-notices.txt in bin/%{target}/telegram/licenses/. The full text of the GPL is in licenses/gpl3.txt.") % { target: target }) +
        "\r\nhttps://github.com/pytgcalls/ntgcalls/tree/v3.0.7"]
      notes << Language.text("In Developer settings, you can save the module source code and build instructions from the installer and download additional resources for Telegram calls.")
      if TelegramVoiceLibrary.optional?(target)
        notes << Language.text("Select “Telegram voice call library” in Telegram settings to download NTgCalls from GitHub. EGK verifies the downloaded archive and library before use. You can exchange text and voice messages without this library.")
      elsif TelegramBuild.modified_library?(target)
        notes << Language.text("EGK uses a modified version of the NTgCalls library with FFmpeg under the GNU LGPL. You may modify the library and examine how your changes work. The signed version verifies file checksums. For instructions on building the library yourself, see bridge/telegram/BUILDING.md in licenses/egk-bridges.zip.")
      end
      notes
    end

    def run
      pages = sections
      index = 0
      loop do
        selected = choose_index(pages.keys, header: Language.text("About Elten Global Communicator %{version}") %
          { version: @host.version }, start_index: index)
        break if selected < 0
        index = selected
        title = pages.keys[index]
        display_text(pages.fetch(title).join("\r\n\r\n"), header: title)
      end
    end

    def sections
      keys = Communicator.shortcut_keys
      {
        Language.text("Description and author") => [
          Language.text("Elten Global Communicator, test version %{version}. Written by %{author}.") %
            { version: @host.version, author: @host.author },
          Language.text("The app brings your Telegram, WhatsApp and Messenger conversations together in one inbox. Each conversation stays with its original account and messaging service. Elten messages have a separate inbox."),
          Language.text("EGK connects directly to WhatsApp through whatsmeow. EGK is an unofficial Telegram client that uses the Telegram API through TDLib. Both services also support Beeper Desktop. For Messenger, you can use the experimental direct connection through Messagix or connect through Beeper Desktop. On a Mac, Elten requires Apple silicon and macOS 26 or later."),
          Language.text("In the message list, Enter reads the full message and may send a read receipt immediately. EGK may also send a receipt more than three seconds after you select a message, even if you press Tab to start typing a reply. %{modifier}+W marks messages up to and including the selected message as read. In the conversation list, it marks the entire conversation as read. Choose “Reply” from the context menu to select the message you are replying to. Your text stays in the same field. After the Send button, you will find “Remove quoted message”. Your draft contains only your own text.") % keys,
          Language.text("Press %{modifier}+N to start a conversation. Choose a messaging service, then select a person or an existing group. WhatsApp requires a phone number. Telegram searches your contacts, and Messenger searches for people by name. In Beeper Desktop, choose an account and a contact. Check the recipient in the confirmation dialogue before sending your first message.") % keys,
          Language.text("When connected directly to Messenger, open “Conversation information” to check whether the conversation is end-to-end encrypted. You can also check this when selecting a group. EGK cannot create new groups."),
          Language.text("In the inbox, %{modifier}+F searches by conversation name, last sender, account or messaging service. In a conversation, it searches the messages already loaded, their senders and any available file names. You can also use the menu to jump to the first unread or most recent message and return to your previous position.") % keys,
          Language.text("Items pinned in Elten stay pinned for the current session. If the pin status is available from WhatsApp or Telegram, a separate command lets you change it on your account. Use the message field menu to insert emoji. When connected directly, you can use the message menu to copy available text, edit your own messages and change reactions. In Beeper, editing and reactions require confirmation that the conversation supports them. Availability depends on your permissions on the service."),
          Language.text("The conversation list gives the name of the last sender if known. The inbox and the open conversation refresh automatically. Press %{modifier}+R to refresh them manually. Message information includes any receipts the service provides. Muting a conversation in Beeper may not mute it on all your devices.") % keys,
          Language.text("You can bookmark messages for the current session. Use the inbox menu to filter conversations by drafts or bookmarks. Moving text to another conversation creates a draft or adds to an existing one. You decide when to send it."),
          Language.text("In a conversation, use “Find by…” to search the loaded messages by date or sender name, or to find links, voice messages or attachments. In the inbox menu, you can select several conversations, pin them or add them to Favourites and your own lists. My lists and Favourites are available in Elten until the end of the session. You can choose a separate group notification sound in the settings for each service."),
          Language.text("“Conversation information” shows details of the conversation, its status and the time of the last message. In direct WhatsApp chats, starting playback of a received voice message sends a separate playback receipt if read receipts are enabled. You can enable typing and voice recording indicators in WhatsApp settings. They are off by default and do not include text or audio."),
          Language.text("When connected directly to WhatsApp, Telegram or Messenger, press Enter on a voice message to open the player. Press Space to play or pause a voice message, an audio file or the soundtrack of a video. You can only save a video sent as a document. Press Enter on a message with a video or document to open its contents. Press Tab to reach the attachment list, then Enter on an attachment to see the actions available for that file type."),
          Language.text("In “Media storage” settings, you can choose how long to keep local copies of voice messages and attachments and how much space they can use. When downloading a file from older WhatsApp history, EGK may ask your phone for a copy of the message. Telegram may create a temporary file and receive confirmation that you have listened to a voice message."),
          Language.text("When connected directly to WhatsApp, Messenger or Telegram, you will find “Voice message” after the text field. Use the Elten recorder to record a voice message or select a file. All three messaging services receive the selected file as an audio track. Press %{modifier}+Shift+R to start recording immediately. Select “Done” or press Escape to return to the conversation. Press Tab to reach “Send”. After sending the recording, you will return to your text.") % Communicator.shortcut_keys,
          Language.text("Choose “Audio devices” in Settings. The selected speakers or headphones are used to play voice messages, preview recordings and make voice calls in WhatsApp, Messenger and Telegram. Changing the microphone affects all of Elten."),
          Language.text("When connected directly to WhatsApp, Telegram or Messenger, press Tab to move from “Voice message” or “Send” to “Attach”. Select “Photo” for JPEG or PNG, “Video” for MP4 or “Document/Poll” to add one or more documents or a poll. If you cannot create a poll, select “Documents”. Telegram requires video encoded in H.264."),
          Language.text("In the “Ready to send” list, choose “Add a new file” or press %{modifier}+N on any item. In Elten's file tree, press Space to preview an audio file or listen to the soundtrack of a video. Enter adds one file. Escape closes the tree without adding anything. Repeat the selection for each additional file. Multiple photos or videos are sent as a single album. Documents are sent separately.") % keys,
          Language.text("Press Tab in the list to reach the optional “Caption or message text” field. The caption is sent once with the album or the first document. In an encrypted Messenger conversation, this field is available for photos and videos. Your draft and quotation stay in the conversation window."),
          Language.text("The recipient may be able to view the photo or video directly in their messaging app. In EGK, photos appear in the attachment list. Before confirming, check the file type, name and recipient. The file may contain personal information, including location data. The size limit depends on the messaging service. Large files require free space in the temporary folder."),
          Language.text("In the message list, press %{modifier}+C to copy the message text or attachment caption if the messaging service allows it.") % keys,
          Language.text("The time at the end of each message is the time it was sent. In the list, press %{modifier}+I or choose “Message information” to check the delivery and read times, if available.") % keys,
          Language.text("In the inbox and the widget, press Enter or Right Arrow to open the selected conversation."),
          Communicator.hide_chat_help,
          Communicator.composer_shortcuts,
          Language.text("Press %{modifier}+E to edit your own text if the messaging service allows it. Escape cancels editing. Your draft reply stays in the message field.") % keys,
          Language.text("Press %{modifier}+K to open the reactions available in this conversation. Press %{modifier}+Shift+K to see who reacted. You can remove your reaction using the context menu. If the service does not provide all the names, EGK gives the available reaction counts.") % keys,
          Language.text("In General settings, select “Notification content for all messaging services”. Private mode announces the service and event type. It also hides the names of people who react or call."),
          Language.text("Press Tab to reach Elten's media button. You can also press Tab to reach the “Links” list for ordinary web addresses. Use the arrow keys to select an address and press Enter to open it in your browser. The menu for a message containing a video also offers “Play on YouTube”."),
          Language.text("When you browse a conversation, Elten add-ons that detect media may receive the full text of the selected message, including private links. For Telegram and Beeper Desktop, EGK checks whether copying is allowed first."),
          Language.text("In the settings for each direct connection, you can choose a ringtone and whether the call window opens in the foreground. Elten's “Do not disturb” mode applies only to this device. Muted notifications remain in the notifications window until they expire or are withdrawn."),
          Language.text("Open “Calls” to check who called during this session and how long each call lasted. You can silence the ringtone in Elten, answer or decline a supported call and call back."),
          Language.text("Selecting “Call” starts a call immediately. In a standard WhatsApp group of 3 to 32 people, you can call the whole group. To join, press Enter or Right Arrow on an active invitation. During the call, press %{modifier}+M on the group name to mute incoming audio or %{modifier}+Shift+M to mute your microphone.") % keys,
          Language.text("Experimental Messenger calls let you accept an invitation or call an entire encrypted group of 3 to 8 people. EGK requires a confirmed list of members and ends the call if the membership changes."),
          Language.text("EGK supports voice calls only. The call history also includes video calls from other devices."),
          Language.text("In Telegram, you can join active voice chats in supported groups and channels. An administrator with the appropriate permissions can start a chat. These chats do not use end-to-end encryption. End-to-end encrypted conferences are marked separately and cannot be joined."),
          Language.text("As a listener, you can request to speak if Telegram offers this option. Once a moderator gives you permission, unmute your microphone. If there are many listeners, you may need to choose to join as a speaker first."),
          Language.text("Telegram calls are experimental. They run natively on Windows ARM64. Press %{modifier}+Shift+M to mute your microphone and %{modifier}+U to adjust the volume. End the call in Elten.") % keys
        ],
        Language.text("Responsibility and privacy") => [
          Communicator.use_at_own_risk,
          Language.text("EGK connects to WhatsApp and Messenger through unofficial libraries.") + " " + Communicator.meta_warning,
          Language.text("For direct connections, EGK resumes saved WhatsApp and Messenger sessions by default at start-up and after a loss of connectivity. Conversations and notifications may appear without further confirmation. You can turn this off separately in each module's settings."),
          Language.text("Check the recipient before sending. If in doubt, check the conversation history in the messaging app before trying again."),
          Language.text("Enter the WhatsApp pairing code only in WhatsApp on your own phone. Do not share the code with anyone. Once pairing is confirmed, EGK stores encrypted keys, device and conversation identifiers and phone number associations locally. Windows uses DPAPI to protect this information. Other applications running under the same Windows account can decrypt them. On macOS, the system keychain stores the encryption key. A separate encrypted file holds the conversation list and up to 40 recent messages per conversation. For ordinary WhatsApp attachments, EGK may store the download path, file key and checksums in the encrypted history. It omits the files themselves, view-once messages and disappearing messages. After losing your connection, you can resume a saved session without a new code. Your phone may show the name “Elten Global Communicator” or “What's Meow”. Unlinking the device after signing out successfully deletes the keys and local history."),
          Language.text("On Linux, WhatsApp and Messenger use the system password store through secret-tool and Secret Service. Applications with access to the unlocked store may gain access to session keys. Encrypted session files remain in EGK's data folder."),
          Communicator.telegram_access_notice + " " + Language.text("After a crash, check your active Telegram sessions on your phone."),
          Language.text("For Messenger, EGK protects your session, keys and local history using DPAPI or the Mac keychain. Enter the code and backup PIN only when prompted for each one. Once disconnected, you can delete the saved data in Messenger settings. Also check the active devices on your Facebook account."),
          Communicator.beeper_limits,
          Language.text("Authorising Beeper may grant access to all connected accounts. The add-on retrieves the account list and displays conversations only from selected services it identifies as connected locally. Hiding the module does not revoke authorisation."),
          Language.text("The add-on keeps the Beeper token, conversations retrieved through Beeper and drafts in memory only. It saves settings and copies of files selected as notification sounds. Two local technical logs of 2 MB each contain timings, operation codes and call stacks. They exclude conversation content and sign-in details. The logs are not sent automatically."),
          Language.text("Closing the window keeps the connection active in the background. To disconnect, open Settings, select “Connections” and choose the option to disconnect the relevant messaging service. You can revoke the app's access in Beeper Desktop."),
          Language.text("Selecting “Call” starts a call immediately using your chosen microphone settings. EGK asks for permission when you answer a call.")
        ],
        Language.text("Libraries and services") => [
          Language.text("Transcription is available when connected directly to WhatsApp or Messenger. It is currently suspended for Telegram. Enter and Space still play voice messages."),
          Language.text("Local transcription uses whisper.cpp or your chosen Python installation with faster-whisper. The model is downloaded from Hugging Face after you confirm. The recording and transcript may be stored in temporary files during processing. On Windows x64, we include whisper.cpp under the MIT licence described in licenses/whisper.txt."),
          Language.text("The application uses Elten API %{api} and the Ruby %{ruby} runtime provided by Elten.") %
            { api: @host.elten_api_version, ruby: RUBY_VERSION },
          Language.text("Net::HTTP handles local requests to Beeper Desktop. URI prepares addresses, JSON reads and writes data, and Time processes message dates."),
          Language.text("When you sign in through a browser, SecureRandom generates single-use values, Digest calculates the SHA-256 hash for PKCE and Socket receives the response on a local port on your computer."),
          Language.text("EGK runs the bundled WhatsApp module in a separate process. It uses the whatsmeow library and an in-memory SQLite database. EGK verifies the helper's checksum before starting it."),
          Language.text("The installer includes the Telegram module and TDLib version %{version} for your operating system. EGK verifies the file checksums before starting the module. Beeper Desktop is a separate application.") % { version: TelegramBuild.version }
        ],
        Language.text("Licences") => [
          Language.text("Elten Global Communicator is free software under the GNU General Public License, version 3 (GPL-3.0-only). See licenses/gpl3.txt. The Ruby source is in the .eltenapp file. The build scripts and instructions are in licenses/egk-source.zip. The Go modules are in licenses/egk-bridges.zip. The WhatsApp and Telegram modules use GPL 3.0 and the Messenger module uses AGPL 3.0."),
          Language.text("Dawid Pieper makes Elten available under version 3 of the GNU General Public License."),
          Language.text("Ruby is available under the Ruby licence or the BSD 2-Clause licence. Socket is part of the Ruby runtime. The project metadata for net-http, uri, time, digest and securerandom list the Ruby and BSD 2-Clause licences. The json project lists the Ruby licence."),
          Language.text("The whatsmeow library is licensed under MPL 2.0. The module also uses libsignal under GPL 3.0 and modernc.org/sqlite under the BSD licence. Version information is available in the project source code."),
          Language.text("The Messenger module includes the Messagix library from mautrix-meta and a modified version of LibHermes under GNU AGPL 3.0. For details of the libraries, see licenses/messenger-notices.txt."),
          Language.text("TDLib is available under the Boost Software License 1.0. On macOS and Linux, we use the purego library under Apache 2.0. The Windows ARM64 build comes from MSYS2. See licenses/go-notices.txt for details of all versions."),
          *call_licences,
          Language.text("Beeper and each messaging service have their own terms of use. You can find the documentation addresses in “Documentation and terms of service”.")
        ],
        Language.text("Documentation and terms of service") => [
          Language.text("Elten and its licence") + "\r\nhttps://github.com/dawidpieper/elten3",
          Language.text("Ruby licence terms") + "\r\nhttps://www.ruby-lang.org/en/about/license.txt\r\nhttps://github.com/ruby/ruby/blob/master/BSDL",
          Language.text("Ruby libraries") + "\r\n" + %w[net-http uri json time digest securerandom].map { |name| "https://rubygems.org/gems/#{name}" }.join("\r\n"),
          Language.text("WhatsApp module") + "\r\nhttps://github.com/tulir/whatsmeow\r\nhttps://pkg.go.dev/go.mau.fi/libsignal\r\nhttps://pkg.go.dev/modernc.org/sqlite",
          Language.text("Telegram and TDLib") + "\r\nhttps://core.telegram.org/tdlib\r\nhttps://core.telegram.org/api/terms\r\nhttps://my.telegram.org",
          Language.text("TDLib build for macOS") + "\r\nhttps://github.com/AlexXanderGrib/prebuilt-tdlib/releases/tag/0.1.8.73-61f2c63\r\nhttps://github.com/ebitengine/purego",
          Language.text("Beeper Desktop local API") + "\r\nhttps://developers.beeper.com/desktop-api/",
          Language.text("Beeper terms of use and privacy") + "\r\nhttps://www.beeper.com/terms\r\nhttps://www.beeper.com/privacy"
        ]
      }
    end
  end
end

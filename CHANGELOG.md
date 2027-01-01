# Elten Global Communicator change log

Version 0.6.58 is the first public beta. It includes the changes developed in local builds 0.6.48 to 0.6.57 since the last closed beta, 0.6.47.

Keyboard shortcuts use Ctrl on Windows and Linux and Command on macOS where the platform modifier applies.

## 0.6.61

### New features

- Schedule a text message for a specific date and time. EGK keeps the schedule on this computer. Elten must be running and the original account must be connected. If the time is missed by more than two minutes, reschedule the message manually.
- In private conversations connected directly to WhatsApp or Telegram, you can schedule a message or a one-off notification for when the contact is online. This depends on the contact’s privacy settings.
- In WhatsApp you can create and rename groups, manage members and administrators, mention a participant and leave a group. You can also enable notifications for verified mentions in muted groups.
- WhatsApp now distinguishes recording a voice message from typing. When read receipts are enabled, EGK sends a playback receipt when a received voice message starts playing.
- Experimental support for joining an ongoing WhatsApp group voice call when WhatsApp confirms that you can join. This action does not ring the group again.

### Changes

- WhatsApp now saves up to 200 recent messages per conversation between sessions, subject to the existing total storage limit.
- Removed EGK’s 6 MiB limit on voice messages and imported audio, and its 15-minute limit on recording, importing and transcribing audio. Larger files use temporary storage. The messaging service’s own limits still apply.
- The diagnostic log now records more reasons for skipping notifications and scheduled actions without including message text or contact details.

### Bug fixes

- In encrypted Messenger chats, marking a conversation as read now works when the last message and the activity time differ within the same second. EGK keeps later messages unread and reports why a read receipt could not be sent.

## 0.6.60

This public beta includes the changes in local build 0.6.59 below.

### Bug fixes

- EGK now recognises a delayed read confirmation from WhatsApp even after both synchronisation attempts. A conversation could previously remain in the unread widget.
- When WhatsApp supplies the order of messages sent in the same second, EGK now corrects their order in previously saved history as well.
- Enter now works immediately after you load the last page of earlier messages from the context menu, in either message order.

## 0.6.59 (local build)

### Changes

- You can now enter an international phone number with 00 instead of + when signing in to Telegram, pairing WhatsApp or starting a WhatsApp conversation.
- Conversations now show the newest messages first by default, as in Elten. EGK keeps your saved message order. You can change it in General settings.
- In the message list, Ctrl+W marks the selected message and earlier messages as read. In the conversation list and widget, it still marks the entire conversation as read.

### Bug fixes

- EGK now checks the three-second reading time on every form update. Leaving a conversation just after this threshold could previously prevent an automatic read receipt.
- Messages sent in the same second now retain their order when the history is loaded, so marking an earlier message as read does not include later messages.

## 0.6.58

### Changes

- One setting now controls automatic playback of voice messages in WhatsApp, Messenger and Telegram. Telegram no longer asks for confirmation before playing a voice message.
- EGK is now distributed under the GNU General Public License, version 3. The application includes the licence, source code and build instructions.
- The release channel is now labelled Beta. Access to each release is managed in the Program centre.

## 0.6.57

Before upgrading, save any attachments you need to keep. EGK clears the previous cache format separately for each Elten profile. An attachment can only be downloaded again if it is still available from the service.

### New features

- Telegram can now use EGK's application registration. You no longer need to register your own application to sign in.
- Press F1 on the message list, when selecting messages or when adding attachments to hear the shortcuts available in that view.

### Changes

- By default, EGK uses Elten's language. An explicit language selection in EGK takes precedence and also applies to the Telegram connection.
- When you delete a WhatsApp message for yourself, EGK distinguishes acceptance of the request from confirmation on your other devices.
- EGK clears older cached media when you upgrade. When you next play these items, EGK downloads them again. Files you saved separately are unaffected.

### Bug fixes

- Changing the interface language no longer disconnects WhatsApp. Reconnecting a service preserves drafts for the same account and conversation during the Elten session.
- EGK now reports the loss of an individual Beeper account even if another account on the same service remains connected.
- Disconnecting one service no longer discards pending read receipts for another. EGK now reports a failed WhatsApp read status update and retries the outstanding step.
- Permanently deleted Telegram messages now disappear from earlier pages of an open conversation. EGK removes associated local copies and stops playback when it receives confirmation of deletion.
- Names containing an ampersand are now distinguishable in speech and braille when choosing a recipient.
- EGK reports when a voice message fails to start playing. Audio attachments offer consistent playback options with Enter, Space and the context menu.
- Imported recordings respect the applicable encoding settings and no longer inherit manually entered tags from another file.
- If only some attachments are sent, EGK refreshes the conversation and retains the unsent items.
- EGK gives priority to active calls when background tasks are busy and observes the time limit for Telegram audio requests.
- Background diagnostic entries now identify the operation that produced them. Clearing the log also discards pending entries from earlier operations.

## 0.6.56

### New features

- EGK now sends an Elten notification if a messaging service requires you to sign in again. When you open EGK, a dialogue explains the problem and offers the appropriate action.

### Changes

- With automatic reconnection enabled, EGK continues to retry saved WhatsApp and Messenger sessions during prolonged network outages. It can retry sooner after the computer wakes up or connectivity returns.
- EGK reports prolonged interruptions to conversation updates and withdraws the alert when updates resume.
- EGK now reports when Telegram has been waiting for a network connection for at least a minute. Previously loaded conversations remain on the list while Telegram reconnects.

### Bug fixes

- EGK now distinguishes a WhatsApp logout from a connection taken over by another client, a temporary account restriction and an unsupported client version.
- When Messenger reports a device logout while connecting to encrypted conversations, EGK now asks you to sign in again instead of reporting a general encryption error.

## 0.6.55

### New features

- In “Select messages”, press Space to change the selection, then Tab to forward or delete the selected messages. Delete opens the deletion options. EGK shows how many messages each option applies to before asking for confirmation.

### Changes

- In WhatsApp and Messenger, messages deleted for everyone now appear as “Message deleted.” in their original position. Messages deleted only for you disappear from your history. Telegram removes the entry. Beeper Desktop reports deleted and hidden messages separately.

## 0.6.54

### New features

- In the message list, press Delete or choose “Delete message” from the context menu. WhatsApp, Messenger, Telegram and connections through Beeper Desktop offer “Delete for me”, “Delete for everyone” or both, depending on the message and your permissions.
- EGK asks for confirmation even when only one option is available. If permissions change, EGK does not switch to a different option or automatically repeat the request.

## 0.6.53

### Changes

- EGK now displays attachment sizes in kB, MB or GB. Files smaller than 1 kB are labelled “less than 1 kB”. The same units are used for total sizes when sending multiple files.
- When an attachment can only be saved, pressing Space now announces that no preview is available, regardless of the file type.

### Bug fixes

- The spoken download announcement no longer overlaps the start of playback. If a download takes longer than one second, Elten plays its waiting sound until the operation ends. Press Escape to cancel.

## 0.6.52

### New features

- EGK is now available in English and Polish. The new EGK language option in General settings allows the interface language to be selected independently of Elten. EGK uses English when Elten’s language is unavailable.
- In WhatsApp, Messenger and Telegram, Space now plays, pauses or resumes audio files in the message list, message text and attachments list. Audio files sent as documents retain the attachment actions.

### Changes

- Messenger and Telegram now send files selected in Elten’s recorder as audio, as WhatsApp already does. Microphone recordings, including those started with Ctrl+Shift+R, are still sent as voice messages.
- The change log is available in English and Polish. Entries are grouped by new features, changes and bug fixes.

### Bug fixes

- In end-to-end encrypted Messenger conversations, EGK now checks the voice message flag when available. This prevents ordinary Ogg Opus audio from being misidentified as a voice message.
- When an audio file is sent as a document, EGK now checks that Messenger accepted the requested attachment type before sending the message.

## 0.6.51

### Changes

- WhatsApp now sends microphone recordings as voice messages and files selected in Elten’s recorder as standard audio. Adjusting the volume preserves the message type.

### Bug fixes

- Audio file durations are now reported in whole seconds without rounding up. The full recording is preserved.

## 0.6.50

### New features

- Ctrl+Shift+R starts recording immediately from the message list. “Done” or Escape returns to the chat. Only “Send” sends the voice message. Any text already entered remains in the draft.

### Changes

- With direct WhatsApp, Messenger and Telegram connections, the “Voice message” button now opens Elten’s recorder to record a message or select an existing file. The button remains available after text has been entered.
- Files selected in the recorder are sent to WhatsApp as voice messages. “Attach” sends the original file as a document.

## 0.6.49

### New features

- Added “Media storage” to settings. By default, EGK stores up to 2 GB of downloaded files for 7 days after their last use. Both limits can be changed. The settings also show space used and allow the cache to be cleared or disabled.
- After a conversation is reopened or Elten restarts, EGK can play a video or voice message and save an attachment from a local copy. EGK checks access to the message first. Clearing the cache preserves messages and manually saved files.

### Changes

- Space plays the audio of a video. For a video file sent as a document, Space announces that the file can only be saved. Sending it as “Video” enables playback in the recipient’s conversation.
- Enter now opens the contents of a message containing a video or document. Tab moves to the “Attachments” list from either the message list or the open message. Enter on an attachment offers actions for its file type.

### Bug fixes

- Updated the direct Messenger integration. EGK now detects changes to an attachment even when its name and size stay the same.

## 0.6.48

### New features

- On the “To send” list, “Add a new file” or Ctrl+N on any item opens Elten’s file tree. Space starts a preview. Enter adds one file and returns to the list.
- Tab moves from the list to the optional “Caption or message text” field. A caption appears once per album or on the first of several separate documents. Encrypted Messenger conversations support captions for photos and videos only.
- Multiple JPEG or PNG photos or multiple MP4 videos can now be sent as an album. If only some files are confirmed, EGK reports how many. The same files can be sent separately as documents. In EGK, photos are available in the attachment list.
- The log now records how long it takes to prepare a copy and complete each stage of a file transfer. For playback, it records the state of the Elten window and whether the player started.
- Tab now moves to Elten’s media button or a list of ordinary links. The arrow keys select a link and Enter opens it in the browser. This also works in the chat during a call.
- The log now supports marking the start of a test. The log window can be closed while reproducing the issue and reopened to copy entries from the marker or save them to a file. The marker remains until the session ends, the log is cleared or a new marker is set.
- Existing log entries can now be filtered by level. A summary of recurring errors and warnings is also available. Refreshing the log keeps the current entry selected if it is still available.

### Changes

- “Attach” now follows the voice message or send button. It offers “Document/Poll”, “Photo” and “Video”. Where polls are unavailable, the first option is “Documents”. The first option supports one or more documents.
- Sending media requires a direct connection. Telegram requires MP4 video encoded with H.264. If Messenger identifies a different attachment type, EGK reports the mismatch and stops the file from being sent to the conversation.
- Enter on an MP4 document displays its description. Space now plays the video’s audio even when the message is open. The video can be saved during playback or while paused without downloading it again.
- Elten add-ons that detect media can now automatically receive the full text of the selected message, including private links. Removed the consent prompt and the switch in general settings. Each service’s copying restrictions still apply.
- EGK now reports the outcome of a background task separately from the outcome of waiting for it. It retries after a temporary write failure and flags possible gaps in the report.
- Updated the libraries used by the direct Messenger integration to read data and handle packet loss during voice calls.
- The log now helps identify why the read timer stopped or why Enter displayed a video description. It distinguishes between cancellation, failure and acceptance of a WhatsApp history request.
- After a message is read, the log now shows whether the unread count increased on the next refresh and whether the details of the last message changed. It also records when a notification opens a conversation and whether the notification was successfully withdrawn.
- When the copy button in the log is used, EGK now checks that the entire report reached the clipboard. If this cannot be confirmed, the report can be saved to a file. EGK announces a warning after copying or saving an incomplete test log.
- The log now identifies the longest stage of a slow refresh and records connection test results and details of saving source files. After an account change, EGK no longer announces that source files were saved on the previous account.
- The technical log now records the results of copy, paste, cut, undo and redo commands and summarises typing and text deletion. Message and clipboard contents are excluded.
- The log now distinguishes between sign-in details rejected by the form and errors returned by the messaging service. It excludes passwords, codes and their lengths.
- The log now identifies the stage at which an error occurred when handling attachments, saving the hidden chat list, applying conference settings or signing in to Beeper through a browser. For WhatsApp, it also shows whether EGK reused a previously downloaded voice message.
- The log now records brief interruptions to audio transmission during calls, as well as errors during playback and recording management. It contains no audio.

### Bug fixes

- Switching windows or minimising Elten during a download no longer prevents the audio of a selected video or voice message from playing once the download finishes. If video playback fails, EGK announces the reason on return to the same message.
- The read timer now starts when a message is first selected and continues when Tab moves to the reply field. EGK can send a read receipt after more than three seconds. On “Show older”, EGK waits until focus returns to a message. Selecting a different message restarts the timer.
- Switching Elten accounts now closes the log window and clears the previous preview. Interrupted WhatsApp pairing no longer displays a confirmation based on another account’s data.
- Switching from Beeper back to a direct connection now starts a fresh series of reconnection attempts for WhatsApp and Messenger, with the initial waiting time restored.
- EGK can now read faster-whisper transcription results with version 3 of the JSON library.

## 0.6.47

### New features

- In the inbox, widget and message list, Ctrl+H hides a conversation after confirmation. “Hidden conversations” in the conversation list menu shows hidden conversations for the selected service. On this list, Ctrl+H restores the selected conversation. The list stays open even when empty until closed with Escape.
- Conversations stay hidden when Elten restarts or new messages arrive. Until a conversation is restored manually, EGK silences notifications for messages and calls linked to it. The conversation history in the messaging service remains unchanged.
- EGK now reports when the player fails to start playing a video’s audio or when an MP4, MOV or 3GP video has no audio track.
- The technical log can now copy the trace of the most recent error or warning from both logs, even after Elten restarts. Related entries show where the action was triggered, at which stage it stopped and how the service responded. EGK omits message contents, conversation names and sign-in details.

### Changes

- The technical log now shows when EGK starts or cancels the read timer, what happened to the read receipt and why a notification may not have appeared.
- Expanded diagnostics for voice calls, recording and playback, transcription, settings, drafts and sending messages. The log also shows how many queued items were sent successfully. It excludes message contents, typed characters, audio and file names.
- In a conversation, Tab now moves to “Attach file” immediately after “Voice message” or “Send”. The file chooser also offers an option to send multiple files. These commands have been removed from the message context menu.
- Enter now works like Space on a message containing a single video without a caption. If the video has a caption, Enter opens the text. In the attachment list, Enter still saves the file.

### Bug fixes

- If WhatsApp reports an unread conversation but its history in EGK is empty, Ctrl+W or “Mark as read” can now mark it as read. If EGK knows how far the conversation has been synchronised, it requests confirmation before changing the read status in WhatsApp.
- When saving or playing a WhatsApp video, EGK now gives the phone more time to make the file available again. It also recognises replies in which WhatsApp uses a different verified identifier for the same person.

## 0.6.46

### New features

- With direct WhatsApp, Messenger and Telegram connections, Space can now play audio from videos in additional formats, including MOV and 3GP as well as MP4. Audio availability depends on Elten’s decoder.

### Bug fixes

- EGK now recognises videos even when the sender supplies no file name. The rules for documents and protected content remain unchanged.

## 0.6.45

### New features

- With direct WhatsApp, Messenger and Telegram connections, Space now plays the audio of an MP4 video. Pressing Space again pauses or resumes playback. Seeking and playback speed controls work as they do for voice messages.
- The message and attachment menus now allow videos to be saved and played with both video and audio in the system’s default media player.

### Changes

- Removed the 6 MiB limit on file downloads and uploads. Each messaging service sets its own file size limit. Large files require free space in the temporary folder.

## 0.6.44

### New features

- Added a WhatsApp setting to download new voice messages in the background without playing them or sending playback receipts.

### Changes

- In “Connection diagnostics”, a technical log with operation timings, error codes and call stacks has replaced the session report. The previous log can also be viewed, and the trace of a single operation can be copied.

### Bug fixes

- In WhatsApp, Enter and Space now use a voice message download that is already in progress. If the file has expired, EGK can ask the phone to make it available again.

## 0.6.43

### Changes

- In experimental Messenger group calls, EGK now tries to keep the call going when someone joins or leaves. Audio pauses while EGK checks devices and changes keys. If EGK cannot verify the updated list of participants, it ends the call.

### Bug fixes

- Updates to the participant list now preserve the selection and mute state for the correct people. The active window can announce who joined or left. Changes involving group members who are not on the call no longer interrupt it.

## 0.6.42

### New features

- Added “Message order in conversations” to general settings, with “Newest first” and “Oldest first” options. “Oldest first” remains the default. The setting also applies to chat during voice calls.

### Changes

- Messages available for forwarding now appear in the same order as in the conversation. The recipient receives them from oldest to newest.

## 0.6.41

### New features

- Developer settings now allow the module source code included in the installer to be saved and additional sources for Telegram calls to be downloaded. Neither is required to use EGK.
- Full or private notifications can now be selected for all messaging services. Private notifications omit the sender and message content. Do not disturb follows Elten's local settings.
- Added settings for opening the call window, microphone use, push-to-talk and volume. Telegram calls can now use the same devices as other messaging services.
- Messenger can now attempt to call an entire encrypted group of 3 to 8 people.
- EGK now supports joining compatible Telegram voice chats in groups and channels and raising a hand. Administrators with the required permissions can also start a voice chat. These chats do not use end-to-end encryption. Joining separate end-to-end encrypted conferences remains unavailable.
- Added options to hide the widget when empty, turn off outgoing Telegram typing indicators and use Elten's settings for automatic voice message playback.
- Voice calls can now be returned from the call history via WhatsApp and Telegram as well. EGK checks the account and invitation before connecting.
- Ctrl+M on a group name mutes playback for the group. In Messenger, individual participants can also be muted when separate audio streams are available.
- Ctrl+Shift+T transcribes a voice message or a supported audio file locally. Transcription settings include the language, model and action assigned to Enter. The transcript remains available until the conversation is closed.
- The message menu can now detect media throughout the message. Automatically passing content to other Elten applications must be enabled in General settings.
- “Show older” now appears at the end of conversation and message lists when another page is available.
- Ctrl+U moves to the first unread message in the available history. After confirmation, Ctrl+Shift+W marks the loaded inbox as read, including conversations outside the current filter.
- After a voice message is opened with Enter, Tab moves to the reply field. Ctrl+Shift+R in an empty message field opens the recording window, including in Telegram.
- Automatic playback of voice messages can now be enabled in General settings. Telegram requires a separate selection because it uses temporary files.
- In supported conversations, up to three files and three polls can now be queued. Each item is sent separately. The queue stops if an error occurs.
- The attachment menu now allows supported audio files to be played and UTF-8 text to be read without saving a copy to a chosen folder.
- A missing message in an empty WhatsApp group can now be requested from the phone if WhatsApp has supplied the information needed to recover it.
- In messages with recognised links, Tab now moves to the media button, as in Elten messages and blogs.
- Enter or Right Arrow now opens a conversation from the inbox or widget.
- In the message list, Ctrl+I opens message information. In the player, it still announces the playback position and duration of the voice message.

### Changes

- WhatsApp mentions now use contact names instead of identifiers. EGK announces “@Contact” if the name is not yet available. Older saved messages may lack mention details.
- On macOS and Linux, the Telegram voice call library must be downloaded with the user's consent before the first call. The “Telegram voice call library” option is available in Telegram settings. The Windows installer includes the library.
- In the closed beta, a direct Telegram connection requires the API ID and API hash of the user's own application.
- The source package for Telegram calls on macOS and Linux has been expanded. Its size and list of suppliers are available before download.
- Transcription has been suspended in Telegram. Recordings can still be played. Telegram typing indicators are available again.
- Updated the WebRTC library used for Messenger calls.
- EGK now groups notifications by conversation. After a long pause or reconnection, EGK may issue a single notification for the entire service.
- Muting a conversation now uses the messaging account. The available durations depend on the service. The separate mute setting in EGK has been removed.
- The “Call” command now starts a call without further confirmation. WhatsApp can attempt to call an entire standard group of 3 to 32 people.
- EGK calls are now voice only. Camera support and video codec downloads have been removed.
- If Telegram blocks a session pending SIM card verification, EGK now specifies which device to use for verification. EGK does not resend a message if the outcome of the original attempt is unknown.
- The Telegram calls module no longer requires x64 emulation on Windows ARM64. Added support for receiving video on macOS and Linux.
- The limitations of connecting through Beeper are now shown before connecting and in the About dialogue.
- Escape cancels sending while a recording is being prepared. Once the transfer starts, Escape stops waiting for a response. EGK warns before retrying if the outcome is uncertain. After disconnection the draft can be kept for the same conversation.
- Voice messages now use separate temporary folders. EGK ignores inherited tags in imported audio and keeps automatic playback separate from Elten's speech output.
- Voice transmission in WhatsApp and Messenger now runs independently of the wait for messages. Improved microphone handling, echo reduction and disconnection.
- Text length limits now depend on the messaging service. The editor stays open if the first attempt to send fails. If the message may have been sent, the conversation should be checked before retrying.
- Enter and Shift+Enter insert a new line. Ctrl+Enter sends the message or saves the edit.

### Bug fixes

- EGK now ends the call if a module unexpectedly reports that a muted microphone is active. Messages about unavailable devices are more specific.
- Improved profile separation, private file clean-up and removal of pairing codes. EGK now blocks sending to an outdated destination if the conversation type changes or write access is lost.
- The conversation list and widget now retain the selected conversation after a refresh. If it disappears, the new selection can be checked before a command runs.
- Settings now stay open during a brief account disconnection. Fixed issues with the Enter key and ringtone preview. Transcription settings now allow consent to use Python to be withdrawn immediately and the saved path to be removed.
- Fixed issues with marking messages as read in quick succession and reporting the results of Ctrl+W and Ctrl+Shift+W. An outgoing message at the end of a conversation no longer triggers a new content alert.
- The list now preserves the & character and indicates when long content has been shortened. Improved the labelling of attachments and of new messages without an audible alert.
- Fixed an issue where opening a Messenger conversation reported invalid data.
- Opening or manually refreshing a Messenger conversation now checks for recent messages in private conversations as well. Saved history remains available if the download fails.
- Fixed unread counts after sending a message and read status updates after a conversation was read on another device.

## 0.6.40

### New features

- Connection diagnostics now allow the current session report to be viewed, saved to a file or copied. EGK does not send reports.
- EGK is now available for Linux x64 and ARM64. Saving WhatsApp and Messenger sessions requires secret-tool and an unlocked system password store.
- Outgoing calls in WhatsApp, Messenger and Telegram now use the dialling tone from Elten's sound theme.
- After a text message is opened with Enter, Tab moves to the message field, stopping at attachments first if present. Escape returns to the message list and retains the draft.
- Added experimental support for joining a Messenger group voice call from an invitation in an encrypted chat. EGK must recognise all participants' devices. If group membership changes, EGK disconnects and explains why.
- The participant list now shows names in Messenger and WhatsApp groups. Ctrl+M on a group name mutes all participants locally. Ctrl+Shift+M mutes the user's microphone.
- WhatsApp chats now show calls from the current EGK session and the duration of completed calls. Messenger shows an invitation while the call is ringing, followed by its own summary. Enter or Right Arrow on an invitation prompts to join. Details are available in the context menu.
- Added experimental support for joining a WhatsApp group voice call in EGK when a complete invitation is received.
- Added experimental one-to-one voice calls in the direct Messenger integration. Encrypted conversations offer “Start voice call in EGK”. Incoming calls offer “Answer in EGK” and “Decline”. EGK must recognise the other person's device from a previous message exchange.
- “Calls” now lists callers from the current session and allows calls to be returned. When a call ends, EGK announces its duration from the time it was answered. Messenger notification settings now include “Missed calls” with a separate sound.
- In the direct WhatsApp integration, Ctrl+F now also searches older messages stored locally. In the message list, Ctrl+Shift+F finds files, links and voice messages, among other items. Searching does not download history from the phone.
- Ctrl+O in the inbox and widget moves to the reply field. In the message list, it starts a reply to the selected message.
- Ctrl+I announces the playback position and duration of a playing or paused voice message. In the call window, outside the message field, it announces the call status and duration.
- Added experimental one-to-one voice calls in the direct WhatsApp integration. “Start voice call in EGK” and “Answer in EGK” are available if the module supports calls and recognises the other person. Opening another application requires a separate choice.
- Added experimental one-to-one voice and video calls to the direct Telegram integration on Windows x64. Calls are available from the conversation or message menu. Enabling the camera requires separate confirmation.
- In the call window, Ctrl+Shift+M mutes or unmutes the microphone. In the participant list, Ctrl+M mutes or unmutes the selected person locally. Ctrl+U adjusts the call volume. Ctrl+C copies the selected message from the chat history. Escape prompts for confirmation before ending the call.
- A separate option opens a private chat in WhatsApp for Windows or an encrypted Messenger conversation in the browser. The account and recipient should be checked there before starting the call manually.

### Changes

- WhatsApp now gives priority to the latest message in each conversation when saving history. If content is missing, EGK explains when history can be requested from the phone. Opening an empty conversation alone does not mark it as read.
- When Facebook refuses a sign-in attempt, EGK now distinguishes between requests for confirmation, attempt limits, account suspension and other causes. EGK does not retry automatically in these cases.
- Source code for the Go modules and build instructions are now included in licenses/egk-bridges.zip in the application folder.
- If saving fails when Messenger or WhatsApp closes, session diagnostics now report the cause.
- On Linux and macOS, new attachments saved by EGK are now accessible only to the file owner by default.
- Before signing in to Messenger, EGK now warns that Facebook may require an additional check. Sign-in can be retried after confirmation. A saved session can also be used to attempt to reconnect.
- Messenger diagnostics now retain the latest results of sending messages and refreshing groups. Message content and participants' names are not recorded.
- WhatsApp for Windows can now be opened during an incoming call. EGK also recognises a call ending reported as a repeat invitation. In Messenger groups, another participant answering or declining no longer closes the user's invitation.
- The session history now includes outgoing calls. Incoming calls have separate buttons for the available actions. Opening Messenger in the browser leaves the ringtone playing until the call is answered, silenced or ended.
- Voice messages and WhatsApp calls in EGK use Elten's microphone and the audio output selected in EGK. Changing the microphone affects all of Elten. Telegram calls use the default Windows communications devices.

### Bug fixes

- Enabling Beeper no longer slows down refreshes for directly connected services. Telegram file downloads are allowed more time to finish.
- EGK now dismisses old call notifications when notifications are muted or previews are hidden. Previews can also be disabled for Messenger missed calls alone.
- Improved validation of transferred sessions, removal of incomplete files after a write error and the message shown when an attachment is unavailable.
- Shortcut hints now reflect Elten's keyboard layout. Changing the playback speed of a voice message no longer causes the list to announce the position as well. Audio settings now also describe Messenger calls.
- Fixed issues in Messenger with forwarding audio files, loading older messages and refreshing the conversation and unread count after a message was unsent.
- Group conversations now show the author of each message. Leaving a conversation stops the countdown to marking a message as read.
- When several messaging services are disabled at once, EGK now warns about drafts in each affected module.
- After an expired Messenger session is removed, the widget now offers to sign in again immediately.
- If WhatsApp or Messenger returns an invalid acknowledgement for a sent or forwarded message, EGK now reports that sending could not be confirmed. EGK does not retry automatically.
- In Messenger groups, sent text now appears in the history even if the server returns only an acknowledgement. EGK checks for recent messages when a group without end-to-end encryption is first opened. Ctrl+R in the conversation repeats the check without resending the text.
- If Elten was busy, EGK now retries bringing the call window to the foreground while the invitation remains valid. Improved handling of cancelled invitations and delayed ringing signals in Messenger. Diagnostics distinguish between the module accepting a command, the server responding and audio becoming ready.
- Returning to the chat after a call now shows messages sent during the call. Session diagnostics retain the most recent call stages even after repeated inbox refreshes.
- EGK can now resume listening for Messenger calls after a network interruption. If answering becomes available while the call is ringing, the answer button appears in the open window.
- WhatsApp now corrects the time and order of messages after a delayed server acknowledgement. A delayed edit preserves more recent read receipts.
- When a WhatsApp call is answered on one device, EGK now stops ringing on the others. EGK ends a disrupted call if the audio relay server does not respond for about 30 seconds.
- Telegram now checks whether the other person accepts calls. The “Ringing” status appears once the invitation arrives. The device selection dialogue no longer interrupts the call. EGK retries loading chat history after an error.

## 0.6.39

### Changes

- The installer now includes updated WhatsApp and Messenger libraries and updated Telegram files for Windows ARM64.
- When restoring history, Messenger now distinguishes between an incorrect PIN, a missing backup and technical problems. If Messenger reports how many attempts remain, EGK announces the number after the error.
- Selecting a recipient in “New conversation” now opens the available conversation history with that person and moves the cursor to the message field. Any unsent draft is preserved.
- Keeping a message selected for more than three seconds or opening it with Enter now marks that message and all earlier messages as read, even if the user sent the last message.
- Switching to another application now pauses automatic marking of messages as read and silences automatic announcements from the list. Standard notifications still follow the user’s settings.

### Bug fixes

- On Windows, running Messenger, WhatsApp and Telegram modules no longer lock program files during the next update.
- EGK can now read module responses with newer versions of the JSON library.
- With Beeper, EGK now reports messages as read up to and including the selected message, even if the conversation contains newer messages.

## 0.6.38

### Changes

- Pressing Enter on a voice message now opens the player and starts playback immediately. Space in the message list still plays or pauses the recording.
- Removed the quick action for filtering conversations from the Elten home screen. Ctrl+Shift+F remains available in the inbox and widget.

### Bug fixes

- After a restart, EGK can now download WhatsApp voice messages and attachments using data stored in the encrypted history. Older messages may still require access to the phone.

## 0.6.37

### New features

- Added “Enable notifications” to the settings for each messaging service. Space selects event types and Tab moves to the sound for the selected type.
- Notifications for messages, reactions, mentions and calls can now be configured separately. The available options depend on the messaging service and connection method.
- General settings now show the EGK release channel and include an option to enable the “Conversations” widget on the Elten home screen.

### Bug fixes

- The widget now keeps the selected conversation when refreshing and clears the previous list when switching accounts.
- Improved call muting, removal of outdated notifications and protection of hidden previews in Telegram and Messenger.

## 0.6.36

### New features

- Ctrl+Shift+F in the inbox and widget now lets users select a messaging service. A “Filter EGK conversations” quick action can be added to the Elten home screen.

### Changes

- WhatsApp and Messenger now store encrypted sessions in EGK’s data folder. Settings are kept separately for each Elten account.
- In WhatsApp, selecting a message with an arrow key now marks it as read. In message information, the list of people who have read the message now appears before the list of people it was delivered to.
- Updated the Messenger and Telegram libraries. Improved handling of temporary files and disappearing photos and videos.

### Bug fixes

- Improved protection of characters entered in password and code fields. Also improved sign-out and protection of notification contents.
- On Windows, Telegram now recognises short names for temporary folders. Diagnostics distinguish between starting the client and testing the folder.

## 0.6.35

### New features

- In Messenger, EGK now announces the number of photos below each album. Tab moves to the file list. The menu includes “Save as” and “Save all attachments”.
- Added “Forward message” and “Select messages” to the message menu. “Select messages” selects the current message automatically. Space selects additional messages and Tab moves to the “Forward selected messages” button.
- Messages can now be forwarded within a single account using a direct WhatsApp, Messenger or Telegram connection. In Messenger, both conversations must use the same type of encryption.
- In Messenger, links in previews can now be read and copied like ordinary web addresses. Opening the message with Enter gives access to the link.
- Added a separate installer for Windows ARM64 with the WhatsApp, Messenger and Telegram modules.
- Added the change log to the main menu. General settings now include an option to stop the change log appearing after an update.

### Changes

- In the message list, the message text and time now appear in separate paragraphs. EGK also announces the date for older messages. The delivery or read receipt follows the time.
- The installer now updates the WhatsApp, Messenger and Telegram libraries without a separate download.
- On Mac, Telegram now uses a long-term support version of OpenSSL. Elten requires macOS 26 or later.
- Messagix is now the first option when setting up a new Messenger connection. Refreshing the status of another module no longer moves the cursor.

### Bug fixes

- If the Messenger connection drops briefly, EGK now waits up to 10 seconds for it to resume before sending. If the connection is still unavailable, the text remains in the message field of the open conversation.
- On Windows, Telegram can now start the sign-in process even when the temporary folder is unavailable. The TDLib test now checks whether files can be written and deleted. Messages indicate the stage at which the connection process stopped.

## 0.6.34

### New features

- Messenger and WhatsApp now resume saved sessions on startup and after a connection loss. Automatic reconnection can be disabled separately for each module.
- Resuming a session can now be cancelled from the inbox or the messaging service settings.

## 0.6.33

### New features

- At the end of each message, EGK now announces the day and time it was sent. Message information includes available delivery and read times, listed separately for each recipient in group conversations.

### Changes

- A warning about the risks of using unofficial clients now appears before the first connection and in “About”.

## 0.6.32

### New features

- Ctrl+C in the message list now copies the message text or attachment caption. Also fixed an issue with inserting a new line using Ctrl+Enter.

### Changes

- Closed beta testing began in the Program centre. Separate installers are available for Windows x64 and macOS on Apple Silicon.

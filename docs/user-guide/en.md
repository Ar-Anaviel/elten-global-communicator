# Elten Global Communicator user guide

[Polski](pl.md) · [Project overview](../../README.md)

EGK brings WhatsApp, Messenger and Telegram conversations into one inbox. Each conversation stays with the account you connected. Elten's own messages have a separate inbox.

**Before you sign in**, remember that EGK is an unofficial client. A service may restrict access to your account. Direct Messenger support and both Linux versions are experimental.

## Install and open EGK

In Elten 3, open the Program centre, find **Elten Global Communicator** and install the beta for your platform. EGK requires Elten API 3.0.5 or later.

- **Windows** supports x64 and ARM64.
- **Mac** requires Apple silicon and macOS 26 or later. Allow Keychain access when saving a session.
- **Linux** supports x64 and ARM64. For WhatsApp and Messenger, install `/usr/bin/secret-tool` and unlock your Secret Service keyring. Telegram requires glibc 2.34 or later, `libstdc++.so.6` with `GLIBCXX_3.4.29` and `libgcc_s.so.1`.

Select EGK in the list of installed programs and press Enter. Use the arrow keys to choose a menu item, Tab and Shift+Tab to move between controls and Escape to go back. Press F1 for shortcuts where available. With Elten's macOS keyboard layout, use Command in place of Ctrl and Option in place of Alt.

EGK follows Elten's language and falls back to English. To choose English or Polish independently, open **Settings → General → EGK language**.

## Connect an account

When pairing WhatsApp, starting a WhatsApp conversation or signing in to Telegram, you can enter either + or 00 before the country code.

In **Settings**, choose a service. Press Tab, then Space to enable it. Tab to **Connection method**, choose a method with the arrow keys, then Tab to the connection button. Save any changes when prompted.

- **WhatsApp via whatsmeow.** Choose **Pair WhatsApp using a phone number** and enter your number with the country code. On your phone, open WhatsApp's linked devices, link a device by phone number and enter the code shown in EGK. Back in EGK, choose **Code entered on the phone. Check connection**. You do not need a camera.
- **Telegram via TDLib.** Choose **Connect to Telegram via TDLib**. Enter your number with the country code and follow the verification prompts. The beta from Elten's Program centre includes the app registration. You do not need your own API credentials. **The session is temporary.** Expect to sign in again after restarting Elten or reloading EGK. If Elten closes unexpectedly, check your active devices in Telegram.
- **Messenger via Messagix.** Choose **Connect to Messenger via Messagix**. Enter your Facebook email address or username and password. Phone number sign-in is unavailable. Approve only your own sign-in attempt. You can skip the backup PIN and restore encrypted history later in Messenger settings.

Closing the EGK window leaves connections active. Use **Settings → Connections** to disconnect. By default, EGK resumes saved WhatsApp and Messenger sessions when Elten starts.

### Optional connection via Beeper Desktop

Run Beeper Desktop separately, enable its local API and select **Via Beeper Desktop** in EGK. Follow the browser prompts and check the app name before granting access in Beeper. The permission may cover all your Beeper accounts.

Via Beeper, EGK cannot make or receive calls, record or play voice messages, download or send files, or create polls. History may be incomplete. Muting a conversation may leave notifications active in the original app.

## Read and reply

In **Inbox**, select a conversation and press Enter. EGK shows the newest messages first by default and keeps your saved preference. To change it, choose **Message order in conversations** in General settings.

Keeping a message selected for more than three seconds in the active conversation or opening it with Enter can mark it and earlier messages as read. If you start on the latest message, this can mark the entire conversation as read.

- **Ctrl+N** starts a conversation. **Ctrl+F** searches conversations or the messages already loaded in an open chat. **Ctrl+R** refreshes the list.
- **Ctrl+W** in the message list marks messages up to and including the selected message as read. In the inbox or widget, it marks the entire conversation as read. **Ctrl+U** jumps to the first unread message loaded in a chat.
- **Enter** opens the full text. **Ctrl+O** replies to the selected message. Tab to the message field to type a new message. Enter inserts a line break. **Ctrl+Enter** sends.
- **Ctrl+H** hides a conversation locally until you restore it. From the inbox context menu, open **Hidden conversations**, choose a conversation and press **Ctrl+H** again. Escape closes the list, even when it is empty.

To show unread conversations on Elten's home screen, enable the widget in **Settings → General** and choose to hide it when there are no unread conversations.

## Schedule a message

Type a text message without quoting another message. Open the context menu of the edit box or message list and choose **Schedule message**. Select a date and time on this computer. Elten must be running, with the original account connected by the same route. If more than two minutes pass after the scheduled time, EGK leaves the message unsent. Open **Scheduled messages** in the main menu to review, remove or reschedule entries. If delivery is unconfirmed, check the conversation before rescheduling.

For private chats connected directly to WhatsApp or Telegram, choose **When the contact is online** or set a one-off online alert. The action may happen immediately if the contact is already online. Privacy settings may prevent detection. While waiting, WhatsApp may show you as online and share your profile name and delivery receipts. Remove the entry to stop waiting.

The local schedule is encrypted separately for each Elten profile. The key is in the same data directory. Protect backups of this directory as you would your account data. The schedule holds up to 100 entries with presence checks for up to 16 contacts at once.

## WhatsApp groups

With a direct connection, create a group with one other person and use **Group members and settings** to add more people. Group names can have up to 25 characters. Creation requires space in the local list of 200 conversations. Select a member to mention them or manage their role if you have permission. In WhatsApp notification settings you can allow notifications for a verified mention in the latest message of a muted group.

When WhatsApp confirms that a current group call is joinable and your invitation is still valid, choose **Join the ongoing group call in WhatsApp**. This experimental option joins without calling everyone again. If the call changes while the menu is open, reopen the menu.

## Voice messages, files and calls

These instructions apply to direct connections.

With read receipts enabled, starting playback of a received WhatsApp voice message sends a playback receipt. In WhatsApp settings you can also enable typing and voice recording indicators. EGK no longer stops recording, importing or transcribing audio at 15 minutes. Larger audio files require temporary storage. Local transcription processes long recordings in sections. The messaging service may limit the size or duration of files you can send.

- **Space** plays or pauses a voice message, audio file or video soundtrack. On a video sent as a document, only saving is available. Tab to the attachments and press Enter on a file for its options.
- **Settings → General** controls automatic voice playback for all three services. With **When no transcript is available**, a Telegram caption still allows playback. EGK tells Telegram you have listened once playback starts to progress.
- **Ctrl+Shift+T** transcribes supported audio locally in WhatsApp and Messenger. Windows x64 includes the engine and prompts before downloading a model. Other platforms require a separate compatible engine.
- **Ctrl+Shift+R** starts recording immediately. Choose **Done** or press Escape to return, then **Send** to send the recording. To send an existing audio track, choose **Voice message** and select a file in Elten's recorder.
- Tab past **Voice message** or **Send** to **Attach**. Choose **Photo** for JPEG or PNG, **Video** for MP4 (H.264 on Telegram) or **Document/Poll** for files or a poll. If polls are unavailable, choose **Documents**. In **Ready to send**, press **Ctrl+N** for each file. Space previews audio in the file tree. Enter adds one file. Check your selection and caption before sending.
- **Start a voice call** places a call immediately. So far, calling has only been tested on WhatsApp. Messenger calls may be silent. For Telegram calls on Mac and Linux, download **Telegram voice call library** in Telegram settings and reconnect. Voice messages work without it.

Use **Settings → Media storage** to limit the size and lifetime of cached media. Save important files separately.

## Troubleshooting and privacy

Open **Settings → Connection diagnostics** to check a direct module without signing in. After a problem, open **EGK technical log**. If you have restarted Elten, also check **Previous log**.

Report the EGK and Elten versions, operating system and architecture, service, connection method, steps, expected result and actual result. Include the approximate time and only relevant log entries. Remove personal data and private links. Never post passwords, codes, backup PINs, session files or tokens.

Use the dedicated EGK beta testing groups in Elten or [GitHub Issues](https://github.com/Ar-Anaviel/elten-global-communicator/issues/new/choose). The maintainer does not accept reports by private message. Replies to announcements receive much lower priority. The [reporting guide](../reporting.md) explains the three forms and how to confirm a fix. For security concerns, use the [confidential GitHub form](../../SECURITY.md).

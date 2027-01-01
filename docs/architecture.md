# How EGK handles a conversation

Elten hosts the Ruby application. Each direct connection uses a separate Go helper. The optional Beeper Desktop route uses Beeper's local API.

## From Elten to a message

1. [The application entry point](../src/__app.rb) defines the manifest and loads the Ruby modules. On activation it creates a [Hub](../src/lib/communicator/hub.rb) and registers the [inbox widget](../src/lib/communicator/inbox_widget.rb). Opening EGK or following a notification passes the destination to [View](../src/lib/communicator/view.rb).
2. [Inbox](../src/lib/communicator/inbox.rb) defines the shared account, conversation and message types. [Connections](../src/lib/communicator/connections.rb) routes each service to the selected client. When a direct client is present, EGK excludes that service from the Beeper route.
3. [ThreadView](../src/lib/communicator/thread_view.rb) presents the conversation and handles keyboard navigation. It shares actions such as [selection](../src/lib/communicator/thread_selection.rb) and [attachment handling](../src/lib/communicator/thread_attachments.rb) across services. The client for each service determines which operations it can perform.

For example, [voice playback](../src/lib/communicator/voice_player.rb) applies one automatic playback preference to all three direct services. The decision depends on focus, the current message and any available transcript. Telegram's caption is separate from the transcript. [Telegram's media code](../src/lib/communicator/telegram_voice.rb) checks that the message still permits access, even when a local copy exists.

## Service boundaries

- [WhatsApp](../src/lib/communicator/whatsapp.rb) uses [whatsmeow](../bridge/whatsapp/).
- [Messenger](../src/lib/communicator/messenger.rb) uses [Messagix and a modified LibHermes](../bridge/messenger/). This integration is experimental.
- [Telegram](../src/lib/communicator/telegram.rb) uses [TDLib](../bridge/telegram/). Its session is temporary. [Session resumption](../src/lib/communicator/session_resume.rb) covers saved WhatsApp and Messenger sessions.
- [Beeper Desktop](../src/lib/communicator/beeper.rb) runs separately. Its route supports fewer operations. Keep direct-only actions out of menus and keyboard shortcuts for Beeper conversations.

The direct clients share [BridgePipe](../src/lib/communicator/whatsapp_pipe.rb). It starts a helper and exchanges JSON over private pipes. [The helper guide](../bridge/BUILDING.md) explains the separate audio channel used during some calls.

## Making a change

Put common behaviour in the shared Ruby code. Keep protocol-specific operations in the relevant client or helper. Check that the selected account and conversation still match when a background operation completes. Use [diagnostic events](../src/lib/communicator/diagnostics.rb) to record the operation, stage and outcome without logging message contents or credentials.

See [Testing](testing.md) for checks with simulated services and [Building](BUILDING.md) for the signed package workflow.

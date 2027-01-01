# Elten Global Communicator

Elten Global Communicator (EGK) brings WhatsApp, Telegram and Messenger into Elten. Use the same keyboard commands to read conversations, send messages and play recordings across services. You can also keep an eye on unread conversations from Elten’s home screen.

**Public beta · 0.6.61** · [What changed](CHANGELOG.md) · [English user guide](docs/user-guide/en.md) · [Instrukcja po polsku](docs/user-guide/pl.md)

## Install and connect

1. Open the **Program centre** in Elten 3 and find **Elten Global Communicator**. Install the beta for your platform. If you already use a closed test build, save any important cached files before updating.
2. Open **Elten Global Communicator** from Elten’s main menu. In **Settings**, choose a service and a connection method. Follow the prompts for that service.
3. Open a conversation. Press **F1** to hear the available shortcuts, **Space** to play a voice message and **Tab** to move to the attachments or reply field.

EGK requires Elten API 3.0.5 or later. It runs on Windows x64 and ARM64, macOS 26 or later on Apple silicon, and experimentally on Linux x64 and ARM64. Linux requires glibc 2.34 or later, `secret-tool` and a Secret Service provider. The interface is available in English and Polish.

## What to expect

EGK is an unofficial client. Direct connections use whatsmeow for WhatsApp, TDLib for Telegram and Messagix for Messenger. **Messenger support is experimental.** The Telegram session is temporary. You will need to sign in again after closing Elten. The official EGK build includes the Telegram application registration.

You can exchange text and voice messages, photos, videos and files, play the audio track of a video and manage conversations. Available actions depend on the service. Only WhatsApp voice calls have been tested successfully. Messenger calls may be silent.

Beeper Desktop is an optional alternative for each service. Through Beeper, EGK cannot make or receive calls, record or play voice messages, download or send files, or create polls. History may be incomplete. Muting in Beeper may leave notifications active in the original app.

## Help improve EGK

- [Read the reporting guide](docs/reporting.md) and [search existing issues](https://github.com/Ar-Anaviel/elten-global-communicator/issues?q=is%3Aissue).
- [Report a bug, propose a change or request a new feature](https://github.com/Ar-Anaviel/elten-global-communicator/issues/new/choose).
- [Report a security concern privately](SECURITY.md).
- [Contribute code, tests or translations](CONTRIBUTING.md).

## Developer documentation

- [How the application and its service modules fit together](docs/architecture.md)
- [Run the tests from a source checkout](docs/testing.md)
- [Build from Git or recover sources from an installer](docs/from-source.md)
- [Build the Go helpers](bridge/BUILDING.md) and [work with TDLib and NTgCalls](bridge/telegram/BUILDING.md)

## Licence

EGK uses the [GNU General Public License, version 3 only](LICENSE). The Messenger helper uses the GNU AGPL version 3. See [licensing and third-party notices](LICENSE.md) for the scope of each licence.

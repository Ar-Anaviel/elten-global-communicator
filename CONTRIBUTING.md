# Contributing to Elten Global Communicator

Start with the [architecture](docs/architecture.md) and the [reporting guide](docs/reporting.md). Before writing a fix, check existing issues, pull requests and the current main branch. For a larger proposal, describe the user’s task and discuss the approach first.

## Make the change

- Keep a pull request focused. Prefer Elten’s controls, keyboard conventions and built-in file tree. Check focus, spoken feedback and the route back to the original selection.
- Share behaviour that is the same across services. Keep protocol differences explicit. Keep accounts, sessions, media and drafts separate.
- Keep secrets out of source, logs, tests and screenshots. Use synthetic data for examples. Describe any new network destination, permission, persistent data or third-party dependency.
- Use UTF-8 without a byte order mark. Write user-facing text in English and update the Polish entries in [language.rb](src/lib/communicator/language.rb). Keep placeholders and keyboard shortcuts consistent.
- For a user-visible change, update [the change log](CHANGELOG.md) and the in-app [release history](src/lib/communicator/release_history.rb). Explain what the user can now do.

## Check the result

Follow the [testing guide](docs/testing.md). Include a regression test when appropriate. For shared code, check each affected integration, unsupported operations and simultaneous accounts. Report the exact commands, platform and results, including what you could not test.

If you use an AI assistant, review the complete diff, understand the code and verify the behaviour yourself. You are responsible for the submitted change.

Open a pull request in English and link the relevant issue. See [the licence notice](LICENSE.md) for the terms applicable to each component. For sensitive reports use [the private reporting route](SECURITY.md).

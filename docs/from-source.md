# Working from source

## Start with Git

Clone [https://github.com/Ar-Anaviel/elten-global-communicator](https://github.com/Ar-Anaviel/elten-global-communicator) and check out the version you want to work on. The first public source tag is `v0.6.58`. The repository includes the editable Ruby code, Go modules, tests, build tools, notices and source recipes. The Telegram registration in this checkout is an empty template.

You can [run the source tests](testing.md) without a signed installer. Use a separate working directory and keep any working copy of Elten’s user data outside it.

## Prepare a local build

1. Check the target and version in [the manifest](../src/__app.rb). Use a matching release of the native components. The project keeps binary hashes in the platform metadata and [build ledger](../tools/bridge_builds.json).
2. For the original binaries, extract the `bin/<target>` directory from the matching signed EGK installer to `src/bin/<target>`. Keep the notices. The Windows update check also needs the helpers for the build host. Alternatively, rebuild the helpers using [the Go build guide](../bridge/BUILDING.md) and the [Telegram guide](../bridge/telegram/BUILDING.md), then review the resulting hashes and notices.
3. Use a trusted Elten 3 source tree, Ruby, Git and the dependencies in [Testing EGK](testing.md). The build uses Elten’s signing tools. You need your own Elten developer certificate and signing key. Keep them outside the checkout.
4. For a build without a publisher registration, leave `EGK_TELEGRAM_FILE` and `EGK_TELEGRAM_DISTRIBUTION` unset. You can test Telegram with your own application registration. Never commit application parameters or personal sign-in details.
5. Follow [Modify and build](BUILDING.md#modify-and-build), including the syntax and installation checks. If you modify the Go source, stage the intended inputs before building. The packager compares tracked inputs against the source tree.

## Start with an installer

The [recovery instructions](BUILDING.md#recover-the-editable-application-sources) explain how to combine a signed application with the source archives from the same package. Use an empty working directory. Running recovery inside a source checkout would collide with the source files already present there.

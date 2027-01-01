# Testing EGK

Run the Ruby tests from the repository root in a standalone Ruby process. The suite simulates Elten and the messaging services. You do not need an account, signing key, microphone or camera. Some file handling tests create hard links in a temporary directory.

## From a source checkout

Use Ruby 4.0 with Minitest, rubyzip and Prism. The packaging tools also use zstd-ruby. The following combination was tested on Windows x64.

```text
gem install minitest:6.0.0 rubyzip:3.7.0 zstd-ruby:2.0.10
ruby -rprism -e "puts Prism::VERSION"
```

The repository omits compiled helpers and native libraries. Exclude the four tests that inspect those files when working from a fresh checkout. Run this command in PowerShell or a POSIX shell.

```sh
ruby -Itests tests/run.rb --exclude '/test_platform_packages_keep_one_identity_and_only_the_required_assets|test_ntgcalls_matches_architecture_and_ships_target_notices|test_package_has_separate_verified_telegram_binaries|test_mac_declared_platform_and_mach_o_binary/'
```

To investigate a failure, add `--seed` followed by the seed printed by Minitest. To run a smaller group, select a test class or method. For example, these checks cover playback and publication using a simulated server.

```sh
ruby -Itests tests/run.rb --name '/PlaybackTest|PublicBetaTest/'
```

## With native files

For the full Ruby suite, use the matching signed installers for all five targets. Extract each one separately. Copy its `bin/<target>` files to `src/bin/<target>` while preserving the directory structure and existing licence notices. Use a Git checkout so the build tests can verify the tracked helper sources.

```sh
ruby -Itests tests/run.rb
```

The additional tests check the five platform packages, Windows NTgCalls libraries and notices, Telegram binaries and the WhatsApp executable for Apple Silicon. Passing them on one host does not verify playback or calls on other operating systems.

See [Building](BUILDING.md) for signing and isolated installation checks, [the Go helper guide](../bridge/BUILDING.md) for the WhatsApp voice overlay and [the Telegram guide](../bridge/telegram/BUILDING.md) for TDLib and NTgCalls.

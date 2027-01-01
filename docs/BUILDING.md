# Rebuilding Elten Global Communicator

The EGK application and its original build tools use GNU GPL version 3 only. Read [LICENSE.md](../LICENSE.md), the full text in `licenses/gpl3.txt` and the component notices in the installer. Preserve these files when redistributing. The application, its Go helpers and the native libraries have separate build instructions.

## Recover the editable application sources

Use the signed `.eltsetup` for the target you want to rebuild. Work in a new directory outside the live Elten installation. Use a trusted Elten 3 source checkout from [https://github.com/dawidpieper/elten3](https://github.com/dawidpieper/elten3) with its signing roots and Ruby environment. The build uses Ruby 4.0, rubyzip 3.7, zstd-ruby and Git.

1. Open the installer as a ZIP and unpack it to a separate directory. Keep its `.eltenapp`, `bin` and `licenses` together. Use files from the same package throughout.
2. Extract `licenses/egk-source.zip` and `licenses/egk-bridges.zip` into the new working directory. Both contribute files to `tools`. Keep the paths intact. The application archive contains this guide, the build tools, `RUBY-SHA256` and the original templates for the manifest, the source catalogue and the blank Telegram registration.
3. From the working directory run `ruby tools/application_sources.rb ELTEN_SOURCE PACKAGE.eltenapp`. Replace the arguments with the paths to the Elten source checkout and the unpacked application file. The tool reads the embedded Ruby files through Elten's package reader, checks the file list and SHA-256 values, and restores the remaining files under `src/lib/communicator`. It keeps all three templates intact. It refuses to overwrite existing files. No login is involved.
4. Copy the unpacked `bin` directory to `src/bin`. Copy the text files from the unpacked `licenses` directory to `src/licenses`. For Windows, copy `licenses/telegram-recipe.zip` there too. The builder regenerates the other two ZIPs. Windows hosts also need the helper files for the host architecture to run the Windows update test.
5. Initialise a local Git repository here, review the extracted sources and stage `bridge`, `tools/voice` and `tools/voice_overlay.rb`. The bridge packager compares the tracked inputs with its file list. Keep local credentials, signing files and user data outside this tree.

## Modify and build

Edit the restored Ruby files in UTF-8. For a local build leave `EGK_TELEGRAM_FILE` and `EGK_TELEGRAM_DISTRIBUTION` unset. Use your own identity, application registration and signing credentials for independent distribution. The publisher's signing key is never needed. The Telegram installer settings are handled by `tools/telegram_credentials.rb`.

To rebuild helpers, follow [bridge/BUILDING.md](../bridge/BUILDING.md) and [bridge/telegram/BUILDING.md](../bridge/telegram/BUILDING.md). The source archive includes the exact Go module files, overlays and patches. Use `ruby tools/bridge_build.rb NEW_DIRECTORY` for the cross-platform build. Review the outputs, transfer the required executables to `src/bin`, update their SHA-256 values in `src/lib/communicator/*_build.rb` and use the new `tools/bridge_builds.json` ledger. Retain the matching notices.

For Telegram calls, Developer settings provide additional materials for the selected platform. Windows has a build recipe with pinned downloads and separate SDK prerequisites. See [the recipe guide](../tools/telegram-sources/windows.md). Changes to the version, bridge inputs or native libraries can require a new Windows recipe for both targets. Follow [the source preparation guide](../tools/telegram-sources/README.md). Linux and macOS have historical references only. The WebRTC source tree and its dependencies are incomplete in those materials.

Check syntax with Elten's program syntax checker before packaging. Use your own Elten developer certificate and signing key. Specify **one** target matching the unpacked package, for example `windows-x64`, `windows-arm64`, `osx-arm64`, `linux-x64` or `linux-arm64`. From the working directory run

```text
ruby tools/build.rb ELTEN_SOURCE CERTIFICATE KEY TARGET
```

The builder checks the native inputs, reconstructs the source archives and catalogue, signs the application and verifies the resulting package in `Builds`. For a separate installation check run `ruby tools/check_upgrade.rb ELTEN_SOURCE NEW.eltsetup`. To test replacement, insert the earlier installer for that target before the new one. The check uses a temporary installation and synthetic data.

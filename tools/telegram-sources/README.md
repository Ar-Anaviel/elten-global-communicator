# Telegram source archive tools

These are maintainer tools. Elten installs and runs the packaged Windows helpers without invoking Ruby, Go or CMake from this directory. Developers can opt into a separate download from the settings page.

After updating the manifest, bridge, build recipes or native libraries, regenerate the small Windows input archive with `ruby tools/source_delivery.rb D:\sdk-work`. This requires reviewed local inputs and the same Go cache as the standalone checks below. Inspect the archive and commit it with the matching release. The installer builder verifies the version, both Windows build numbers, binary pins, bridge inputs, developer instructions and upstream digests. It binds the local archives and download catalogue to the signed client. It excludes the recipe from other platforms.

Run `ruby tools/check_source_delivery.rb D:\sdk-work --fetch` to test actual downloads explicitly. This contacts upstream providers and uses temporary files. Windows builds reconstruct the checked collection. Other builds provide partial historical references only. The client never extracts or executes downloads. Do not release historical binaries on the strength of a successful download check.


Use Ruby 4 with rubyzip 3.7, Git and a trusted local input directory. The exact layout and SHA-256 digests are in `inputs.rb` and `recipes.rb`. Set `GOMODCACHE` to an existing reviewed cache containing the two modules pinned by the helper. No script here fetches or installs tools. The input directory can contain other files. Only named, checked inputs are copied.

Run these commands from the EGK repository root. Replace the sample path with your private working directory.

```powershell
ruby tools/telegram-sources/test.rb
ruby tools/telegram_sources.rb check D:\sdk-work
ruby tools/telegram_sources.rb trial D:\sdk-work
ruby tools/telegram_sources.rb verify D:\sdk-work D:\sdk-work\sources\<generated-trial-name>.zip
```

`check` stops on pending work. A trial tolerates the outstanding items printed in its profile but still rejects missing or altered required inputs. Trial ZIPs stay under the input directory. Never distribute them as completed sources. The optional `--legacy` selects the archived Windows x64 0.6.40 bridge. Its separate outstanding items must be resolved before release.

After review, native builds for both architectures, matching pin and licence updates, a clean bridge commit, and a rebuild test of the extracted sources, run `create` instead of `trial`. The output is placed in `Builds`. Run `verify` with that ZIP and the same inputs. Verification reconstructs the expected entries from this checkout and input directory, including the build numbers and outstanding items. A different checkout or different release inputs can invalidate verification.

Match the binary SHA-256 values in `profile.json` against the extracted installer files and publish the source ZIP digest independently. Keep the corresponding archive available for the applicable distribution period. Separate legal and release review is still required. These tools do not sign, publish, modify installations or grant any rights to the EGK Ruby application.

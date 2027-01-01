# Historical EGK 0.6.40 Windows x64, build 70

This is an incomplete private reconstruction. It is not a release or a substitute for confirmed corresponding source. No prebuilt native libraries or CI products are included. Users of EGK do not need this archive to install the application.

## What was checked

The Go sources, build instructions and NTgCalls notices are from the actual installer identified by the digest in `profile.json`. The library and helper digests were checked against that installer. The historical instructions in `README.md` and `bridge/telegram/BUILDING.md` describe the standalone helper and updating its DLL digest in a private working copy.

The original NTgCalls 3.0.7 is identified by [https://github.com/pytgcalls/ntgcalls/releases/tag/v3.0.7](https://github.com/pytgcalls/ntgcalls/releases/tag/v3.0.7). Its Windows DLL from 12 November 2026 used a static OpenH264 build, FFmpeg with AVC and HEVC decoders, and Opus. The external codec configuration introduced in later EGK builds cannot reproduce it.

The archive contains NTgCalls sources, the FFmpeg 9.0.2 release tarball and detached signature, Opus 1.6.1 and Boost 1.92.0 source archives, nv-codec-headers 13.1.15.0, and the original OpenH264 2.7.0 files needed for a Meson build with `-Dtests=disabled`. That subset omits media test vectors, examples for mobile build systems and unused Windows project resources. Preserve the licence in `upstream/openh264/LICENSE`.

The FFmpeg release signature checked against key `FCF986EA15E6E293A5644F10B4322F04D67658D8` listed at [https://ffmpeg.org/download.html](https://ffmpeg.org/download.html). All 10,398 files common to the unpacked release and the Git tree [https://github.com/FFmpeg/FFmpeg/tree/946fcce07b6dcd0331c8cc609192aeff5e1924f8](https://github.com/FFmpeg/FFmpeg/tree/946fcce07b6dcd0331c8cc609192aeff5e1924f8) matched their Git blob identifiers. The tarball adds `VERSION`. This check does not establish which exact source tree was used to generate the original third-party binary.

## Native build reconstruction

Use the immutable references and archive hashes in `vendor-inputs.json`. This inventory includes reference scripts kept separately for licensing review. Treat the scripts as historical evidence. They download mutable external inputs and must not be executed without review and a pinned offline environment.

1. For the FFmpeg candidate, use [https://github.com/pytgcalls/ffmpeg/actions/runs/43064990942](https://github.com/pytgcalls/ffmpeg/actions/runs/43064990942) from 11 November. Its Windows job used Windows Server 2022 and Visual Studio 2022. The current tag v9.0.2 refers to a later recipe. Compare [https://github.com/pytgcalls/ffmpeg/compare/cdd7483ab2e5d506cb57976f199b64f9667fe175...b2667b81457821728c1c24ac57b6ccbe0053157a](https://github.com/pytgcalls/ffmpeg/compare/cdd7483ab2e5d506cb57976f199b64f9667fe175...b2667b81457821728c1c24ac57b6ccbe0053157a). The historical job is a candidate based on dates and configuration. Its exact connection to the vendor DLL requires confirmation.
2. The Windows build uses static Opus, nv-codec-headers and FFmpeg targeting win64 with MSVC. Review the dated FFmpeg feature list, including MP3 and WMA decoders. Use the static OpenH264 Meson configuration for x86-64, the static MSVC runtime, NASM and the vendor's x86 assembly and AVX2 adjustments. Never replace the separate binary downloaded from Cisco with this historical build.
3. Use WebRTC m157.8103.4.1 and the Boost 1.92.1 build recipe for Boost sources 1.92.0. The WebRTC source checkout and third-party tree are external. The dated build-toolkit revision is inferred from upstream history. The original jobs retrieved scripts from a moving branch and the exact compiler environment is unconfirmed.
4. The upstream NTgCalls CMake build resolves binary dependencies by versioned URLs. To relink, replace those downloads in an isolated checkout with the corresponding local outputs before building the shared C target. Compare exports and structures to the helper's ABI and follow the standalone helper instructions. This archive does not establish that the exact original native binary can be reproduced.

Do not post the archive or historical CI products until distribution conditions have been checked. The Cisco-provided binary terms do not cover the historical static OpenH264 build.

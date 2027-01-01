"""Build a standalone TDLib release candidate on Apple Silicon. Never install it."""

import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import platform
import shlex
import shutil
import struct
import subprocess
import tempfile


TD = "1.8.73"
REV = "61f2c63ee8aa0020f00d1d937b3eefb47a466767"
SSL = "3.5.10"
ZLIB = "1.4"
GPERF = "3.3"
ELTEN_MACOS = 26
DYLIB = "libtdjson.dylib"
EXPORTS = ("td_create_client_id", "td_send", "td_receive", "td_execute")
SOURCES = {
    f"td-{REV}": (
        f"https://github.com/tdlib/td/archive/{REV}.tar.gz",
        "fcd5f5b6662615df385de420097a368845db6fbd50665c18061756dbf948bee1"),
    f"openssl-{SSL}": (
        f"https://github.com/openssl/openssl/releases/download/openssl-{SSL}/openssl-{SSL}.tar.gz",
        "809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"),
    f"zlib-{ZLIB}": (
        f"https://zlib.net/fossils/zlib-{ZLIB}.tar.gz",
        "02dd159783677a749c04adbdd02b55b8a2bcc7e054f51b76b549199a916ad584"),
    f"gperf-{GPERF}": (
        f"https://ftp.gnu.org/gnu/gperf/gperf-{GPERF}.tar.gz",
        "fd87e0aba7e43ae054837afd6cd4db03a3f2693deb3619085e6ed9d8d9604ad8"),
}


def sources(work, local):
    """Verify every archive in the private workspace before unpacking anything."""
    for name, (url, digest) in SOURCES.items():
        archive = work / (name + ".tar.gz")
        if local:
            shutil.copyfile(local / archive.name, archive)
        else:
            subprocess.run(["curl", "--disable", "--proto", "=https", "--proto-redir",
                            "=https", "--fail", "--location", "--max-time", "300",
                            "--output", archive, url], check=True)
        if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
            raise ValueError(f"SHA-256 mismatch for {archive.name}")
        print(f"{digest}  {archive.name}", flush=True)


def inspect(data):
    """Static checks, also usable on Windows. Do not load an external binary."""
    if len(data) < 32:
        raise ValueError("Missing Mach-O header")
    magic, cpu, subtype, kind, count, size = struct.unpack_from("<6I", data)
    if (magic, cpu, subtype, kind) != (0xfeedfacf, 0x100000c, 0, 6):
        raise ValueError("Expected a thin Mach-O dylib for ARM64")
    off, end = 32, 32 + size
    if end > len(data):
        raise ValueError("Truncated load commands")
    deps, ids, targets = [], [], []
    signed = False
    for _ in range(count):
        if off + 8 > end:
            raise ValueError("Missing load command")
        cmd, length = struct.unpack_from("<II", data, off)
        if length < 8 or length % 8 or off + length > end:
            raise ValueError("Invalid load command")
        if cmd in (12, 13):  # LC_LOAD_DYLIB, LC_ID_DYLIB
            start = struct.unpack_from("<I", data, off + 8)[0] if length >= 24 else 0
            if not 24 <= start < length:
                raise ValueError("Invalid library name")
            (ids if cmd == 13 else deps).append(data[off + start:off + length].split(b"\0")[0])
        elif (cmd & 0x7fffffff) in (0x18, 0x1c, 0x1f, 0x20, 0x23):
            raise ValueError("Unexpected additional library or runtime search path")
        elif cmd == 0x32 and length >= 24:  # LC_BUILD_VERSION
            targets.append(struct.unpack_from("<II", data, off + 8))
        elif cmd == 0x1d and length == 16:  # macOS verifies the signature later.
            pos, n = struct.unpack_from("<II", data, off + 8)
            signed = end <= pos and n > 0 and pos + n <= len(data)
        off += length
    if (off != end or len(targets) != 1 or targets[0][0] != 1
            or not (11 << 16) <= targets[0][1] <= (ELTEN_MACOS << 16) or not signed):
        raise ValueError(f"Expected a signed macOS dylib compatible with macOS {ELTEN_MACOS}.0")
    system = [b"/usr/lib/libSystem.B.dylib", b"/usr/lib/libc++.1.dylib"]
    if ids not in ([b"@rpath/libtdjson.dylib"], [f"@rpath/libtdjson.{TD}.dylib".encode()]) or sorted(deps) != system:
        raise ValueError(f"Unexpected install name or dependencies: {ids}, {deps}")
    if b"OpenSSL 3.6.5 " in data or b"\x001.3.2\0" in data:
        raise ValueError("Obsolete OpenSSL or zlib version found")
    required = [f"OpenSSL {SSL} ", f"{ZLIB}\0", "4.6.1\0", f"{TD}\0", f"{REV}\0"]
    required.extend(f"_{fn}\0" for fn in EXPORTS)
    for marker in required:
        if marker.encode() not in data:
            raise ValueError(f"Missing library marker: {marker!r}")


def native_test(path):
    # Only for a locally built artifact, never for --check-library input.
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", path], check=True)
    lib = ctypes.CDLL(str(path))
    for symbol in EXPORTS:
        getattr(lib, symbol)
    lib.td_execute.argtypes = [ctypes.c_char_p]
    lib.td_execute.restype = ctypes.c_char_p
    for option, expected in (("version", TD), ("commit_hash", REV)):
        query = {"@type": "getOption", "name": option}
        result = json.loads(lib.td_execute(json.dumps(query).encode()))
        if result.get("@type") != "optionValueString" or result.get("value") != expected:
            raise ValueError(f"TDLib returned an unexpected {option}")


def build(work, jobs):
    cmake = shutil.which("cmake")
    if not cmake:
        raise ValueError("Install CMake 3.24 or newer")
    env = {"HOME": str(work), "TMPDIR": str(work), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
           "LC_ALL": "C", "MACOSX_DEPLOYMENT_TARGET": f"{ELTEN_MACOS}.0"}
    version = subprocess.check_output([cmake, "--version"], env=env, text=True).split()[2]
    if tuple(map(int, version.split(".")[:2])) < (3, 24):
        raise ValueError("Install CMake 3.24 or newer")

    def run(cwd, *args):
        subprocess.run(args, cwd=cwd, env=env, check=True)

    run(work, "xcrun", "--sdk", "macosx", "--show-sdk-version")
    for name in SOURCES:
        run(work, "tar", "-xzf", name + ".tar.gz")
    gperf, ssl, zlib, td = (work / f"gperf-{GPERF}", work / f"openssl-{SSL}",
                            work / f"zlib-{ZLIB}", work / f"td-{REV}")
    parallel = f"-j{jobs}"
    run(gperf, "./configure", "--prefix=" + str(work / "private"))
    run(gperf, "make", parallel)
    run(ssl, "perl", "Configure", "darwin64-arm64-cc", "no-shared", "no-module",
        "no-dso", "no-tests", "no-apps", "no-autoload-config", "--libdir=lib")
    run(ssl, "make", parallel, "build_libs")
    run(zlib, "./configure", "--static")
    run(zlib, "make", parallel, "libz.a")
    output = work / "build"
    run(work, cmake, "-S", td, "-B", output, "-G", "Unix Makefiles",
        "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_OSX_ARCHITECTURES=arm64",
        f"-DCMAKE_OSX_DEPLOYMENT_TARGET={ELTEN_MACOS}.0", "-DBUILD_TESTING=OFF",
        "-DCMAKE_SKIP_RPATH=ON", f"-DTD_GIT_COMMIT_HASH={REV}",
        f"-DGPERF_EXECUTABLE:FILEPATH={gperf}/src/gperf",
        "-DOPENSSL_USE_STATIC_LIBS=TRUE", f"-DOPENSSL_INCLUDE_DIR={ssl}/include",
        f"-DOPENSSL_CRYPTO_LIBRARY={ssl}/libcrypto.a", f"-DOPENSSL_SSL_LIBRARY={ssl}/libssl.a",
        "-DZLIB_USE_STATIC_LIBS=TRUE", f"-DZLIB_INCLUDE_DIR={zlib}",
        f"-DZLIB_LIBRARY_RELEASE={zlib}/libz.a")
    link = (output / "CMakeFiles/tdjson.dir/link.txt").read_text(encoding="utf-8")
    inputs = {(output / arg).resolve() for arg in shlex.split(link) if arg.endswith(".a")}
    if not {ssl / "libcrypto.a", ssl / "libssl.a", zlib / "libz.a"} <= inputs:
        raise ValueError("TDLib did not select the pinned static libraries")
    run(work, cmake, "--build", output, "--target", "tdjson", "--parallel", str(jobs))
    path = work / DYLIB
    shutil.copyfile(output / DYLIB, path)
    run(work, "xcrun", "strip", "-x", path)
    run(work, "xcrun", "install_name_tool", "-id", "@rpath/" + DYLIB, path)
    run(work, "codesign", "--force", "--sign", "-", "--timestamp=none", path)
    inspect(path.read_bytes())
    native_test(path)
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check-sources", action="store_true")
    mode.add_argument("--check-library", type=Path, help="Static inspection only")
    mode.add_argument("--output", type=Path, help="Build into a new candidate directory")
    parser.add_argument("--sources", type=Path, help="Use local .tar.gz files, without downloads")
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    if args.check_library:
        data = args.check_library.read_bytes()
        inspect(data)
        print(f"Static checks only: {hashlib.sha256(data).hexdigest()}  {args.check_library}")
        return
    if args.output:
        if (platform.system() != "Darwin" or platform.machine() != "arm64"
                or int(platform.mac_ver()[0].split(".")[0]) < ELTEN_MACOS):
            parser.error(f"Build requires native ARM64 macOS {ELTEN_MACOS} or newer")
        if args.jobs < 1 or args.output.exists() or not args.output.parent.is_dir():
            parser.error("Use a new directory within an existing folder and positive --jobs")
    with tempfile.TemporaryDirectory(prefix="egk-td-", dir="/private/tmp" if args.output else None) as tmp:
        work = Path(tmp)
        sources(work, args.sources)
        if args.output:
            path = build(work, args.jobs)
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            args.output.mkdir(mode=0o700)
            dest = args.output / DYLIB
            shutil.copyfile(path, dest)
            dest.chmod(0o644)
            print(f"{digest}  {dest}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))

"""Offline tests, no native code loading. Run python3 -B tools/test_build_telegram_macos.py."""

import hashlib
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

import build_telegram_macos as build


def library(*, arch=0x100000c, target=14, extra=b"", signed=True, name=b"@rpath/libtdjson.dylib"):
    def dylib(command, name):
        size = (24 + len(name) + 1 + 7) & ~7
        return struct.pack("<6I", command, size, 24, 0, 0, 0) + name.ljust(size - 24, b"\0")

    commands = [
        struct.pack("<6I", 0x32, 24, 1, target << 16, 0, 0),
        dylib(13, name),
        dylib(12, b"/usr/lib/libc++.1.dylib"),
        dylib(12, b"/usr/lib/libSystem.B.dylib")
    ]
    if extra:
        commands.append(extra)
    if signed:
        commands.append(struct.pack("<4I", 0x1d, 16, 32 + sum(map(len, commands)) + 16, 1))
    payload = (f"\0OpenSSL {build.SSL} 1 Dec 2026\0{build.ZLIB}\0{build.TD}\0{build.REV}\0"
               "4.6.1\0_td_create_client_id\0_td_send\0_td_receive\0_td_execute\0").encode()
    header = struct.pack("<8I", 0xfeedfacf, arch, 0, 6, len(commands), sum(map(len, commands)), 0, 0)
    return header + b"".join(commands) + payload


class TelegramMacTests(unittest.TestCase):
    def test_static_inspection_never_loads_code(self):
        with patch.object(build.ctypes, "CDLL", side_effect=AssertionError):
            for minimum in (14, 15, 26):
                build.inspect(library(target=minimum))

    def test_deployment_and_malformed_commands(self):
        for data in (b"", library(arch=0x1000007), library(signed=False), library(target=27), library(target=0),
                     library(extra=b"\0" * 8), library()[:40]):
            with self.subTest(data=data[:60]), self.assertRaises(ValueError):
                build.inspect(data)

    def test_exact_versioned_install_name_only(self):
        build.inspect(library(target=15, name=f"@rpath/libtdjson.{build.TD}.dylib".encode()))
        with self.assertRaises(ValueError):
            build.inspect(library(name=b"@rpath/libtdjson.1.8.72.dylib"))
        with self.assertRaises(ValueError):
            build.inspect(library(name=b"/tmp/libtdjson.dylib"))

    def test_unexpected_dynamic_import_or_search_path(self):
        for data in (library().replace(b"libSystem", b"libcrypto"),
                     library(extra=struct.pack("<4I", 0x8000001c, 16, 12, 0))):
            with self.assertRaises(ValueError):
                build.inspect(data)

    def test_old_dependencies_or_foreign_revision_and_missing_api(self):
        for old in (b"OpenSSL 3.6.5 ", b"\x001.3.2\0"):
            with self.assertRaisesRegex(ValueError, "Obsolete"):
                build.inspect(library() + old)
        for marker in (build.SSL, build.ZLIB, build.REV, build.TD, "4.6.1", "_td_execute"):
            with self.subTest(marker=marker), self.assertRaisesRegex(ValueError, "marker"):
                build.inspect(library().replace(marker.encode(), b"?"))

    def test_offline_hash_verification(self):
        digest = hashlib.sha256(b"known").hexdigest()
        with tempfile.TemporaryDirectory() as tmp, patch.object(build, "SOURCES", {"td": ("", digest)}), \
                patch.object(build.subprocess, "run", side_effect=AssertionError):
            work = Path(tmp) / "work"
            work.mkdir()
            file = Path(tmp) / "td.tar.gz"
            file.write_bytes(b"known")
            build.sources(work, file.parent)
            file.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                build.sources(work, file.parent)


if __name__ == "__main__":
    unittest.main()

"""The helper in front of a person's own status line, built from App/Sources and run with made-up input.
It gets no folder, so it can't find a running Soltro, and it reads no settings."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import orbit_work

SOURCES = Path(__file__).resolve().parent.parent / "App/Sources"
MORE_THAN_A_SOCKET_HOLDS = 9 << 20  # macOS stops at 8 MB (kern.ipc.maxsockbuf)


class StatusLineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        folder = tempfile.TemporaryDirectory(dir=orbit_work.builds())
        cls.addClassCleanup(folder.cleanup)
        work = Path(folder.name)
        (work / "main.swift").write_text("ClaudeHelper.run(arguments: CommandLine.arguments, folder: nil)\n")
        cls.helper = work / "helper"
        built = subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "6", "-module-cache-path", work / "modules",
                                work / "main.swift", *(SOURCES / f"{name}.swift" for name in
                                ("ChatMessage", "ChatChannel", "ClaudeMessage", "ClaudeInput", "ClaudeHelper")),
                                "-o", cls.helper], capture_output=True, text=True)
        if built.returncode:
            raise AssertionError(built.stderr)

    def line(self, command, size):
        start = b'{"session_id":"one","more":"'
        said = start + b"x" * (size - len(start) - 2) + b'"}'
        done = subprocess.run([self.helper, "orbit-status", command], input=said, env={**os.environ, "MADE_UP": "mine"}, capture_output=True, timeout=30)
        return said, done

    def test_it_gets_all_of_the_input(self):
        for size in (100, 100_000, MORE_THAN_A_SOCKET_HOLDS):
            with self.subTest(size=size):
                said, done = self.line("/usr/bin/shasum -a 256", size)
                self.assertEqual(done.stdout.split()[:1], [hashlib.sha256(said).hexdigest().encode()])

    def test_one_that_never_reads_still_ends(self):
        for size in (100, MORE_THAN_A_SOCKET_HOLDS):
            with self.subTest(size=size):
                _, done = self.line("echo $MADE_UP; echo wrong >&2; exit 3", size)
                self.assertEqual((done.stdout, done.stderr, done.returncode), (b"mine\n", b"wrong\n", 3))


if __name__ == "__main__":
    unittest.main()

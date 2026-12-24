"""What the check by hand counts, and what it leaves on the clipboard. Made-up stores and private pasteboards only."""
import contextlib
import io
import os
import sqlite3
import subprocess
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

import day_guard
import hand_check
import own_clip
import prepare_test_copy


def store(folder, clips, files):
    (folder / "blobs").mkdir(parents=True)
    with contextlib.closing(sqlite3.connect(folder / "orbit.sqlite")) as connection, connection:
        connection.execute("CREATE TABLE item (id TEXT)")
        connection.executemany("INSERT INTO item VALUES (?)", [(str(n),) for n in range(clips)])
    for number in range(files):
        (folder / f"blobs/{number}").write_text("made up")


class KeptTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()
        self.enterContext(patch.dict(os.environ, HOME=str(self.home)))
        self.copy = self.home / prepare_test_copy.FOLDER / "home/Library/Application Support/Orbit"
        store(self.home / "Library/Application Support/Orbit", 9, 8)  # stands for the real history

    def test_it_counts_the_clips_and_files_of_the_test_copy_never_the_real_history(self):
        store(self.copy, 3, 2)
        self.assertEqual(hand_check.kept(), (3, 2))
        (self.copy / "blobs/new").write_text("made up")
        self.assertEqual(hand_check.kept(), (3, 3))

    def test_without_files_it_is_zero_and_without_a_store_an_error(self):
        with self.assertRaises(sqlite3.Error):
            hand_check.kept()
        store(self.copy, 1, 0)
        (self.copy / "blobs").rmdir()
        self.assertEqual(hand_check.kept(), (1, 0))

    def test_the_store_can_not_be_written_through_it(self):
        store(self.copy, 1, 0)
        real, tried = sqlite3.connect, []

        def connect(*arguments, **options):
            connection = real(*arguments, **options)
            with self.assertRaisesRegex(sqlite3.OperationalError, "readonly"):
                connection.execute("INSERT INTO item VALUES ('x')")
            tried.append(1)
            return connection
        with patch.object(hand_check.sqlite3, "connect", connect):
            self.assertEqual(hand_check.kept(), (1, 0))
        self.assertEqual(tried, [1])


class PrivateTests(unittest.TestCase):
    def judge(self, keeps, delay):
        """An Orbit that keeps a copy `delay` seconds after it was made."""
        clock, clips = [0], []
        out = io.StringIO()

        def write(text, mark=("", "")):
            if keeps(mark):
                clips.append(clock[0] + delay)
        with contextlib.redirect_stdout(out):
            code = hand_check.private(write, lambda: (sum(at <= clock[0] for at in clips), 0),
                                      lambda seconds: clock.__setitem__(0, clock[0] + seconds))
        return code, out.getvalue()

    def test_it_looks_only_after_a_slow_orbit_has_looked_too(self):
        slowest = 2 * 1.2 + 1  # every 2 seconds with a fifth of tolerance, and the storing
        self.assertEqual(self.judge(lambda mark: not mark[0], slowest)[0], 0)
        code, text = self.judge(lambda mark: True, slowest)
        self.assertEqual((code, text.count("FAIL, it was kept")), (1, 5))

    def test_the_ignored_app_is_one_that_the_test_copy_really_ignores(self):
        listed = prepare_test_copy.settings()["ignoredApps"]
        self.assertIn(hand_check.KINDS["from an ignored app"][1], listed)

    def test_a_failed_write_is_never_taken_for_nothing_kept(self):
        for code, said in ((0, "failed\n"), (1, "written\n"), (0, "")):
            with self.subTest((code, said)), self.assertRaises(hand_check.Refused):
                hand_check.write("made up", run=lambda *_, **__: subprocess.CompletedProcess([], code, said, ""))


class LeftOverTests(unittest.TestCase):
    """main() with a private pasteboard in the place of the clipboard."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.note, self.board = Path(temporary.name) / "note", "orbit-hand-kept-" + uuid.uuid4().hex
        write, look, empty = hand_check.write, own_clip.look, own_clip.empty
        copy = str(Path.home() / prepare_test_copy.FOLDER / prepare_test_copy.APP_NAME / "Contents/MacOS/Orbit")
        for target, name, stand_in in (
                (day_guard, "executables", lambda: [copy]), (own_clip, "note", lambda: self.note),
                (hand_check, "write", lambda text, mark=("", ""), note="": write(text, mark, self.board, note=note)),
                (own_clip, "look", lambda: look(self.board)), (own_clip, "empty", lambda count: empty(count, self.board))):
            self.enterContext(patch.object(target, name, stand_in))
        self.look = lambda: look(self.board)["count"]
        self.write = lambda: write("something new", board=self.board)

    def start(self, private):
        with contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()), \
             patch.object(hand_check, "private", private):
            return hand_check.main(["private", "--owner-run"]), out.getvalue()

    def test_the_last_made_up_text_goes_also_after_control_c(self):
        for stopped in (False, True):
            def private(write):
                write("made up", ("org.nspasteboard.ConcealedType", ""))
                write("made up")
                self.held = self.look()
                self.assertEqual(own_clip.noted(self.note), self.held)
                if stopped:
                    raise KeyboardInterrupt
                return 0
            code, said = self.start(private)
            self.assertEqual((code, "It is empty now" in said), (130 if stopped else 0, True))
            self.assertGreater(self.look(), self.held)

    def test_a_clipboard_that_never_answers_is_said(self):
        def never():
            raise subprocess.TimeoutExpired("osascript", 20)
        with patch.object(own_clip, "look", never), contextlib.redirect_stderr(io.StringIO()) as err:
            hand_check.empty_own_clip(self.note)
        self.assertIn("Copy any word", err.getvalue())

    def test_something_copied_since_stays(self):
        def private(write):
            write("made up")
            self.write()
            self.held = self.look()
            return 0
        code, said = self.start(private)
        self.assertEqual((code, said, self.look()), (0, "", self.held))


if __name__ == "__main__":
    unittest.main()

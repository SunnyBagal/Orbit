"""The helpers for the checks by hand. Writes go to a private pasteboard or a stand-in, never to the clipboard."""
import contextlib
import io
import subprocess
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

import day_guard
import hand_check
import prepare_test_copy

COPY = str(Path.home() / prepare_test_copy.FOLDER / "Orbit Test Copy.app/Contents/MacOS/Orbit")
READ = """ObjC.import('AppKit'); function run(a) {
  const item = $.NSPasteboard.pasteboardWithName(a[0]).pasteboardItems.objectAtIndex(0);
  return item.types.js.map(t => t.js + '=' + item.stringForType(t).js).join('\\n'); }"""


class HandCheckTests(unittest.TestCase):
    def start(self, *arguments, running=(COPY,)):
        self.err, self.out = io.StringIO(), io.StringIO()
        with contextlib.redirect_stderr(self.err), contextlib.redirect_stdout(self.out), \
             patch.object(day_guard, "executables", return_value=list(running)), \
             patch.object(hand_check, "private", return_value=0) as self.private, \
             patch.object(hand_check.subprocess, "run", side_effect=AssertionError("started")):
            return hand_check.main(list(arguments))

    def test_nothing_is_written_without_the_start_word(self):
        self.assertEqual(self.start("private"), 2)
        self.private.assert_not_called()
        self.assertIn("Nothing was started", self.err.getvalue())

    def test_it_refuses_beside_your_own_orbit_or_without_the_copy(self):
        for running in ([], [day_guard.ORBIT], [COPY, day_guard.ORBIT]):
            for arguments in (["private", "--owner-run"], ["views"]):
                self.assertEqual(self.start(*arguments, running=running), 2)
                self.private.assert_not_called()
                self.assertIn("test copy", self.err.getvalue())

    def test_it_refuses_beside_a_clipboard_manager(self):
        self.assertEqual(self.start("private", "--owner-run", running=[COPY, "/x/Maccy.app/Contents/MacOS/Maccy"]), 2)
        self.private.assert_not_called()
        self.assertEqual(self.start("private", "--owner-run"), 0)
        self.private.assert_called_once()

    def test_text_and_mark_arrive_together_in_one_item(self):
        for mark in (("", ""), *hand_check.KINDS.values()):
            board = "orbit-hand-check-" + uuid.uuid4().hex
            hand_check.write("made up", mark, board)
            found = subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", "-e", READ, board],
                                   capture_output=True, text=True, check=True).stdout.split("\n")
            self.assertIn("public.utf8-plain-text=made up", found)
            if mark[0]:
                self.assertIn(f"{mark[0]}={mark[1]}", found)

    def judge(self, keeps):
        clips = []
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = hand_check.private(lambda text, mark=("", ""): clips.append(text) if keeps(mark[0]) else None,
                                      lambda: (len(clips), 0), lambda seconds: None)
        return code, out.getvalue()

    def test_only_nothing_kept_beside_a_kept_control_passes(self):
        code, text = self.judge(lambda mark: not mark)
        self.assertEqual((code, text.count(": pass")), (0, 5))
        code, text = self.judge(lambda mark: not mark or mark.endswith("ConcealedType"))
        self.assertEqual((code, text.count("FAIL"), text.count(": pass")), (1, 1, 4))
        code, text = self.judge(lambda mark: False)
        self.assertEqual((code, text.count("no result")), (1, 5))

    def test_live_rows_are_counted_and_an_unreadable_process_is_not_zero(self):
        listed = ("All zones: 183 nodes (9936 bytes)\n\n   COUNT      BYTES       AVG   CLASS_NAME       TYPE    BINARY\n"
                  "      14       8960     640.0   Orbit.HistoryCell    Swift  Orbit\n"
                  "       6       3840     640.0   ImageGridItem        ObjC   Orbit\n"
                  "       9        432      48.0   HistoryCellHelper    Swift  Orbit\n")
        self.assertEqual(hand_check.views(listed), (14, 6))
        self.assertEqual(hand_check.views("All zones: 1 nodes\n"), (0, 0))
        with self.assertRaises(hand_check.Refused):
            hand_check.views("")


if __name__ == "__main__":
    unittest.main()

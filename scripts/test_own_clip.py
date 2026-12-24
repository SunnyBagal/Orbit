"""Made-up clips go from the clipboard, a new copy stays. Private pasteboards only, never the clipboard."""
import json
import os
import re
import subprocess
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

import own_clip

HERE = Path(__file__).resolve().parent
COPY = """ObjC.import('AppKit'); function run(a) {
  const board = $.NSPasteboard.pasteboardWithName(a[0]), item = $.NSPasteboardItem.alloc.init;
  for (let i = 1; i < a.length; i += 2) item.setStringForType(a[i + 1], a[i]);
  board.clearContents; board.writeObjects($([item])); }"""


class OwnClipTests(unittest.TestCase):
    def setUp(self):
        self.board = "orbit-own-clip-" + uuid.uuid4().hex

    def copy(self, *types):
        subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", "-e", COPY, self.board, "public.utf8-plain-text", "made up",
                        *types], check=True, capture_output=True)

    def test_it_is_emptied_only_while_the_number_still_stands(self):
        self.copy()
        ours = own_clip.look(self.board)["count"]
        self.copy()  # someone copies something new
        held = own_clip.look(self.board)
        self.assertGreater(held["count"], ours)
        self.assertFalse(own_clip.empty(ours, self.board))
        self.assertEqual(own_clip.look(self.board), held, "the new copy stays")
        self.assertTrue(own_clip.empty(held["count"], self.board))
        self.assertGreater(own_clip.look(self.board)["count"], held["count"])

    def test_the_marks_are_seen_and_nothing_of_the_clip_is_handed_on(self):
        source = "org.nspasteboard.source"
        for types, by_orbit, test_clip in (((), False, False), (("com.sunnybagal.orbit.item-id", "x"), True, False),
                                           ((source, "com.apple.Safari"), False, False), ((source, "com.sunnybagal.orbit"), False, False),
                                           ((source, "com.sunnybagal.orbit.testcopy.clips"), False, True)):
            with self.subTest(types):
                self.copy(*types)
                held = own_clip.look(self.board)
                self.assertEqual((set(held), held["by_orbit"], held["test_clip"]), ({"count", "by_orbit", "test_clip"}, by_orbit, test_clip))
                self.assertNotIn("made up", json.dumps(held))

    def test_an_unreadable_clipboard_is_an_error_not_an_empty_one(self):
        with self.assertRaises(ValueError):
            own_clip.look(run=lambda *_, **__: subprocess.CompletedProcess([], 1, "", ""))

    def test_a_number_from_before_a_new_login_is_never_taken(self):
        def listed(start):
            text = f"    1 {start} /sbin/launchd\n  626 {start} /usr/libexec/pboard\n"
            return lambda *_, **__: subprocess.CompletedProcess([], 0, text, "")
        with tempfile.TemporaryDirectory() as folder, patch.object(own_clip.orbit_work, "builds", return_value=Path(folder)):
            first, second = (own_clip.note(listed(f"Wed Dec 23 23:17:0{n} 2026")) for n in (1, 2))
            self.assertNotEqual(first, second)
            first.write_text("41\n")
            self.assertEqual((own_clip.noted(first), own_clip.noted(second)), (41, None))
            first.write_text("words\n")
            self.assertIsNone(own_clip.noted(first))
            with self.assertRaises(ValueError):
                own_clip.note(lambda *_, **__: subprocess.CompletedProcess([], 0, "1 a /sbin/launchd\n", ""))

    def test_a_clipboard_that_never_answers_is_an_error_after_a_moment(self):
        with patch.object(own_clip, "CLIPBOARD", "function run() { delay(30); }"), patch.object(own_clip, "PATIENCE", 0.5):
            for ask in (own_clip.look, lambda: own_clip.empty(7)):
                started = time.monotonic()
                with self.assertRaises(subprocess.TimeoutExpired):
                    ask()
                self.assertLess(time.monotonic() - started, 10)
        self.assertLessEqual(own_clip.PATIENCE, 20)

    def test_a_program_list_that_could_not_be_read_whole_names_no_note(self):
        text = "  626 Wed Dec 23 23:17:02 2026 /usr/libexec/pboard\n"
        with self.assertRaises(ValueError):
            own_clip.note(lambda *_, **__: subprocess.CompletedProcess([], 1, text, ""))

    def test_the_note_keeps_its_name_in_another_time_zone(self):
        names = set()
        for zone in ("Asia/Kolkata", "America/New_York", "Europe/Berlin"):
            with patch.dict(os.environ, TZ=zone):
                names.add(own_clip.note().name)
        self.assertEqual(len(names), 1)

    def test_a_second_user_who_logs_in_changes_nothing(self):
        def one_more(command, **options):
            """The real list, and the clipboard server of somebody else, unless only one user's programs were asked for."""
            listed = subprocess.run(command, **options)
            if str(os.getuid()) not in command:
                listed.stdout += " 9001 Thu Dec 24 12:00:00 2026 /usr/libexec/pboard\n"
            return listed
        self.assertEqual(own_clip.note(one_more), own_clip.note())

    def test_both_copying_programs_note_every_change_before_they_write(self):
        for name, changes in (("copy-latency", 2), ("burst-footprint", 1)):
            source = (HERE / f"{name}.swift").read_text()
            self.assertEqual(len(re.findall(r"clearContents\(\)", source)), changes)
            self.assertEqual(len(re.findall(r"noteOwnChange\(\w+\.clearContents\(\)\)", source)), changes)
            self.assertIn('environment["ORBIT_OWN_CLIP"]', source)


if __name__ == "__main__":
    unittest.main()

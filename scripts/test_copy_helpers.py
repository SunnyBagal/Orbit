"""The two Swift programs that copy made-up clips really run here: on a private pasteboard, with a stand-in for the
pointer, the screen and the waits (fixtures/helper-stand-ins.swift). Nothing on the Mac moves and no clip is touched."""
import json
import os
import subprocess
import tempfile
import unittest
import uuid
from pathlib import Path

import own_clip

HERE = Path(__file__).resolve().parent
SYNTHETIC = HERE.parent / "Packages/ClipCore/Sources/ClipCoreTestSupport/Synthetic.swift"
MIDDLE = 982 * 0.6  # of the stand-in's screen, counted from the top, far below the notch


class HelperCase(unittest.TestCase):
    source, more = "", []

    @classmethod
    def setUpClass(cls):
        folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        cls.helper = Path(folder.name) / "helper"
        built = subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", "-module-cache-path",
                                Path(folder.name) / "modules", HERE / cls.source, HERE / "fixtures/helper-stand-ins.swift",
                                *cls.more, "-o", cls.helper], capture_output=True, text=True)
        if built.returncode:
            raise AssertionError(built.stderr)

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.board, self.note, self.log = "orbit-helper-" + uuid.uuid4().hex, self.folder / "note", self.folder / "log"

    def run_helper(self, *arguments, said="", **settings):
        self.log.write_text("")
        environment = dict(os.environ, STAND_IN_BOARD=self.board, STAND_IN_LOG=str(self.log), ORBIT_OWN_CLIP=str(self.note),
                           **{"STAND_IN_" + name.upper(): value for name, value in settings.items()})
        done = subprocess.run([self.helper, *arguments], input=said, env=environment, capture_output=True, text=True, timeout=60)
        self.did = [line.split() for line in self.log.read_text().splitlines()]
        self.moves = [(float(x), float(y)) for kind, x, y, _ in (d for d in self.did if d[0] == "move")]
        return done

    def count(self):
        return own_clip.look(self.board)["count"]

    def assert_only_small_moves(self):
        self.assertEqual({d[0] for d in self.did} - {"move", "sleep"}, set(), "it never clicks and never jumps")
        for x, y in self.moves:
            self.assertEqual((abs(x - 756), y), (2, MIDDLE))

    def assert_our_clip_goes_and_the_next_one_stays(self):
        noted = own_clip.noted(self.note)
        self.assertEqual(noted, self.count())
        self.assertTrue(own_clip.empty(noted, self.board))
        self.assertFalse(own_clip.empty(noted, self.board), "what is copied next is never emptied")


class BurstTests(HelperCase):
    source, more = "burst-footprint.swift", [SYNTHETIC]

    def burst(self, **settings):
        pictures = [self.folder / f"{number}.png" for number in range(3)]
        for picture in pictures:
            picture.write_bytes(b"made up")
        return self.run_helper("copy", "--owner-run", *pictures, **settings)

    def test_it_notes_the_number_that_its_last_picture_really_has(self):
        done = self.burst()
        self.assertEqual((done.returncode, json.loads(done.stdout)["copies"]), (0, 3), done.stderr)
        self.assert_our_clip_goes_and_the_next_one_stays()

    def test_the_pointer_moves_a_little_once_before_the_wait_and_once_for_every_picture(self):
        self.burst()
        self.assert_only_small_moves()
        self.assertEqual(len(self.moves), 1 + 3, "and never after the last picture")
        self.assertEqual([d[:2] for d in self.did[:3] if d[0] == "sleep"], [["sleep", "3.0"]])
        self.assertEqual(self.did[0][0], "move")
        counts = [int(d[3]) for d in self.did if d[0] == "move"]
        self.assertEqual(len(set(counts)), 3, "each picture comes after its own move")
        self.assertLess(counts[-1], self.count())

    def test_the_longest_idle_time_is_told_not_the_last_or_the_shortest(self):
        done = self.burst(idle="1.5,70.25,2")
        self.assertEqual(json.loads(done.stdout)["longestIdle"], 70.25)

    def test_without_the_permission_nothing_moves_and_nothing_is_copied(self):
        before = self.count()
        for missing in ("access", "posting"):
            with self.subTest(missing):
                done = self.burst(**{missing: "no"})
                self.assertEqual((done.returncode, self.did, self.count(), self.note.exists()), (1, [], before, False))
                self.assertIn("accessibilityNeeded", done.stderr)


class CopyTests(HelperCase):
    source = "copy-latency.swift"

    def test_it_notes_every_copy_of_text_and_picture(self):
        for command in ("COPY_TEXT 64 1", "COPY_IMAGE 16 2"):
            with self.subTest(command):
                done = self.run_helper("--owner-run", "42", "nudge", said=f"NUDGE\n{command}\nQUIT\n")
                self.assertEqual((done.returncode, [line.split()[0] for line in done.stdout.splitlines()]),
                                 (0, ["READY", "OK", "COPIED", "BYE"]), done.stderr)
                self.assert_our_clip_goes_and_the_next_one_stays()

    def test_it_moves_the_pointer_a_little_and_only_when_it_is_told(self):
        self.run_helper("--owner-run", "42", "nudge", said="NUDGE\nCOPY_TEXT 64 1\nNUDGE\nQUIT\n")
        self.assertEqual(len(self.moves), 2)
        self.assert_only_small_moves()

    def test_without_the_permission_it_does_not_begin(self):
        before = self.count()
        for missing in ("access", "posting"):
            with self.subTest(missing):
                done = self.run_helper("--owner-run", "42", "nudge", said="NUDGE\nCOPY_TEXT 64 1\nQUIT\n", **{missing: "no"})
                self.assertEqual((done.returncode, done.stdout, self.did, self.count()), (1, "", [], before))


del HelperCase  # only a base, not a test


if __name__ == "__main__":
    unittest.main()

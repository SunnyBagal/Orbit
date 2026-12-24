"""The pointer goes back to where it was when a step ends. A stand-in for macOS: the real pointer never moves here."""
import ctypes
import math
import unittest
from unittest.mock import patch

import day_steps
import pointer
import test_day_findings as findings
from day_steps import Stopped

MOVED_BY = {"copy": "copy-latency.sh", "processor": "cpu-wakeups.sh", "after-use": "churn-leaks.sh", "burst": "burst-footprint.sh"}


class StepTests(findings.FindingCase):
    def moving(self, key, then=lambda: None):
        def on_script(name, options):
            if name == MOVED_BY[key]:
                self.mac.pointer_at = (756.0, 589.0)
                then()
        self.mac.on_script = on_script

    def test_it_goes_back_once_at_the_end_after_orbit_has_quit(self):
        for key in MOVED_BY:
            with self.subTest(key):
                self.mac.put_back.clear()
                self.mac.did.clear()
                self.moving(key)
                self.assertEqual(self.start(key), 0, self.err.getvalue())
                self.assertEqual(self.mac.put_back, [(100, 200)])
                last_quit = max(n for n, did in enumerate(self.mac.did) if did.startswith("quit"))
                self.assertGreater(self.mac.did.index("pointer back"), last_quit, "else it could open the panels")

    def test_it_goes_back_after_control_c_and_after_a_failure_too(self):
        for problem, code in ((KeyboardInterrupt, 130), (Stopped, 1)):
            def fail():
                raise problem("x")
            self.mac.put_back.clear()
            self.moving("burst", fail)
            self.assertEqual(self.start("burst"), code)
            self.assertEqual(self.mac.put_back, [(100, 200)])

    def test_it_is_left_alone_while_you_work_and_when_nothing_moves_it(self):
        for key in ("speed", "speed-small", "scale", "disk"):
            self.mac.store_rows = day_steps.SMALL if key == "speed-small" else day_steps.LARGE
            self.mac.pointer_at = (100.0, 200.0)
            self.mac.ask = lambda text: setattr(self.mac, "pointer_at", (300.0, 400.0))  # you move it yourself
            self.start(key)
            self.assertEqual(self.mac.put_back, [], key)
            self.assertEqual(self.mac.pointer_at, (300, 400) if key.startswith("speed") else (100, 200), key)

    def test_a_pointer_that_cannot_be_found_stops_nothing(self):
        self.mac.pointer_at = None
        self.assertEqual(self.start("copy"), 0, self.err.getvalue())
        self.assertEqual(self.mac.put_back, [])


class PointerTests(unittest.TestCase):
    def test_it_is_put_exactly_there(self):
        moved = []

        class Graphics:
            def __getattr__(self, name):
                def call(*arguments):
                    moved.append((name, *[(a.x, a.y) for a in arguments]))
                    return 0
                setattr(self, name, call)
                return call
        with patch.object(pointer, "graphics", Graphics):
            pointer.move((12.5, 300.25))
        self.assertEqual(moved, [("CGWarpMouseCursorPosition", (12.5, 300.25))], "no click, no key, no event")

    def test_where_it_is_can_be_read(self):
        self.assertTrue(all(math.isfinite(part) for part in pointer.where()))

    def test_without_macos_answering_there_is_no_place_and_no_error(self):
        def gone():
            raise OSError
        with patch.object(pointer, "graphics", gone):
            self.assertIsNone(pointer.where())
            pointer.move((1, 2))

    def test_macos_has_the_call_that_moves_it(self):
        self.assertTrue(ctypes.cast(pointer.graphics().CGWarpMouseCursorPosition, ctypes.c_void_p).value)


if __name__ == "__main__":
    unittest.main()

"""The test day finds Orbit's menus, Settings and windows by fixed names and sizes. Each must still be in the app's
source, or a check fails on the day although Orbit is right. Text only: nothing is built or started."""
import re
import unittest
from pathlib import Path

import hand_check
import prepare_test_copy

ROOT = Path(__file__).resolve().parent.parent
DRIVER = ROOT / "tools/acceptance-driver/Sources/DriverCore"
APP = "\n".join(path.read_text(encoding="utf-8") for folder in ("App/Sources", "Packages/ClipCore/Sources/ClipCore")
                for path in sorted((ROOT / folder).rglob("*.swift")))


def body(file, start):
    """From `start` to the end of that enum or function: the next line closed at the same depth."""
    text = (DRIVER / file).read_text(encoding="utf-8")
    begin = text.index(start)
    depth = " " * (begin - text.rindex("\n", 0, begin) - 1)
    return text[begin:text.index(f"\n{depth}}}", begin)]


def names(code):
    """The names of each `case "A", "B":`. One of them is enough: some cases also know an older spelling."""
    return [re.findall(r'"([^"]+)"', line) for line in re.findall(r'case ((?:"[^"]+"(?:, )?)+):', code)]


def missing(cases, app=APP):
    return [case for case in cases if not any(f'"{name}"' in app for name in case)]


class DriverFitsAppTests(unittest.TestCase):
    def test_every_menu_entry_and_settings_name_is_in_the_app(self):
        for file, start, count in (("Slice3Core.swift", "public enum StatusMenuTitles", 11), ("Slice3Core.swift", "public static func tab(_", 3),
                                   ("Slice3Core.swift", "public static func control(_", 6), ("Slice2Core.swift", "public enum MenuTitles", 6)):
            with self.subTest(start):
                cases = names(body(file, start))
                self.assertEqual(len(cases), count, "the driver's list was not read whole")
                self.assertEqual(missing(cases), [])

    def test_a_renamed_entry_is_noticed(self):
        renamed = APP.replace('"Ignore Next Copy"', '"Skip Next Copy"')
        self.assertEqual(missing(names(body("Slice3Core.swift", "public enum StatusMenuTitles")), renamed), [["Ignore Next Copy"]])

    def test_the_paused_line_and_the_two_sizes(self):
        self.assertTrue('title = "Paused (' in APP)
        mark = (ROOT / "App/Sources/CaptureControls.swift").read_text(encoding="utf-8")
        self.assertIn("NSSize(width: 68, height: 18)", mark)
        self.assertTrue("panelSize = CGSize(width: 288, height: 58)" in APP)

    def test_saved_settings_that_the_tools_read_or_write(self):
        for key in ("OrbitSettings", "OrbitOpenOnHoverNotched", "OrbitOpenOnHoverUnnotched", "OrbitShowRunningAgents", "OrbitCapturePaused"):
            self.assertTrue(f'"{key}"' in APP, key)
        name = prepare_test_copy.HOTKEY[0].removeprefix("KeyboardShortcuts_")
        self.assertTrue(f'"{name}"' in APP, name)
        for key in prepare_test_copy.settings():
            self.assertTrue(re.search(rf"\bvar {key}\b", APP), key)

    def test_the_rows_and_pictures_that_the_check_by_hand_counts(self):
        counted = re.search(r'counts = \{"(\w+)": 0, "(\w+)": 0\}', Path(hand_check.__file__).read_text(encoding="utf-8")).groups()
        for name in counted:
            self.assertTrue(re.search(rf"\bclass {name}\b", APP), name)

    def test_the_settings_named_on_the_page_for_the_checks_by_hand(self):
        page = (ROOT / "docs/hand-checks.md").read_text(encoding="utf-8")
        rows = re.findall(r"^\| \d+ \| ([^|]+?) \| (\w+) \|", page, re.MULTILINE)
        self.assertEqual(len(rows), 10)
        for row, tab in rows:
            self.assertTrue(f'"{tab}"' in APP, tab)
            for name in re.split(r", and |, for ", re.sub(r" \(the shortcut\)", "", row)):
                if name not in ("your screen", "Open on hover"):  # "Open on hover on displays with a notch"
                    self.assertTrue(f'"{name}"' in APP, name)


if __name__ == "__main__":
    unittest.main()

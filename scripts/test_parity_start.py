"""Check the parity recorder's start in its source. Never builds or runs it, or opens a store or log."""
from pathlib import Path
import unittest

TOOL = Path(__file__).resolve().parent.parent / "tools/parity-recorder"


class ParityStartTests(unittest.TestCase):
    def setUp(self):
        self.main = (TOOL / "Sources/parity-recorder/main.swift").read_text()

    def test_recording_checks_the_owner_flag_before_it_touches_anything(self):
        run = self.main[self.main.index("func run() {"):]
        gate = run.index("guard options.ownerRun else {")
        for action in ("umask(", "noteOldLog(", "OrbitStore(", "MaccyStore(", "ParityLog(", "Recorder("):
            self.assertLess(gate, run.index(action), action)
        self.assertEqual(self.main.count("ownerRun = true"), 1)
        self.assertIn('case "--owner-run": options.ownerRun = true', self.main)

    def test_default_log_is_under_the_work_folder_and_the_old_one_is_only_looked_for(self):
        default = self.main[self.main.index("let defaultLogPath"):self.main.index("/// The default before")]
        self.assertIn('"Projects/orbit-work/parity/parity.jsonl"', default)
        self.assertEqual(self.main.count("oldLogPath"), 2)
        self.assertIn("fileExists(atPath: oldLogPath.path)", self.main)

    def test_readme_gives_only_commands_that_work(self):
        command = "--package-path tools/parity-recorder parity-recorder"
        lines = [line for line in (TOOL / "README.md").read_text().splitlines() if command in line]
        self.assertEqual([line.split(command)[1] for line in lines], [" --owner-run", " summarize"])


if __name__ == "__main__":
    unittest.main()

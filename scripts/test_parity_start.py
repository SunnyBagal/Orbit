"""Check the parity recorder's start in its source. Never builds or runs it, or opens a store or log."""
from pathlib import Path
import unittest

TOOL = Path(__file__).resolve().parent.parent / "tools/parity-recorder"


class ParityStartTests(unittest.TestCase):
    def setUp(self):
        self.main = (TOOL / "Sources/parity-recorder/main.swift").read_text()

    def test_recording_checks_the_owner_flag_before_it_touches_anything(self):
        self.assertIn("Start.parse(Array(CommandLine.arguments.dropFirst()))", self.main)
        gate = self.main.index("guard options.action == .record else {")
        self.assertLess(gate, self.main.index("\nrun()\n"))
        run = self.main[self.main.index("func run() {"):gate]
        for action in ("umask(", "OrbitStore(", "MaccyStore(", "ParityLog(", "Recorder("):
            self.assertIn(action, run)
            self.assertEqual(run.count(action), self.main.count(action))
        self.assertNotIn(r"\(error)", self.main)

    def test_default_log_is_under_the_work_folder_and_the_old_one_is_only_looked_for(self):
        self.assertIn('"Projects/orbit-work/parity/parity.jsonl"', self.main)
        self.assertIn("options.log == nil, FileManager.default.fileExists", self.main)
        self.assertIn("func note(_ message: String) { FileHandle.standardError.write(", self.main)
        self.assertEqual(self.main.count("oldLogPath"), 2)
        self.assertIn("fileExists(atPath: oldLogPath.path)", self.main)

    def test_readme_gives_only_commands_that_work(self):
        command = "--package-path tools/parity-recorder parity-recorder"
        lines = [line for line in (TOOL / "README.md").read_text().splitlines() if command in line]
        self.assertEqual([line.split(command)[1] for line in lines], [" --owner-run", " summarize"])


if __name__ == "__main__":
    unittest.main()

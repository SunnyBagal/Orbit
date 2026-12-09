import json
import struct
import subprocess
import tempfile
import unittest
from pathlib import Path

from burst_footprint import MIB, SAMPLE_MARGIN_SECONDS, build_helper, collect, read_samples, summarize


FIXTURE = Path(__file__).with_name("fixtures") / "burst-footprint.json"


class BurstFootprintTests(unittest.TestCase):
    def setUp(self):
        self.fixture = json.loads(FIXTURE.read_text(encoding="utf-8"))

    def test_synthetic_generation_repeats_in_order_and_produces_distinct_pngs(self):
        batch = self.fixture["generate"]["images"][0]
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            helper = build_helper(directory)

            def generate(name, workload):
                output = directory / name
                output.mkdir()
                subprocess.run([helper, "generate", workload, output], check=True, capture_output=True)
                files = sorted(output.glob("*.png"))
                self.assertEqual(len(files), batch["count"])
                pngs = [file.read_bytes() for file in files]
                for png in pngs:
                    self.assertEqual(png[:16], b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")
                    self.assertEqual(struct.unpack(">II", png[16:24]), (batch["w"], batch["h"]))
                return pngs

            first = generate("first", FIXTURE)
            self.assertEqual(len(set(first)), batch["count"])
            self.assertEqual(generate("repeat", FIXTURE), first)
            self.fixture["generate"]["seed"] += 1
            changed = directory / "changed.json"
            changed.write_text(json.dumps(self.fixture), encoding="utf-8")
            shifted = generate("different-seed", changed)
            self.assertNotEqual(shifted, first)
            self.assertEqual(shifted[:-1], first[1:])

    def test_reads_current_physical_footprint_and_ignores_lifetime_peak(self):
        samples = list(read_samples(self.fixture["footprint_output"]))
        self.assertEqual([value // MIB for _, value in samples], [28, 148])
        self.assertEqual(samples[1][0] - samples[0][0], 0.25)
        with self.assertRaisesRegex(ValueError, "missing phys_footprint"):
            list(read_samples(self.fixture["footprint_output"][:-2]))

    def test_summary_uses_only_burst_samples_and_keeps_the_two_baselines_distinct(self):
        fixture = self.fixture
        start, end = 10.0, 11.0
        samples = [(start - 0.125, fixture["baseline_mib"] * MIB)]
        samples += [(start + i * 0.25, mib * MIB) for i, mib in enumerate(fixture["burst_mib"])]
        samples += [(end + 1.0, 90 * MIB), (end + 1.25, fixture["after_window_mib"] * MIB)]

        report = summarize(samples, start, end, {"max": 148, "max_over_B1_median": 120}, b1_median_mib=27)
        self.assertEqual(report["baseline_mib"], fixture["baseline_mib"])
        self.assertEqual(report["peak_mib"], fixture["peak_mib"])
        self.assertEqual(report["peak_minus_baseline_mib"], fixture["delta_mib"])
        self.assertTrue(report["peak_within_limit"])
        self.assertTrue(report["pre_burst_delta_within_limit"])
        self.assertFalse(report["b1_median_delta_within_limit"])
        self.assertEqual(report["peak_minus_b1_median_mib"], 121)
        self.assertEqual(report["sample_count"], 9)
        self.assertTrue(report["sampling_valid"])

        without_b1 = summarize(samples, start, end, {"max": 148, "max_over_B1_median": 120})
        self.assertIsNone(without_b1["b1_median_delta_within_limit"])
        samples[3] = (samples[3][0], 148 * MIB + 1)
        over = summarize(samples, start, end, {"max": 148, "max_over_B1_median": 120}, b1_median_mib=28)
        self.assertFalse(over["peak_within_limit"])
        self.assertFalse(over["b1_median_delta_within_limit"])

        missing_sample = samples[:3] + samples[4:]
        slow = summarize(missing_sample, start, end, {"max": 148, "max_over_B1_median": 120})
        self.assertFalse(slow["sampling_valid"])
        with self.assertRaisesRegex(ValueError, "does not cover"):
            summarize(samples[:-2], start, end, {"max": 148, "max_over_B1_median": 120})

    def test_collect_gives_sampling_margin_for_large_bursts(self):
        import io
        from unittest.mock import patch
        import burst_footprint

        self.assertGreaterEqual(SAMPLE_MARGIN_SECONDS, 10)
        seen_commands = []

        class FakeProc:
            def __init__(self, stdout_text):
                self.stdout = io.StringIO(stdout_text)
                self.returncode = 0

            def __enter__(self):
                return self

            def __exit__(self, *_exc):
                return False

            def poll(self):
                return self.returncode

            def wait(self):
                return 0

            def communicate(self, timeout=None):
                return (self.stdout.getvalue(), "")

        footprint_text = "\n".join(self.fixture["footprint_output"]) + "\n"
        helper_text = json.dumps({"firstCopy": 1.0, "lastCopy": 2.0, "copies": 20})

        def fake_popen(cmd, **_kwargs):
            seen_commands.append(cmd)
            if cmd[0] == "/usr/bin/footprint":
                return FakeProc(footprint_text)
            return FakeProc(helper_text)

        images = [Path(f"/tmp/{i:06d}.png") for i in range(20)]
        with patch.object(burst_footprint.subprocess, "Popen", side_effect=fake_popen):
            samples, window = collect("1234", Path("/tmp/helper"), images)

        self.assertEqual(len(samples), 2)
        self.assertEqual(window["copies"], 20)
        fp_cmd = seen_commands[0]
        dur_idx = fp_cmd.index("--sample-duration") + 1
        self.assertEqual(int(fp_cmd[dur_idx]), 20 + SAMPLE_MARGIN_SECONDS)


if __name__ == "__main__":
    unittest.main()

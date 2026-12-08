import io
import json
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

import read_timings_report as rtr


class ReadTimingsReportTests(unittest.TestCase):
    def test_parses_ndjson_filters_subsystem_and_skips_malformed_without_echo(self) -> None:
        secret = "SUPER_SECRET_CLIPBOARD_TOKEN_12345"
        lines = [
            json.dumps(
                {
                    "subsystem": "com.sunnybagal.orbit",
                    "category": "capture",
                    "eventMessage": "read type=public.utf8-plain-text ms=0.45",
                }
            ),
            json.dumps(
                {
                    "subsystem": "com.sunnybagal.orbit",
                    "category": "capture",
                    "eventMessage": "read type=Pasteboard generator type ms=72.10",
                }
            ),
            json.dumps(
                {
                    "subsystem": "com.sunnybagal.orbit",
                    "category": "capture",
                    "eventMessage": f"unrelated line with {secret}",
                }
            ),
            json.dumps(
                {
                    "subsystem": "com.apple.other",
                    "category": "capture",
                    "eventMessage": "read type=public.tiff ms=999.00",
                }
            ),
            "{not valid json " + secret,
            "read type=public.utf8-plain-text ms=1.55",
        ]
        samples, skipped = rtr.parse_lines(lines)
        self.assertEqual(samples, {"public.utf8-plain-text": [0.45, 1.55], "Pasteboard generator type": [72.1]})
        self.assertEqual(skipped, 3)

        report = rtr.summarize(samples, skipped_lines=skipped, threshold_ms=50.0)
        encoded = json.dumps(report)
        self.assertNotIn(secret, encoded)
        self.assertEqual(report["total_reads"], 3)
        self.assertEqual(report["slow_candidates"], ["Pasteboard generator type"])
        types = report["types"]
        assert isinstance(types, list)
        self.assertEqual([t["type"] for t in types], ["Pasteboard generator type", "public.utf8-plain-text"])
        self.assertTrue(types[0]["slow"])
        self.assertFalse(types[1]["slow"])

    def test_nearest_rank_percentiles_and_sorting(self) -> None:
        # 20 values: 1..20 -> p50 = rank 10 -> 10.0, p95 = rank 19 -> 19.0, max = 20.0
        samples = {
            "com.example.fast": [float(i) for i in range(1, 21)],
            "com.example.slow": [10.0, 20.0, 80.0],
        }
        report = rtr.summarize(samples, threshold_ms=50.0)
        types = report["types"]
        assert isinstance(types, list)
        self.assertEqual(types[0]["type"], "com.example.slow")
        self.assertEqual(types[0]["p50_ms"], 20.0)
        self.assertEqual(types[0]["p95_ms"], 80.0)
        self.assertEqual(types[0]["max_ms"], 80.0)
        self.assertEqual(types[1]["type"], "com.example.fast")
        self.assertEqual(types[1]["p50_ms"], 10.0)
        self.assertEqual(types[1]["p95_ms"], 19.0)
        self.assertEqual(types[1]["max_ms"], 20.0)

    def test_cli_offline_input_and_argument_validation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / "capture.ndjson"
            log_file.write_text(
                "\n".join(
                    [
                        json.dumps(
                            {
                                "subsystem": "com.sunnybagal.orbit",
                                "category": "capture",
                                "eventMessage": "read type=public.png ms=12.34",
                            }
                        ),
                        json.dumps(
                            {
                                "subsystem": "com.sunnybagal.orbit",
                                "category": "capture",
                                "eventMessage": "read type=com.figma.clipboard ms=85.00",
                            }
                        ),
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = rtr.main(["--input", str(log_file), "--slow-ms", "50"])
            self.assertEqual(code, 0)
            self.assertEqual(err.getvalue(), "")
            payload = json.loads(out.getvalue())
            self.assertEqual(payload["total_reads"], 2)
            self.assertEqual(payload["slow_candidates"], ["com.figma.clipboard"])

        bad_out = io.StringIO()
        bad_err = io.StringIO()
        with redirect_stdout(bad_out), redirect_stderr(bad_err):
            code = rtr.main(["--last", "not-a-window"])
        self.assertEqual(code, 2)
        self.assertIn("--last", bad_err.getvalue())

        neg_err = io.StringIO()
        with redirect_stdout(io.StringIO()), redirect_stderr(neg_err):
            code = rtr.main(["--slow-ms", "-1"])
        self.assertEqual(code, 2)
        self.assertIn("--slow-ms", neg_err.getvalue())

    def test_cli_live_log_fetcher_invocation(self) -> None:
        seen_windows: list[str] = []

        def fake_fetcher(window: str) -> list[str]:
            seen_windows.append(window)
            return ["read type=public.rtf ms=4.20"]

        out = io.StringIO()
        with redirect_stdout(out):
            code = rtr.main(["--last", "24h"], log_fetcher=fake_fetcher)
        self.assertEqual(code, 0)
        self.assertEqual(seen_windows, ["24h"])
        payload = json.loads(out.getvalue())
        self.assertEqual(payload["total_reads"], 1)
        self.assertEqual(payload["types"][0]["type"], "public.rtf")


if __name__ == "__main__":
    unittest.main()

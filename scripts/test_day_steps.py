"""The day of the checks on a made-up Mac: no process, clipboard, store or Orbit is touched."""
import contextlib
import io
import json
import os
import re
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import day_guard
import day_steps
from day_steps import LARGE, SMALL, STEPS, Refused, Stopped

HERE = Path(__file__).resolve().parent
HASH, OTHER, COMMIT = "a" * 40, "b" * 40, "c" * 40
ORDER = [step.key for step in STEPS]
PATCHED_GATE = "case x in\n --owner-run) ;;\n"

B11 = {"cpu_percent": 0.1, "wakeups_per_sec": 0.4, "idlew_delta": 240, "hid_valid": True, "full_duration": True}
REPORTS = {
    "churn-leaks.sh": {"B02": {"after_use_footprint_mib": 25.0}, "B12": {"leak_count": 0, "total_leaked_bytes": 0}},
    "burst-footprint.sh": {"sampling_valid": True, "peak_mib": 90.0, "baseline_mib": 21.0, "workload": {"copies": 20}},
    "copy-latency.sh": {"B09": {"status": "within", "planned_trials": 20, "all": {"misses": 0, "max_ms": 640.0}},
                        "trials": ["never kept"]},
    "cpu-wakeups.sh": {"B11": {"pointer_moving": B11, "pointer_still": B11}},
    "scale-footprint.sh": {"B10": {"status": "within", "passed": True, "small_scale": {"median_mib": 20.0},
                                   "large_scale": {"median_mib": 21.0}, "median_delta_mib": 1.0,
                                   "max_paired_delta_mib": 1.4, "runs_per_scale": 5}},
    "retention-check.sh": {"seed_over_budget": True, "after": {"total_bytes": 900_000_000, "orphan_blob_count": 0},
                           "evicted_item_count": 9, "pins_untouched": True, "passed": True},
}


class Recorder:
    def __init__(self, dead=False):
        self.returncode, self.signals = 1 if dead else None, []

    def poll(self):
        return self.returncode

    def send_signal(self, kind):
        self.signals.append(kind)
        self.returncode = 0

    def wait(self, timeout=None):
        return self.returncode

    def terminate(self):
        self.returncode = 0


class FakeMac:
    """Keeps count of what a step would do. `running` is {pid: identity}, as the real one gives it."""

    def __init__(self):
        self.clock, self.next_pid, self.running, self.did = 1000.0, 50, {}, []
        self.found, self.installed, self.hash, self.built = [], True, HASH, HASH
        self.reports, self.codes = json.loads(json.dumps(REPORTS)), {}
        self.agents, self.changes, self.head = (1, ""), "", COMMIT
        self.on_script, self.watch = lambda name, options: None, None
        self.stubborn = self.dead_recorder = False
        self.terminal, self.store_rows, self.awake = True, LARGE, []
        self.locked_at, self.paused, self.stored = [], (1, ""), 20
        self.count, self.by_orbit, self.test_clip, self.emptied = 7, False, False, []
        self.uuids, self.has_copy, self.blind = ["AAAA", "AAAA"], False, False
        self.pointer_at, self.put_back = (100.0, 200.0), []

    def reasons(self, orbit):
        self.did.append(f"look {orbit}")
        return list(self.found) + (["an Orbit is already running"] if orbit == "none" and self.running else [])

    def output(self, *command):
        command = [str(part) for part in command]
        tool = command[0].rsplit("/", 1)[1]
        if tool == "open":
            self.did.append("open")
            self.next_pid += 1
            arguments = " " + " ".join(command[5:]) if len(command) > 5 else ""
            self.running[str(self.next_pid)] = f"Thu 1 {day_guard.ORBIT}{arguments}"
            self.last_open = command
            return 0, ""
        if tool == "codesign":
            app_hash = self.hash if command[-1] == str(day_steps.APP) else self.built
            if command[-1] == str(day_steps.APP) and not self.installed:
                return 1, ""
            return 0, f"Identifier=x\nAuthority=SECRET NAME\nCDHash={app_hash}\n"
        if tool == "defaults":
            return self.paused if command[-1] == "OrbitCapturePaused" else self.agents
        if tool == "git" and "show" in command:
            return 0, json.dumps({"pins": [{"identity": "grdb.swift", "state": "1"}]})
        if tool == "git":
            return 0, self.changes if "status" in command else self.head[:7] if "--short" in command else self.head
        if "dwarfdump" in command:
            name = self.uuids["Test Copy" in command[-1]]
            return 0, f"UUID: {name * 9} (arm64) x\n" if name else ""
        if tool == "xcrun":
            return 0, ""
        raise AssertionError(command)

    def glance(self):
        pass

    def history_open(self, pid, store=None):
        words = self.running[pid]
        return not self.blind and " -OrbitBenchHooks YES " in words and words.endswith(f" {store}" if store else "")

    def copied_since(self, store, moment):
        return self.stored

    def pointer(self):
        return self.pointer_at

    def move_pointer(self, spot):
        self.did.append("pointer back")
        self.put_back.append(spot)
        self.pointer_at = spot

    def clip_note(self):
        return Path.home() / "Projects/orbit-work/builds/own-clip-1"

    def clip(self):
        return {"count": self.count, "by_orbit": self.by_orbit, "test_clip": self.test_clip}

    def empty_clip(self, count):
        if count != self.count:
            return False
        self.emptied.append(count)
        self.count, self.by_orbit, self.test_clip = count + 1, False, False
        return True

    def call(self, *command, watch=None):
        name, options = Path(command[0]).name, [str(part) for part in command[1:]]
        self.watch = watch
        self.did.append(name)
        self.last_options = options
        self.on_script(name, options)
        if name in ("bench-seed.sh", "mem-gate.sh"):
            return self.codes.get(name, 0), ""
        return self.codes.get(name, 0), json.dumps(self.reports[name])

    def record(self, pid, trace):
        self.recorder = Recorder(self.dead_recorder)
        return self.recorder

    def orbits(self):
        return dict(self.running)

    def terminate(self, pid):
        self.did.append(f"quit {pid}")
        if not self.stubborn:
            del self.running[pid]

    def rows(self, pid):
        return self.store_rows

    def exists(self, path):
        return self.has_copy if "Test Copy" in str(path) else self.installed

    def keep_awake(self):
        self.awake.append(Recorder())
        return self.awake[-1]

    def at_terminal(self):
        return self.terminal

    def ask(self, text):
        self.did.append("ask")

    def sleep(self, seconds):
        self.clock += seconds

    def now(self):
        return self.clock


class DayCase(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()
        self.enterContext(patch.dict(os.environ, HOME=str(self.home)))
        self.builds = self.home / "Projects/orbit-work/builds"
        self.results = self.builds / day_steps.RESULTS
        self.results.mkdir(parents=True)
        # Its cleanup at the end of the program would outlive the made-up home.
        self.enterContext(patch("atexit.register"))
        self.enterContext(patch.object(tempfile, "tempdir", None))
        self.enterContext(patch.object(signal, "signal"))
        old = os.umask(0o077)
        self.addCleanup(os.umask, old)
        self.mac = FakeMac()

    def built(self, code_hash=HASH):
        (self.results / "build-record.json").write_text(json.dumps({"commit": COMMIT, "code_hash": code_hash}))

    def start(self, key, *options, word=True):
        self.err, self.out = io.StringIO(), io.StringIO()
        with contextlib.redirect_stderr(self.err), contextlib.redirect_stdout(self.out):
            return day_steps.main(["step", str(ORDER.index(key) + 1), *(["--owner-run"] if word else []), *options], self.mac)

    def kept(self, key, code_hash=HASH):
        return day_steps.load(self.results, key, {"code_hash": code_hash})

    def put(self, key, numbers, times=1, code_hash=HASH, valid=True):
        for _ in range(times):
            day_steps.save(self.results, key, code_hash, valid, numbers, 1)

    def assertNothingStarted(self):
        self.assertFalse([d for d in self.mac.did if not d.startswith("look")], self.mac.did)


class StartTests(DayCase):
    def test_without_the_start_word_nothing_is_even_looked_at(self):
        self.built()
        for key in ORDER:
            self.assertEqual(self.start(key, word=False), 2)
            self.assertIn("Nothing was started", self.err.getvalue())
        self.assertEqual(self.mac.did, [])

    def test_the_list_says_for_every_step_what_the_screen_does_how_long_and_whose_hands(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(day_steps.main([], self.mac), 0)
        self.assertEqual(self.mac.did, [])
        for number, step in enumerate(STEPS, 1):
            for text in (f"{number}. {step.title} [to do]", step.screen, step.time, step.hands):
                self.assertIn(text, out.getvalue())

    def test_shortened_words_and_missing_numbers_start_nothing(self):
        for arguments in (["step"], ["step", "4", "--owner"], ["step", "10", "--owner-run"], ["4"], ["table", "4"]):
            with self.subTest(arguments), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as end:
                day_steps.main(arguments, self.mac)
            self.assertEqual(end.exception.code, 2)
        self.assertEqual(self.mac.did, [])

    def test_any_reason_of_the_guard_refuses_every_step(self):
        self.built()
        self.mac.found = ["Maccy is running"]
        for key in ORDER:
            with self.subTest(key):
                self.assertEqual(self.start(key), 2)
                self.assertIn("Maccy is running", self.err.getvalue())
        self.assertNothingStarted()

    def test_an_orbit_that_already_runs_refuses_and_is_left_alone(self):
        self.built()
        self.mac.running = {"7": "Thu 1 " + day_guard.ORBIT}
        for key in ORDER:
            self.assertEqual(self.start(key), 2)
        self.assertNothingStarted()
        self.assertEqual(list(self.mac.running), ["7"])

    def test_the_real_guard_is_the_one_that_is_asked(self):
        with patch.object(day_guard, "reasons", return_value=["x"]) as asked:
            self.assertEqual(day_steps.Mac().reasons("none"), ["x"])
        asked.assert_called_once_with("none")

    def test_steps_need_the_build_of_step_1_still_installed(self):
        self.assertEqual(self.start("burst"), 2)
        self.assertIn("step 1 comes first", self.err.getvalue())
        self.built()
        self.mac.hash = OTHER
        self.assertEqual(self.start("burst"), 2)
        self.assertIn("not the one step 1 installed", self.err.getvalue())
        self.assertNothingStarted()

    def test_the_steps_with_your_hands_need_a_terminal(self):
        self.built()
        self.mac.terminal = False
        for key in ("speed", "speed-small"):
            self.assertEqual(self.start(key), 2)
        self.assertNothingStarted()

    def test_the_processor_check_refuses_when_agents_are_off(self):
        self.built()
        self.mac.agents = (0, "0\n")
        self.assertEqual(self.start("processor"), 2)
        self.assertNothingStarted()
        for on in ((0, "1\n"), (1, "")):  # never touched means on
            self.mac.agents = on
            self.assertEqual(self.start("processor", "--again"), 0)


class RoundTests(DayCase):
    def test_five_rounds_each_with_its_own_store_launch_and_wait(self):
        self.built()
        stores = set()
        times = []

        def on_script(name, options):
            if name == "bench-seed.sh":
                self.store = options[1]
                stores.add(self.store)
                self.seeded = self.mac.clock
            else:
                times.append(self.mac.clock - self.seeded)
                self.assertEqual(len(self.mac.running), 1)
                self.assertTrue(next(iter(self.mac.running.values())).endswith(f"-OrbitBenchHooks YES -OrbitStoreDirectory {self.store}"))
        self.mac.on_script = on_script
        for key, script in (("after-use", "churn-leaks.sh"), ("burst", "burst-footprint.sh")):
            stores.clear()
            self.mac.did.clear()
            self.assertEqual(self.start(key), 0, self.err.getvalue())
            self.assertEqual(self.mac.did.count(script), 5)
            self.assertEqual(self.mac.did.count("open"), 5)
            self.assertEqual(len(stores), 5)
            self.assertEqual(len(self.kept(key)[0]), 5)
        self.assertTrue(all(120 <= t < 130 for t in times), times)
        self.assertEqual(self.mac.running, {})
        self.assertFalse(any(Path(s).parent.exists() for s in stores))
        self.assertTrue(all(a.returncode == 0 for a in self.mac.awake))

    def test_a_stopped_step_goes_on_where_it_was(self):
        self.built()
        rounds = []

        def stop_in_the_third(name, options):
            if name == "burst-footprint.sh":
                rounds.append(name)
                if len(rounds) == 3:
                    raise KeyboardInterrupt
        self.mac.on_script = stop_in_the_third
        self.assertEqual(self.start("burst"), 130)
        self.assertEqual((len(self.kept("burst")[0]), self.mac.running), (2, {}))
        self.assertEqual(self.start("burst"), 0)
        self.assertEqual((len(rounds), len(self.kept("burst")[0])), (6, 5))
        self.assertEqual(self.start("burst"), 2)
        self.assertIn("this step is done", self.err.getvalue())

    def test_again_sets_the_old_rounds_aside_and_the_table_says_so(self):
        self.built()
        self.assertEqual(self.start("burst"), 0)
        for expected in (5, 10):
            self.assertEqual(self.start("burst", "--again"), 0)
            self.assertEqual(len(self.kept("burst")[0]), 5)
            self.assertEqual(len(list((self.results / "set-aside").iterdir())), expected)
        self.assertIn("burst: 0 round(s) didn't count, 10 set aside", self.out.getvalue())

    def test_something_that_starts_during_a_round_spoils_it(self):
        self.built()

        def meanwhile(name, options):
            if name == "burst-footprint.sh":
                self.mac.found = ["Maccy is running"]
        self.mac.on_script = meanwhile
        self.assertEqual(self.start("burst"), 1)
        good, spoiled = self.kept("burst")
        self.assertEqual((len(good), len(spoiled)), (0, 1))
        self.assertIn("Maccy", self.err.getvalue())

    def test_a_replaced_app_spoils_the_round(self):
        self.built()
        self.mac.on_script = lambda name, options: setattr(self.mac, "hash", OTHER if name == "burst-footprint.sh" else HASH)
        self.assertEqual(self.start("burst"), 1)
        self.assertEqual([len(part) for part in self.kept("burst")], [0, 1])

    def test_disturbed_measurements_do_not_count_but_bad_ones_do(self):
        self.built()
        report = self.mac.reports
        report["burst-footprint.sh"]["sampling_valid"] = False
        report["cpu-wakeups.sh"]["B11"]["pointer_still"] = {**B11, "hid_valid": False}
        report["copy-latency.sh"]["B09"]["status"] = "invalid_hid"
        report["scale-footprint.sh"]["B10"]["status"] = "incomplete"
        for key in ("burst", "processor", "copy", "scale"):
            with self.subTest(key):
                self.assertEqual(self.start(key), 1)
                self.assertEqual([len(part) for part in self.kept(key)], [0, 1])
        report["copy-latency.sh"]["B09"].update(status="over", all={"misses": 1, "max_ms": 3000.0})
        self.mac.codes["copy-latency.sh"] = 1
        self.assertEqual(self.start("copy"), 0)
        self.assertRegex(self.out.getvalue(), r"B09.*FAIL")

    def test_a_script_that_cannot_finish_leaves_no_result_and_no_orbit(self):
        self.built()
        for key, script in (("burst", "burst-footprint.sh"), ("burst", "bench-seed.sh"), ("disk", "retention-check.sh")):
            self.mac.codes = {script: 2}
            self.assertEqual(self.start(key), 1)
            self.assertEqual(self.kept(key), ([], []))
            self.assertEqual(self.mac.running, {})

    def test_b01s_median_goes_to_b02_and_b03_once_it_has_five_launches(self):
        self.built()
        self.start("after-use")
        self.assertEqual(self.mac.last_options, ["--owner-run"])
        self.put("memory", {"idle_mib": 21.5}, 5)
        for key in ("after-use", "burst"):
            self.start(key, "--again")
            self.assertEqual(self.mac.last_options, ["--owner-run", "--b1-median-mib", "21.5"])

    def test_the_copy_check_opens_orbit_off_the_screen_and_the_processor_check_the_ordinary_way(self):
        self.built()
        self.assertEqual(self.start("copy"), 0)
        self.assertIn("-OrbitBenchOffscreen", self.mac.last_open)
        self.assertEqual(self.start("processor"), 0)
        self.assertEqual(self.mac.last_open, ["/usr/bin/open", "-n", "-g", "/Applications/Orbit.app"])
        self.assertEqual(self.mac.did.count("cpu-wakeups.sh"), 5)

    def test_every_kept_file_holds_numbers_only(self):
        self.built()
        for key in ("after-use", "burst", "copy", "processor", "scale", "disk"):
            self.assertEqual(self.start(key), 0)
        for path in self.results.glob("*-*-*.json"):
            saved = json.loads(path.read_text())
            self.assertEqual(set(saved), {"step", "code_hash", "valid", "at", "numbers"})
            self.assertTrue(all(isinstance(v, (int, float, bool)) for v in saved["numbers"].values()), saved)
            self.assertNotIn("SECRET", path.read_text())
        with self.assertRaises(ValueError):
            day_steps.save(self.results, "burst", HASH, True, {"x": "words"}, 1)


class OwnOrbitTests(DayCase):
    def close_with(self, change, store="/s/store"):
        with self.assertRaises(Stopped):
            with day_steps.opened(self.mac, store):
                change()

    def test_only_the_orbit_it_opened_is_quit(self):
        self.mac.running = {}
        self.close_with(lambda: self.mac.running.update({"7": "Thu 1 " + day_guard.ORBIT}))
        self.assertEqual(list(self.mac.running), ["7"])

    def test_a_process_that_took_over_the_number_is_left_alone(self):
        self.close_with(lambda: self.mac.running.update({"51": "Thu 2 " + day_guard.ORBIT}))
        self.assertEqual(self.mac.running, {"51": "Thu 2 " + day_guard.ORBIT})

    def test_an_orbit_opened_in_the_same_moment_stops_the_round_and_stays(self):
        real = self.mac.output

        def output(*command):
            result = real(*command)
            self.mac.running["7"] = "Thu 1 " + day_guard.ORBIT
            return result
        self.mac.output = output
        for store in ("/s/store", None):
            self.mac.running = {}
            with self.subTest(store), self.assertRaisesRegex(Stopped, "another Orbit"):
                with day_steps.opened(self.mac, store):
                    self.fail("must not measure")
            self.assertIn("7", self.mac.running)
        self.assertNotIn("quit 7", self.mac.did)

    def test_an_orbit_that_comes_up_instead_of_ours_is_not_taken_for_ours(self):
        def output(*command):
            self.mac.running["7"] = "Thu 1 " + day_guard.ORBIT
            return 0, ""
        self.mac.output = output
        with self.assertRaisesRegex(Stopped, "another Orbit"), day_steps.opened(self.mac, "/s/store"):
            self.fail("must not measure")
        self.assertEqual((list(self.mac.running), self.mac.did), (["7"], []))

    def test_nothing_is_opened_beside_a_running_orbit(self):
        self.mac.running = {"7": "Thu 1 " + day_guard.ORBIT}
        with self.assertRaises(Refused), day_steps.opened(self.mac, "/s/store"):
            self.fail("must not open")
        self.assertNotIn("open", self.mac.did)

    def test_an_orbit_that_does_not_quit_is_reported_not_killed_harder(self):
        self.mac.stubborn = True
        with self.assertRaisesRegex(Stopped, "quit it yourself"), day_steps.opened(self.mac, "/s/store"):
            pass
        self.assertEqual(self.mac.did.count("quit 51"), 1)

    def test_an_orbit_that_dies_while_waiting_stops_the_round(self):
        with day_steps.opened(self.mac, "/s/store") as pid, contextlib.redirect_stderr(io.StringIO()):
            identity = self.mac.running.pop(pid)
            with self.assertRaises(Stopped):
                day_steps.wait(self.mac, 120)
            self.mac.running[pid] = identity

    def test_the_real_list_reads_only_the_installed_orbit(self):
        listed = (f"  12 Thu Dec 24 17:00:00 2026     {day_guard.ORBIT} -OrbitBenchHooks YES\n"
                  f"  13 Thu Dec 24 17:00:00 2026     {day_guard.ORBIT}Helper\n   1 Thu Dec 24 17:00:00 2026     /sbin/launchd\n")
        mac = day_steps.Mac()
        with patch.object(mac, "output", return_value=(0, listed)):
            self.assertEqual(list(mac.orbits()), ["12"])
        with patch.object(mac, "output", return_value=(1, "")), self.assertRaises(Stopped):
            mac.orbits()

    def test_a_stop_reaches_the_script_and_what_it_started_and_waits_for_its_cleanup(self):
        folder = self.home
        script = folder / "child.sh"
        script.write_text(f'#!/bin/bash\ntrap \'echo cleaned > "{folder}/cleaned"\' EXIT\ntouch "{folder}/up"\nsleep 60\n')
        script.chmod(0o700)
        mac = day_steps.Mac()

        def interrupted(child, *args, **kwargs):
            while not (folder / "up").exists():
                time.sleep(0.05)
            time.sleep(0.3)  # until bash is in its sleep
            raise KeyboardInterrupt
        with patch.object(subprocess.Popen, "communicate", interrupted), self.assertRaises(KeyboardInterrupt):
            mac.call(script)
        self.assertEqual((folder / "cleaned").read_text(), "cleaned\n")


class MemoryTests(DayCase):
    def setUp(self):
        super().setUp()
        self.root = self.home / "source"
        (self.root / "bench/results/raw").mkdir(parents=True)
        for name in ("bench/budgets.json", "features.json"):
            (self.root / name).write_text((HERE.parent / name).read_text())
        (self.root / "Packages/ClipCore").mkdir(parents=True)
        (self.root / day_steps.PINS).write_text(json.dumps({"pins": [{"identity": "grdb.swift", "state": "1"},
                                                                    {"identity": "keyboardshortcuts", "state": "3"}]}))
        self.gate = self.root / "mem-gate.sh"
        self.gate.write_text(PATCHED_GATE)
        self.enterContext(patch.object(day_steps, "ROOT", self.root))
        self.enterContext(patch.object(day_steps, "MEM_GATE", self.gate))
        self.mac.installed, self.runs, self.make_builds = False, 5, 1
        self.mac.on_script = self.gate_runs

    def gate_runs(self, name, options):
        self.assertEqual(name, "mem-gate.sh")
        if "--installed" not in options:
            for number in range(self.make_builds):
                (self.builds / f"mem-gate-build.{number}{len(self.mac.did)}").mkdir()
            self.mac.installed = True
        for number in range(1, min(self.runs, int(options[4])) + 1):
            self.mac.running = {"60": f"Thu {number} {day_guard.ORBIT} -OrbitBenchHooks YES -OrbitStoreDirectory /s/{number}"}
            if self.mac.watch:
                self.mac.watch()
            self.mac.running = {}
            self.mac.clock += 900
            dirty = "-dirty" if self.mac.changes.strip() and not self.mac.changes.startswith("??") else ""
            path = self.root / f"bench/results/raw/{COMMIT[:7]}{dirty}-full-run{number}.json"
            path.write_text(json.dumps({"idle_footprint_mb": 20.0 + number, "after_use_footprint_mb": 24.0,
                                        "peak_footprint_mb": 30.0, "cpu_percent_pointer_still": 0.1}))
            os.utime(path, (self.mac.clock, self.mac.clock))

    def test_it_records_the_build_mem_gate_installed_and_its_five_launches(self):
        self.assertEqual(self.start("memory"), 0, self.err.getvalue())
        self.assertEqual(self.mac.last_options, ["--owner-run", "--mode", "full", "--runs", "5"])
        self.assertEqual(day_steps.read_build(self.results), {"commit": COMMIT, "code_hash": HASH})
        self.assertEqual([r["idle_mib"] for r in self.kept("memory")[0]], [21, 22, 23, 24, 25])
        self.assertRegex(self.out.getvalue(), r"B01.*median 23.*pass")

    def test_todays_mem_gate_is_never_started(self):
        self.gate.write_text((HERE / "mem-gate.sh").read_text().replace("--owner-run)", ""))
        self.assertEqual(self.start("memory"), 2)
        self.assertIn("decision 1", self.err.getvalue())
        self.assertNothingStarted()

    def test_an_orbit_in_applications_is_never_replaced(self):
        self.mac.installed = True
        for record in (False, True):
            if record:
                self.built(OTHER)
            self.assertEqual(self.start("memory"), 2)
            self.assertIn("Drag it out first", self.err.getvalue())
        self.assertNothingStarted()

    def test_changed_sources_cannot_be_named_so_they_are_refused(self):
        self.mac.changes = " M App/Sources/Panels.swift\n"
        self.assertEqual(self.start("memory"), 2)
        self.assertNothingStarted()
        self.mac.changes = "?? bench/results/abc-full.json"
        self.assertEqual(self.start("memory"), 0)

    def test_a_build_that_is_not_proven_is_not_recorded(self):
        def other_app():
            self.mac.built = OTHER

        def two_builds():
            self.mac.built, self.make_builds = HASH, 2
        for change in (other_app, two_builds):
            change()
            self.mac.installed = False
            self.assertEqual(self.start("memory"), 1)
            self.assertIsNone(day_steps.read_build(self.results))
            self.assertEqual(self.kept("memory"), ([], []))

    def test_old_numbers_of_an_earlier_run_are_not_taken(self):
        self.gate_runs("mem-gate.sh", ["--owner-run", "--mode", "full", "--runs", "5"])
        for path in (self.root / "bench/results/raw").iterdir():
            os.utime(path, (1, 1))
        self.mac.installed, self.runs = False, 2
        self.assertEqual(self.start("memory"), 1)
        self.assertEqual(len(self.kept("memory")[0]), 2)

    def test_after_a_stop_it_goes_on_with_the_same_build_only_if_mem_gate_can(self):
        self.runs = 3
        self.assertEqual(self.start("memory"), 1)
        self.assertEqual(self.start("memory"), 2)
        self.assertIn("patch 7", self.err.getvalue())
        self.gate.write_text(PATCHED_GATE + " --installed) ;;\n")
        self.assertEqual(self.start("memory"), 0, self.err.getvalue())
        self.assertEqual(self.mac.last_options[4:], ["2", "--installed", HASH])
        self.assertEqual(len(self.kept("memory")[0]), 5)

    def test_a_stop_by_hand_keeps_the_build_and_the_finished_launches(self):
        def stopped(name, options):
            self.runs = 2
            self.gate_runs(name, options)
            raise KeyboardInterrupt
        self.mac.on_script = stopped
        self.assertEqual(self.start("memory"), 130)
        self.assertEqual(len(self.kept("memory")[0]), 2)
        self.assertEqual(day_steps.read_build(self.results)["code_hash"], HASH)

    def test_results_of_another_build_never_mix_in(self):
        self.built(OTHER)
        self.put("memory", {"idle_mib": 99.0}, 5, OTHER)
        self.assertEqual(self.start("memory"), 0, self.err.getvalue())
        self.assertEqual(len(self.kept("memory")[0]), 5)
        self.assertNotIn("99", self.out.getvalue())
        self.assertEqual(len(self.kept("memory", OTHER)[0]), 5)


def trace(counts, slow=(), milliseconds=10):
    """A made-up os-signpost export: `counts` finished intervals for each name."""
    rows, clock = [], 0
    outcomes = {"HoverPanelsVisible": "visible", "SearchResultsShown": "shown", "PastePosted": "posted"}
    for name, count in counts.items():
        for number in range(count):
            took = 400 if number < dict(slow).get(name, 0) else milliseconds
            for phase, at in (("Begin", clock), ("End", clock + took * 1_000_000)):
                data = f"outcome={outcomes[name]}" if name in outcomes and phase == "End" else ""
                rows.append(f"<row><event-time>{at}</event-time><process><pid>9</pid></process><event-type>{phase}</event-type>"
                            f"<signpost-name>{name}</signpost-name><os-signpost-identifier>{len(rows) // 2 + 1}</os-signpost-identifier>"
                            f"<subsystem>com.sunnybagal.orbit</subsystem><category>performance</category>"
                            f"<os-log-metadata>{data}</os-log-metadata></row>")
            clock += 1_000_000_000
    return ("<trace-query-result><node><schema name='os-signpost'/>" + "".join(rows) + "</node></trace-query-result>")


ALL = {name: 100 for name in ("HotkeyPanelsVisible", "HoverPanelsVisible", "VisibleThumbnails", "SearchResultsShown", "PastePosted")}


class SpeedTests(DayCase):
    def setUp(self):
        super().setUp()
        self.built()
        self.xml, real = trace(ALL), self.mac.output

        def output(*command):
            if "export" in command:
                Path(command[command.index("--output") + 1]).write_text(self.xml)
            return real(*command)
        self.mac.output = output

    def test_it_seeds_records_asks_and_keeps_the_numbers_not_the_recording(self):
        seeds = []
        self.mac.on_script = lambda name, options: seeds.append(options[2:])
        self.assertEqual(self.start("speed"), 0, self.err.getvalue())
        self.assertEqual(seeds, [["--scale", str(LARGE)]])
        self.assertEqual(self.mac.recorder.signals, [signal.SIGINT])
        numbers = self.kept("speed")[0][0]
        self.assertEqual((numbers["B04_p95_ms"], numbers["B08_count"], numbers["rows"]), (10, 100, LARGE))
        self.assertFalse(list(self.builds.rglob("*.xml")))
        self.assertRegex(self.out.getvalue(), r"B07 letter to results.*pass")
        self.assertRegex(self.out.getvalue(), r"B08 .*can't judge.*A004")

    def test_too_few_or_the_wrong_store_does_not_count_and_says_which(self):
        self.xml = trace({**ALL, "VisibleThumbnails": 99})
        self.assertEqual(self.start("speed"), 1)
        self.assertIn("B06 has 99 of 100", self.err.getvalue())
        self.xml, self.mac.store_rows = trace(ALL), SMALL
        self.assertEqual(self.start("speed"), 1)
        self.assertEqual([len(part) for part in self.kept("speed")], [0, 2])

    def test_slow_ones_fail(self):
        self.xml = trace(ALL, {"HotkeyPanelsVisible": 6})
        self.assertEqual(self.start("speed"), 0)
        self.assertRegex(self.out.getvalue(), r"B04 shortcut.*400 ms.*FAIL")

    def test_pastes_that_failed_count_as_slow_beside_a_hundred_good_ones(self):
        self.xml = trace({**ALL, "PastePosted": 106})
        for _ in range(6):
            self.xml = self.xml.replace("outcome=posted", "outcome=failed", 1)
        self.assertEqual(self.start("speed"), 0)
        self.assertRegex(self.out.getvalue(), r"B08 .*too many unfinished \(100\).*FAIL")

    def test_the_small_store_needs_only_opening_and_searching(self):
        self.mac.store_rows = SMALL
        self.xml = trace({"HotkeyPanelsVisible": 100, "SearchResultsShown": 100}, milliseconds=8)
        self.assertEqual(self.start("speed-small"), 0, self.err.getvalue())
        self.mac.store_rows, self.xml = LARGE, trace(ALL)
        self.assertEqual(self.start("speed"), 0)
        self.assertRegex(self.out.getvalue(), r"B10 shortcut.*\+2 ms.*can't judge.*decision 5")
        with patch.object(day_steps, "allowed_noise", return_value=1.0):
            self.assertEqual({row[3] for row in day_steps.table(self.results, {"code_hash": HASH}) if row[0].startswith(
                ("B10 shortcut", "B10 letter"))}, {"FAIL"})

    def test_a_recording_that_does_not_start_asks_you_for_nothing(self):
        self.mac.dead_recorder = True
        self.assertEqual(self.start("speed"), 1)
        self.assertNotIn("ask", self.mac.did)
        self.assertEqual(self.mac.running, {})


class TableTests(DayCase):
    def verdicts(self):
        return {row[0]: row for row in day_steps.table(self.results, {"code_hash": HASH})}

    def test_every_check_has_a_row_and_nothing_measured_is_never_a_pass(self):
        rows = day_steps.table(self.results, None)
        self.assertEqual({row[0][:3] for row in rows}, {f"B{n:02}" for n in range(1, 14)})
        self.assertEqual({row[3] for row in rows}, {"not measured"})

    def test_the_pass_rule_is_the_median_of_five_and_no_single_one_ten_percent_over(self):
        cases = [([20] * 5, "pass"), ([20] * 4, "not finished"), ([20] * 4 + [30.8], "pass"), ([20] * 4 + [30.9], "FAIL"),
                 ([28.1] * 5, "FAIL"), ([28.1] * 4, "not finished"), ([31], "FAIL")]
        for values, verdict in cases:
            with self.subTest(values):
                self.assertEqual(day_steps.judge_launches(values, 28), verdict)

    def test_b02_and_b03_are_judged_against_b01_and_not_without_it(self):
        self.put("after-use", {"after_use_mib": 26.0, "leaks": 0, "leaked_bytes": 0}, 5)
        self.assertEqual(self.verdicts()["B02 memory after heavy use"][3], "can't judge")
        self.put("memory", {"idle_mib": 20.0}, 5)
        row = self.verdicts()["B02 memory after heavy use"]
        self.assertEqual((row[2], row[3]), ("25 MiB", "FAIL"))

    def test_the_wake_up_number_that_cannot_fail_gives_no_pass(self):
        numbers = {"moving_cpu_percent": 0.5, "still_cpu_percent": 0.1, "moving_wakeups_per_s": 1.0,
                   "still_wakeups_per_s": 0.1, "wakeup_number_can_fail": False}
        self.put("processor", numbers, 5)
        rows = {row[0]: row[3] for row in day_steps.table(self.results, {"code_hash": HASH})}
        self.assertEqual(rows["B11 processor, at rest"], "pass")
        self.assertEqual(rows["B11 wake-ups, at rest"], "can't judge")
        day_steps.set_aside(self.results, "processor", {"code_hash": HASH})
        self.put("processor", {**numbers, "still_wakeups_per_s": 0.9, "wakeup_number_can_fail": True}, 5)
        rows = {row[0]: row[3] for row in day_steps.table(self.results, {"code_hash": HASH})}
        self.assertEqual((rows["B11 wake-ups, at rest"], rows["B11 wake-ups, pointer moving"]), ("FAIL", "pass"))

    def test_leaks_are_not_a_pass_and_not_a_fail_until_someone_looks(self):
        self.put("after-use", {"after_use_mib": 20.0, "leaks": 0, "leaked_bytes": 0}, 4)
        self.assertEqual(self.verdicts()["B12 leaks"][3], "not finished")
        self.put("after-use", {"after_use_mib": 20.0, "leaks": 2, "leaked_bytes": 64})
        self.assertEqual(self.verdicts()["B12 leaks"][3], "can't judge")

    def test_the_noise_limit_is_read_once_it_has_a_number(self):
        self.assertIsNone(day_steps.allowed_noise())
        with tempfile.TemporaryDirectory() as folder, patch.object(day_steps, "ROOT", Path(folder)):
            text = "B4 and B7 p95 within budget and no more than 5 ms above their p95 at 1,000 rows."
            (Path(folder) / "features.json").write_text(json.dumps({"features": [{"id": "B10", "description": text}]}))
            self.assertEqual(day_steps.allowed_noise(), 5)


class SourceTests(unittest.TestCase):
    def test_no_way_around_the_start_word_or_the_guard(self):
        source = (HERE / "day_steps.py").read_text()
        self.assertEqual(len(re.findall(r"os\.kill\(", source)), 1)
        for word in ("rmtree", "unlink", "rm -", "killall", "pkill", "SIGKILL", "environ.get"):
            self.assertNotIn(word, source)
        self.assertIn('exec python3 -B "$HERE/day_steps.py" "$@"', (HERE / "test-day.sh").read_text())


if __name__ == "__main__":
    unittest.main()

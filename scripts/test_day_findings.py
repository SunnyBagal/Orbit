"""What the check of the day command found (T365), on the same made-up Mac as test_day_steps.py."""
import contextlib
import io
import json
import os
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import day_guard
import day_steps
import orbit_work
import own_clip
import scale_footprint
import test_day_guard as guard_tests
import test_day_steps as day
from day_steps import LARGE, SMALL, Refused, Stopped
from test_day_steps import B11, COMMIT, HASH, OTHER

HERE = Path(__file__).resolve().parent
COPYING = {"copy": "copy-latency.sh", "burst": "burst-footprint.sh"}


class FindingCase(day.DayCase):
    def setUp(self):
        super().setUp()
        self.built()

    def row(self, name):
        return next(row for row in day_steps.table(self.results, {"code_hash": HASH}) if row[0].startswith(name))

    def leave_a_clip(self, *_):
        """What the copying scripts do: change the clipboard and note the number."""
        self.mac.count += 20
        Path(os.environ["ORBIT_OWN_CLIP"]).write_text(f"{self.mac.count}\n")


class RealHistoryTests(FindingCase):
    """Only the processor check may open your real history."""

    def opened_with(self, key):
        opened, real = [], self.mac.output

        def output(*command):
            if str(command[0]).endswith("/open"):
                opened.append([str(part) for part in command])
            return real(*command)
        self.mac.output = output
        self.assertEqual(self.start(key), 0, self.err.getvalue())
        return opened

    def test_every_step_on_made_up_clips_opens_orbit_with_exactly_these_words(self):
        for key in ("after-use", "burst", "copy"):
            with self.subTest(key):
                stores = []
                self.mac.on_script = lambda name, options: name == "bench-seed.sh" and stores.append(options[1])
                off = ["-OrbitBenchOffscreen", "YES"] if key == "copy" else []
                opened = self.opened_with(key)
                self.assertEqual(opened, [["/usr/bin/open", "-n", "-g", "/Applications/Orbit.app", "--args", "-OrbitBenchHooks",
                                           "YES", *off, "-OrbitStoreDirectory", store] for store in stores])
                self.assertTrue(opened)

    def test_a_command_that_would_open_the_real_history_is_stopped_before_it_starts(self):
        good = ["open", "-n", "-g", "app", "--args", "-OrbitBenchHooks", "YES", "-OrbitStoreDirectory", "/s"]
        day_steps.refuse_real_history(good, "/s")
        for number, word in ((5, "-Other"), (6, "NO"), (7, "-Other"), (8, "/other")):
            with self.subTest(word), self.assertRaisesRegex(Refused, "real history"):
                day_steps.refuse_real_history([*good[:number], word, *good[number + 1:]], "/s")
        with self.assertRaises(Refused):
            day_steps.refuse_real_history(good[:4], "/s")

    def test_a_wrong_command_opens_nothing_in_any_step(self):
        with patch.object(day_steps, "APP", "-OrbitBenchHooks"):  # any command that says it twice
            with self.assertRaises(Refused), day_steps.opened(self.mac, "/s/store"):
                self.fail("must not open")
        self.assertNotIn("open", self.mac.did)

    def test_an_orbit_that_has_not_opened_the_made_up_clips_is_not_measured(self):
        self.mac.blind = True
        for key, script in (("after-use", "churn-leaks.sh"), *COPYING.items(), ("speed", "ask")):
            with self.subTest(key):
                self.assertEqual(self.start(key), 1)
                self.assertIn("without the made-up clips", self.err.getvalue())
                self.assertNotIn(script, self.mac.did)
                self.assertEqual((self.kept(key), self.mac.running), (([], []), {}))


class ClipboardTests(FindingCase):
    def script(self, key, then=lambda: None):
        def on_script(name, options):
            if name == COPYING[key]:
                self.leave_a_clip()
                then()
        self.mac.on_script = on_script

    def test_the_last_made_up_clip_goes_after_every_round(self):
        for key, rounds in (("copy", 1), ("burst", 5)):
            self.mac.emptied.clear()
            self.script(key)
            self.assertEqual(self.start(key), 0, self.err.getvalue())
            self.assertEqual(len(self.mac.emptied), rounds)
            self.assertIn("It is empty now", self.err.getvalue())

    def test_a_copy_of_yours_made_since_stays(self):
        self.script("copy", lambda: setattr(self.mac, "count", self.mac.count + 1))
        self.assertEqual(self.start("copy"), 0)
        self.assertEqual(self.mac.emptied, [])

    def test_it_goes_after_control_c_and_after_a_failure_too(self):
        for problem, code in ((KeyboardInterrupt, 130), (Stopped, 1)):
            def fail():
                raise problem("x")
            self.mac.emptied.clear()
            self.script("copy", fail)
            self.assertEqual(self.start("copy"), code)
            self.assertEqual((len(self.mac.emptied), self.mac.running), (1, {}))

    def test_what_a_forced_stop_left_goes_when_the_next_step_starts(self):
        os.environ["ORBIT_OWN_CLIP"] = str(self.mac.clip_note())
        self.leave_a_clip()
        self.assertEqual(self.start("processor"), 0, self.err.getvalue())
        self.assertEqual(len(self.mac.emptied), 1)

    def test_step_5_opens_nothing_while_a_test_clip_may_be_there(self):
        self.mac.empty_clip = lambda count: False
        os.environ["ORBIT_OWN_CLIP"] = str(self.mac.clip_note())
        for case in ("noted", "by_orbit", "test_clip"):
            self.mac.count, self.mac.by_orbit, self.mac.test_clip = 90, case == "by_orbit", case == "test_clip"
            Path(os.environ["ORBIT_OWN_CLIP"]).write_text("90" if case == "noted" else "3")
            with self.subTest(case):
                self.assertEqual(self.start("processor"), 2)
                self.assertIn("Copy any word first", self.err.getvalue())
                self.assertNotIn("open", self.mac.did)

    def test_a_clipboard_that_cannot_be_looked_at_is_said_and_keeps_step_5_closed(self):
        def broken():
            raise ValueError
        self.mac.clip = broken
        self.assertEqual(self.start("copy"), 0)
        self.assertIn("Copy any word before you open your own Orbit", self.err.getvalue())
        self.mac.did.clear()
        self.assertEqual(self.start("processor"), 1)
        self.assertNotIn("open", self.mac.did)


class PasteTests(day.SpeedTests):
    """Step 2: Orbit writes what you paste, so there is no number of ours."""

    def pasted(self, stored, new_count=30, by_orbit=True):
        def ask(text):
            self.mac.count, self.mac.by_orbit = new_count, by_orbit
        self.mac.ask, self.mac.stored = ask, stored
        self.mac.emptied.clear()
        self.assertEqual(self.start("speed", "--again"), 0, self.err.getvalue())
        return self.mac.emptied

    def test_a_pasted_made_up_clip_goes(self):
        self.assertEqual(self.pasted(0), [30])

    def test_your_own_copy_stays_pasted_by_orbit_or_not(self):
        self.assertEqual(self.pasted(0, by_orbit=False), [])
        self.assertEqual(self.pasted(1), [])
        self.assertIn("Something may have been copied", self.err.getvalue())

    def test_a_copy_of_yours_is_seen_by_when_it_was_made(self):
        def ask(text):
            self.mac.count, self.mac.by_orbit, made = 30, True, self.mac.clock
            self.mac.copied_since = lambda store, moment: int(made >= moment)
        self.mac.ask = ask
        self.assertEqual(self.start("speed"), 0, self.err.getvalue())
        self.assertEqual(self.mac.emptied, [])

    def test_without_a_count_of_your_copies_nothing_is_emptied(self):
        def unreadable(store, moment):
            raise sqlite3.OperationalError
        self.mac.copied_since = unreadable
        self.assertEqual(self.pasted(0), [])
        self.assertIn("Copy any word", self.err.getvalue())

    def test_what_was_there_before_stays(self):
        self.mac.count, self.mac.by_orbit = 30, True
        self.assertEqual(self.pasted(0), [])


class CloseTests(FindingCase):
    def test_control_c_in_the_first_moments_still_closes_the_orbit_that_comes_up(self):
        for store in ("/s/store", None):
            for late in (1, 2, 5):
                with self.subTest((store, late)):
                    looks, real = [], day.FakeMac.orbits
                    self.mac.orbits = lambda: looks.append(1) or (real(self.mac) if len(looks) > late else {})
                    self.mac.sleep = lambda seconds: (_ for _ in ()).throw(KeyboardInterrupt) if len(looks) == 2 else None
                    with contextlib.suppress(KeyboardInterrupt), day_steps.opened(self.mac, store):
                        raise KeyboardInterrupt
                    self.assertEqual(self.mac.running, {})

    def test_control_c_while_macos_opens_it_counts_too(self):
        real = self.mac.output

        def output(*command):
            real(*command)
            raise KeyboardInterrupt
        self.mac.output = output
        with self.assertRaises(KeyboardInterrupt), day_steps.opened(self.mac, "/s/store"):
            self.fail("must not measure")
        self.assertEqual(self.mac.running, {})

    def test_a_second_control_c_does_not_cut_the_closing_short(self):
        ignored = []
        with patch.object(signal, "signal", lambda kind, handler: ignored.append((kind, handler))):
            with day_steps.opened(self.mac, "/s/store"):
                self.mac.terminate = lambda pid: (self.assertEqual({kind for kind, handler in ignored if handler == signal.SIG_IGN},
                                                                   {signal.SIGINT, signal.SIGTERM, signal.SIGHUP}),
                                                  self.mac.running.pop(pid))
        self.assertEqual(self.mac.running, {})

    def test_orbit_is_asked_to_quit_not_killed(self):
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
        day_steps.Mac().terminate(str(child.pid))
        self.assertEqual(child.wait(timeout=20), -signal.SIGTERM)

    def test_closing_the_terminal_or_a_quit_signal_stops_the_step_like_control_c(self):
        program = ("import os, signal, sys, time, day_steps\n"
                   "def run_step(*_):\n    os.kill(os.getpid(), int(sys.argv[1])); time.sleep(20)\n"
                   "day_steps.run_step = run_step\nsys.exit(day_steps.main(['step', '4', '--owner-run'], object()))")
        for kind in (signal.SIGHUP, signal.SIGTERM):
            done = subprocess.run([sys.executable, "-B", "-c", program, str(int(kind))], cwd=HERE, capture_output=True, text=True,
                                  env=dict(os.environ, HOME=str(self.home)), timeout=15)
            self.assertEqual(done.returncode, 130, done.stderr)
            self.assertIn("Stopped by you", done.stderr)


class VerdictTests(FindingCase):
    def test_slow_copies_fail_b09(self):
        for slowest, verdict in ((1000.0, "pass"), (1001.0, "FAIL")):
            self.mac.reports["copy-latency.sh"]["B09"].update(status="over", all={"misses": 0, "max_ms": slowest})
            self.assertEqual(self.start("copy", "--again"), 0)
            self.assertEqual(self.row("B09")[3], verdict)

    def test_the_last_of_several_rounds_is_the_one_that_is_judged(self):
        for slowest in (640.0, 3000.0):
            self.put("copy", {"missed": 0, "slowest_ms": slowest, "copies": 20})
        self.assertEqual(self.row("B09")[3], "FAIL")

    def test_too_much_memory_with_many_clips_fails_b10_and_too_much_disk_fails_b13(self):
        for key, script, name in (("scale", "scale-footprint.sh", "B10 memory"), ("disk", "retention-check.sh", "B13")):
            report = self.mac.reports[script]
            for good in (True, False):
                (report["B10"] if key == "scale" else report)["passed"] = good
                self.assertEqual(self.start(key, "--again"), 0)
                self.assertEqual(self.row(name)[3], "pass" if good else "FAIL")

    def test_a_cleanup_that_had_nothing_to_clean_does_not_count(self):
        self.mac.reports["retention-check.sh"]["seed_over_budget"] = False
        self.assertEqual(self.start("disk"), 1)
        self.assertEqual([len(part) for part in self.kept("disk")], [0, 1])

    def test_every_speed_limit_is_the_one_in_the_budgets(self):
        limits = {"B04": 50, "B05": 50, "B06": 100, "B07": 50, "B08": 30}
        for over in (0, 0.1):
            day_steps.set_aside(self.results, "speed", {"code_hash": HASH})
            self.put("speed", {f"{name}_{what}": number for name, limit in limits.items()
                               for what, number in (("p95_ms", limit + over), ("p50_ms", 5), ("count", 100))})
            for name in limits:
                self.assertEqual(self.row(name)[3], "FAIL" if over else "can't judge" if name == "B08" else "pass", name)
                self.assertIn("half within 5,", self.row(name)[1])

    def test_at_rest_the_processor_is_judged_by_the_limit_for_rest(self):
        self.mac.reports["cpu-wakeups.sh"]["B11"] = {"pointer_moving": {**B11, "cpu_percent": 0.9},
                                                     "pointer_still": {**B11, "cpu_percent": 0.4}}
        self.assertEqual(self.start("processor"), 0)
        self.assertEqual((self.row("B11 processor, pointer moving")[3], self.row("B11 processor, at rest")[3]), ("pass", "FAIL"))

    def test_the_processor_check_waits_two_minutes_after_opening(self):
        waits, real = [], self.mac.output

        def output(*command):
            if str(command[0]).endswith("/open"):
                self.opened_at = self.mac.clock
            return real(*command)
        self.mac.output = output
        self.mac.on_script = lambda name, options: waits.append(self.mac.clock - self.opened_at)
        self.assertEqual(self.start("processor"), 0)
        self.assertEqual(len(waits), 5)
        self.assertGreaterEqual(min(waits), 120)

    def test_b03_is_judged_by_the_peak_during_the_pictures(self):
        self.mac.reports["burst-footprint.sh"].update(peak_mib=400.0, baseline_mib=21.0)
        self.assertEqual(self.start("burst"), 0)
        self.assertEqual({r["peak_mib"] for r in self.kept("burst")[0]}, {400})
        self.assertEqual(self.row("B03")[3], "FAIL")

    def test_b03_needs_pictures_in_the_store_and_all_of_them_for_a_pass(self):
        self.mac.stored = 0
        self.assertEqual(self.start("burst"), 1)
        self.assertEqual([len(part) for part in self.kept("burst")], [0, 1])
        self.put("memory", {"idle_mib": 20.0}, 5)
        for self.mac.stored, verdict in ((20, "pass"), (11, "can't judge")):
            self.assertEqual(self.start("burst", "--again"), 0)
            self.assertEqual(self.row("B03")[3], verdict)
        self.assertIn("missed up to 9", self.row("B03")[4])

    def test_only_what_came_in_during_the_pictures_is_counted_as_stored(self):
        clips = []

        def on_script(name, options):
            if name == "bench-seed.sh":
                clips[:] = [self.mac.clock] * 1000
            else:
                clips.extend([self.mac.clock] * 20)
        self.mac.on_script = on_script
        self.mac.copied_since = lambda store, moment: sum(made >= moment for made in clips)
        self.assertEqual(self.start("burst"), 0)
        self.assertEqual([r["stored"] for r in self.kept("burst")[0]], [20] * 5)

    def test_a_saving_pause_left_on_refuses_step_5(self):
        self.mac.paused = (0, "1\n")
        self.assertEqual(self.start("processor"), 2)
        self.assertIn("paused", self.err.getvalue())
        self.assertNothingStarted()


class LockTests(FindingCase):
    def test_a_locked_or_unreadable_screen_is_a_reason(self):
        for lock in ('"IOConsoleLocked" = Yes', ""):
            self.assertEqual(guard_tests.why(guard_tests.QUIET, lock=lock), [day_guard.LOCKED])

    def test_a_lock_during_the_round_spoils_it_even_if_it_is_open_again(self):
        self.mac.on_script = lambda name, options: name == "burst-footprint.sh" and self.mac.locked_at.append(self.mac.clock)
        self.assertEqual(self.start("burst"), 1)
        self.assertIn("locked", self.err.getvalue())
        self.assertEqual([len(part) for part in self.kept("burst")], [0, 1])
        self.mac.on_script = lambda name, options: None
        self.assertEqual(self.start("burst"), 0, "the next round starts clean")

    def test_the_real_mac_looks_while_it_waits_and_while_a_script_runs(self):
        mac, script = day_steps.Mac(), self.home / "slow.sh"
        script.write_text("#!/bin/bash\nsleep 1.2\necho done\n")
        script.chmod(0o700)
        watched = []
        with patch.object(day_steps, "GLANCE_SECONDS", 0.2), patch.object(day_guard, "locked", return_value=True):
            self.assertEqual(mac.call(script, watch=lambda: watched.append(1)), (0, "done\n"))
            self.assertGreater(min(len(mac.locked_at), len(watched)), 1)
        self.mac.glance = lambda: self.mac.locked_at.append(self.mac.clock)
        with day_steps.opened(self.mac, "/s/store"), contextlib.redirect_stderr(io.StringIO()):
            day_steps.wait(self.mac, 20)
        self.assertEqual(len(self.mac.locked_at), 4)


class RealMacTests(unittest.TestCase):
    def test_a_screen_locked_for_a_minute_during_a_script_is_seen(self):
        clock = [0]

        class Script:
            returncode = 0

            def communicate(self, timeout):
                clock[0] += timeout
                if clock[0] < 600:
                    raise subprocess.TimeoutExpired("x", timeout)
                return "", None
        mac = day_steps.Mac()
        with patch.object(day_steps.subprocess, "Popen", return_value=Script()), \
             patch.object(day_guard, "locked", lambda: 300 <= clock[0] < 360):
            mac.call("x")
        self.assertTrue(mac.locked_at)

    def test_the_display_is_kept_awake_too_and_only_as_long_as_the_step_runs(self):
        with patch.object(day_steps.subprocess, "Popen") as started:
            day_steps.Mac().keep_awake()
        self.assertEqual(started.call_args.args[0], ["/usr/bin/caffeinate", "-di", "-w", str(os.getpid())])

    def test_an_app_whose_signature_is_not_valid_has_no_hash(self):
        mac = day_steps.Mac()
        for valid in (True, False):
            with patch.object(mac, "output", lambda *command: (int("--verify" in command and not valid), f"CDHash={HASH}\n")):
                self.assertEqual(day_steps.installed_hash(mac), HASH if valid else None)


class FirstStepTests(day.MemoryTests):
    REWRITTEN = f" M {day_steps.PINS}"

    def stop_and_go_on(self, first=3):
        self.runs = first
        self.assertEqual(self.start("memory"), 1)
        self.runs = 5
        self.gate.write_text(day.PATCHED_GATE + " --installed) ;;\n")

    def test_it_goes_on_although_the_build_rewrote_package_resolved(self):
        self.stop_and_go_on()
        self.mac.changes = self.REWRITTEN
        self.assertEqual(self.start("memory"), 0, self.err.getvalue())
        self.assertEqual(len(self.kept("memory")[0]), 5, "mem-gate.sh now writes its numbers under another name")

    def test_no_other_change_is_let_through(self):
        for changes in (self.REWRITTEN + "\n M App/Sources/Panels.swift", f"?? {day_steps.PINS}.txt", f"M  {day_steps.PINS}",
                        f" D {day_steps.PINS}"):
            with self.subTest(changes):
                self.mac.changes = changes
                self.assertEqual(self.start("memory"), 2)
        self.assertNothingStarted()

    def test_another_version_in_package_resolved_is_refused(self):
        self.mac.changes = self.REWRITTEN
        for text in (json.dumps({"pins": [{"identity": "grdb.swift", "state": "2"}]}), "{}", "x"):
            (self.root / day_steps.PINS).write_text(text)
            self.assertEqual(self.start("memory"), 2)
        self.assertNothingStarted()

    def test_every_version_that_was_there_must_still_be_there(self):
        def pins(shortcuts):
            return json.dumps({"pins": [{"identity": "grdb.swift", "state": "1"}, {"identity": "keyboardshortcuts", "state": shortcuts}]})
        with patch.object(day_steps, "git", lambda *_: pins("3")):
            for now, same in (("3", True), ("4", False)):
                (self.root / day_steps.PINS).write_text(pins(now))
                self.assertEqual(day_steps.same_pins(self.mac), same)

    def test_a_round_without_a_memory_number_does_not_count(self):
        def without(name, options):
            self.gate_runs(name, options)
            path = self.root / f"bench/results/raw/{COMMIT[:7]}-full-run2.json"
            made = path.stat().st_mtime
            path.write_text(json.dumps({**json.loads(path.read_text()), "idle_footprint_mb": None}))
            os.utime(path, (made, made))
        self.mac.on_script = without
        self.assertEqual(self.start("memory"), 1)
        self.assertEqual([r["idle_mib"] for r in self.kept("memory")[0]], [21, 23, 24, 25])

    def test_it_does_not_go_on_from_another_commit(self):
        self.stop_and_go_on()
        self.mac.did.clear()
        self.mac.head = "d" * 40
        self.assertEqual(self.start("memory"), 2)
        self.assertIn("another commit", self.err.getvalue())
        self.assertNothingStarted()

    def test_rounds_beside_a_clipboard_manager_do_not_count(self):
        def beside(name, options):
            self.gate_runs(name, options)
            self.mac.found = ["Maccy is running"]
        self.mac.on_script = beside
        self.assertEqual(self.start("memory"), 1)
        self.assertEqual([len(part) for part in self.kept("memory")], [0, 5])

    def test_a_lock_spoils_only_its_own_round_and_one_after_the_end_spoils_none(self):
        def locked(name, options):
            self.gate_runs(name, options)
            self.mac.locked_at = [1000 + 900 + 5]  # in the second round
            self.mac.found = [day_guard.LOCKED]
        self.mac.on_script = locked
        self.assertEqual(self.start("memory"), 1)
        self.assertEqual([r["idle_mib"] for r in self.kept("memory")[0]], [21, 23, 24, 25])

    def test_rounds_without_the_made_up_clips_open_do_not_count(self):
        self.mac.blind = True
        self.assertEqual(self.start("memory"), 1)
        self.assertEqual([len(part) for part in self.kept("memory")], [0, 5])
        self.assertIn("never seen with the made-up clips", self.err.getvalue())

    def test_a_round_that_names_another_build_is_not_taken(self):
        def named(name, options):
            self.gate_runs(name, options)
            for number, code_hash in ((1, HASH), (2, OTHER)):
                path = self.root / f"bench/results/raw/{COMMIT[:7]}-full-run{number}.json"
                path.write_text(json.dumps({**json.loads(path.read_text()), "code_hash": code_hash}))
                os.utime(path, (1000 + 900 * number,) * 2)
        self.mac.on_script = named
        self.assertEqual(self.start("memory"), 1)
        self.assertEqual([r["idle_mib"] for r in self.kept("memory")[0]], [21, 23, 24, 25])

    def test_files_of_an_earlier_run_leave_no_trace_at_all(self):
        self.gate_runs("mem-gate.sh", ["--owner-run", "--mode", "full", "--runs", "5"])
        for path in (self.root / "bench/results/raw").iterdir():
            os.utime(path, (1, 1))
        self.mac.installed, self.runs = False, 2
        self.assertEqual(self.start("memory"), 1)
        self.assertEqual([len(part) for part in self.kept("memory")], [2, 0])

    def test_shorter_waits_from_the_shell_never_reach_the_gate(self):
        script = self.home / "gate.sh"
        script.write_text('#!/bin/bash\necho "${ORBIT_GATE_IDLE_SECONDS:-120} ${ORBIT_GATE_SETTLE_SECONDS:-90} $OTHER"\n')
        script.chmod(0o700)
        with patch.dict(os.environ, ORBIT_GATE_IDLE_SECONDS="3", ORBIT_GATE_SETTLE_SECONDS="1", OTHER="kept"):
            self.assertEqual(day_steps.Mac().call(script), (0, "120 90 kept\n"))


class SameBuildTests(FindingCase):
    def shown(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            day_steps.main(["table"], self.mac)
        return next(line for line in out.getvalue().splitlines() if line.startswith("Test copy"))

    def test_the_table_says_when_the_test_copy_is_another_build(self):
        self.assertIn("there is none", self.shown())
        self.mac.has_copy = True
        self.assertIn("the same build", self.shown())
        self.mac.uuids = ["AAAA", "BBBB"]
        self.assertIn("ANOTHER BUILD", self.shown())
        for uuids in (["", ""], ["AAAA", ""]):
            self.mac.uuids = uuids
            self.assertIn("can't be compared", self.shown())
        self.mac.uuids, self.mac.hash = ["AAAA", "AAAA"], OTHER
        self.assertIn("isn't the one step 1 installed", self.shown())


class OpenStoreTests(unittest.TestCase):
    """The look at the open store, with stand-ins for ps and lsof."""

    def look(self, held):
        with tempfile.TemporaryDirectory(dir=orbit_work.builds()) as folder:
            store = Path(folder).resolve() / "store"
            store.mkdir()
            (store / ".orbit-bench.json").write_text('{"version": 1, "itemCount": 5}')
            for name in (".orbit-bench.lock", "orbit.sqlite"):
                (store / name).touch()

            def run(command, **options):
                if command[0] == "/bin/ps":
                    return subprocess.CompletedProcess(command, 0, f"/x -OrbitBenchHooks YES -OrbitStoreDirectory {store}\n", "")
                self.assertEqual(command[:4], ["/usr/sbin/lsof", "-a", "-p", "42"])
                if Path(command[-1]).name not in held:
                    raise subprocess.CalledProcessError(1, command)
            with patch.object(orbit_work.subprocess, "run", run):
                return day_steps.Mac().history_open("42", store), day_steps.Mac().history_open("42", store.parent)

    def test_the_lock_alone_is_not_an_open_history(self):
        self.assertEqual(self.look({".orbit-bench.lock", "orbit.sqlite"}), (True, False))
        self.assertEqual(self.look({".orbit-bench.lock"}), (False, False))
        self.assertEqual(self.look({"orbit.sqlite"}), (False, False))

    def test_b10_measures_no_orbit_without_its_store(self):
        class Child:
            pid, returncode = 42, None
            def poll(self): return self.returncode
            def terminate(self): self.returncode = 0
            def wait(self, timeout=None): return 0
        child, measured = Child(), []
        with patch.object(scale_footprint, "ensure_no_orbit_running"), \
             patch.object(scale_footprint.subprocess, "Popen", return_value=child), \
             patch.object(scale_footprint.subprocess, "run", side_effect=lambda *a, **k: measured.append(1)), \
             patch.object(orbit_work, "require_open_history", side_effect=ValueError) as asked, self.assertRaises(ValueError):
            scale_footprint.measure_launch_footprint_bytes("fake", "/s", 0)
        asked.assert_called_once_with(42, Path("/s"))
        self.assertEqual((measured, child.returncode), ([], 0))

    def test_clips_copied_since_are_counted_read_only(self):
        with tempfile.TemporaryDirectory() as folder:
            with contextlib.closing(sqlite3.connect(Path(folder) / "orbit.sqlite")) as connection, connection:
                connection.execute("CREATE TABLE item (firstCopiedAt DOUBLE)")
                connection.executemany("INSERT INTO item VALUES (?)", [(1,), (99,), (100,), (101,)])
            self.assertEqual(day_steps.Mac().copied_since(folder, 100), 2)


# The cases of the borrowed classes run in their own file.
for borrowed in (PasteTests, FirstStepTests):
    for name in dir(borrowed):
        if name.startswith("test_") and name not in vars(borrowed):
            setattr(borrowed, name, None)


if __name__ == "__main__":
    unittest.main()

"""Control-C during the day of the checks, as a real signal, on the made-up Mac of test_day_steps.py."""
import os
import signal
import sys
import threading
import time
import unittest
from unittest.mock import patch

import day_guard
import day_steps
import test_day_findings as findings
import test_day_steps as day

SIGNAL = signal.signal  # the made-up Mac replaces it
KINDS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


def press(kind=signal.SIGINT):
    os.kill(os.getpid(), kind)


class RealSignals:
    def setUp(self):
        super().setUp()
        for kind in KINDS:
            self.addCleanup(SIGNAL, kind, signal.getsignal(kind))
        self.enterContext(patch.object(signal, "signal", SIGNAL))
        SIGNAL(signal.SIGINT, signal.default_int_handler)


class StopTests(RealSignals, findings.FindingCase):
    def test_a_second_control_c_still_waits_for_the_script_to_clean_up(self):
        script, log = self.home / "slow.sh", self.home / "log"
        script.write_text(f"#!/bin/bash\ntrap 'sleep 2; echo cleaned >>{log}; exit 130' INT\necho up >>{log}\n"
                          "while :; do sleep 0.1; done\n")
        script.chmod(0o700)

        def twice():
            while not log.exists():
                time.sleep(0.05)
            for _ in range(2):
                time.sleep(0.5)
                press()
        threading.Thread(target=twice, daemon=True).start()
        with self.assertRaises(KeyboardInterrupt):
            day_steps.Mac().call(script)
        self.assertEqual(log.read_text().split(), ["up", "cleaned"])

    def test_control_c_while_the_clipboard_is_emptied_does_not_cut_it_short(self):
        self.mac.on_script = lambda name, options: name == "copy-latency.sh" and self.leave_a_clip()
        look = self.mac.clip

        def pressed():
            for kind in KINDS:
                press(kind)
            return look()
        self.mac.clip = pressed
        self.assertEqual(self.start("copy"), 0, self.err.getvalue())
        self.assertEqual(len(self.mac.emptied), 1)

    def test_control_c_works_again_after_each_clean_up(self):
        rounds = []

        def second_round(name, options):
            if name == "burst-footprint.sh":
                rounds.append(name)
                if len(rounds) == 2:
                    press()
        self.mac.on_script = second_round
        self.assertEqual(self.start("burst"), 130)
        self.assertEqual((len(rounds), len(self.kept("burst")[0])), (2, 1))

    def test_a_recording_that_was_stopped_is_not_waited_for_long(self):
        waits = []

        class Recorder(day.Recorder):
            def wait(self, timeout=None):
                waits.append(timeout)
        self.mac.record = lambda *_: Recorder()
        for stopped in (False, True):
            self.mac.ask = lambda text: press() if stopped else None
            self.start("speed", "--again")
        self.assertEqual((waits[0], waits[1] <= 30), (300, True))


class FirstStepStopTests(RealSignals, day.MemoryTests):
    def begin_again(self):
        """A fresh made-up Mac, for the next place of the second press."""
        self.doCleanups()
        self.setUp()

    def stopped_after_three(self, second=0):
        """The first press comes after three rounds, the second at the given line of what runs then. How many lines ran?"""
        lines = [0]

        def local(frame, event, arg):
            if event == "line":
                lines[0] += 1
                if lines[0] == second:
                    press()
            return local

        def gate(name, options):
            self.runs = 3
            self.gate_runs(name, options)
            sys.settrace(lambda frame, *_: local if frame.f_code.co_filename.endswith("day_steps.py") else None)
            press()
        self.mac.on_script = gate
        before = sys.gettrace()
        try:
            code = self.start("memory")
        finally:
            sys.settrace(before)
        self.assertEqual((code, len(self.kept("memory")[0]), day_steps.read_build(self.results)),
                         (130, 3, {"commit": day.COMMIT, "code_hash": day.HASH}), f"second press at line {second}")
        return lines[0]

    def test_a_second_control_c_anywhere_loses_no_round_and_no_proof(self):
        for second in range(1, self.stopped_after_three() + 1, 3):
            self.begin_again()
            self.stopped_after_three(second)

    def test_a_first_control_c_while_the_rounds_are_saved_loses_none(self):
        save = day_steps.save

        def pressed(*arguments):
            press()
            save(*arguments)
        with patch.object(day_steps, "save", pressed):
            self.start("memory")
        self.assertEqual(len(self.kept("memory")[0]), 5)

    def left_running(self, command, gone_after):
        """mem-gate.sh ended after three rounds, and an Orbit is still there for so many seconds."""
        def gate(name, options):
            self.runs = 3
            self.gate_runs(name, options)
            self.mac.running = {"60": f"Thu 3 {day_guard.ORBIT}{command}"}
            gone = self.mac.clock + gone_after
            orbits = type(self.mac).orbits
            self.mac.sleep = lambda seconds: (setattr(self.mac, "clock", self.mac.clock + seconds),
                                              self.mac.clock >= gone and self.mac.running.clear())
            self.assertTrue(orbits(self.mac))
            press()
        self.mac.on_script = gate
        self.assertEqual(self.start("memory"), 130)
        return [len(part) for part in self.kept("memory")]

    def test_rounds_count_although_mem_gate_was_still_closing_its_orbit(self):
        for gone_after in (3, 1_000_000):
            with self.subTest(gone_after):
                self.assertEqual(self.left_running(" -OrbitBenchHooks YES -OrbitStoreDirectory /s/3", gone_after), [3, 0])
            self.begin_again()

    def test_rounds_beside_an_orbit_that_somebody_opened_do_not_count(self):
        self.assertEqual(self.left_running("", 1_000_000), [0, 3])


for name in dir(day.MemoryTests):  # they run in their own file
    if name.startswith("test_") and name not in vars(FirstStepStopTests):
        setattr(FirstStepStopTests, name, None)


if __name__ == "__main__":
    unittest.main()

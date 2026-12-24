"""Sitting 2 of the test day: one command per step, on one proven build of Orbit.

Each step checks that nothing is in the way, makes its own made-up store, opens Orbit, waits, measures with
the existing scripts, closes the Orbit it opened and saves numbers only. A stopped step goes on where it was.
It never quits, replaces or deletes an Orbit, a store or a file that it didn't open or make itself."""

import argparse
from contextlib import closing, contextmanager
from dataclasses import dataclass
import json
import math
import os
from pathlib import Path
import re
import signal
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time

import day_guard
import orbit_work
import own_clip
import pointer
import prepare_test_copy
import signpost_report


ROOT = Path(__file__).resolve().parent.parent
APP = Path("/Applications/Orbit.app")
MEM_GATE = ROOT / "scripts/mem-gate.sh"
RESULTS = "test-day-results"
IDLE_SECONDS = 120
LAUNCHES = 5  # bench/budgets.json, _pass_rule
SINGLE_RUN_OVER = 1.10
LARGE, SMALL = 100_000, 1_000
GLANCE_SECONDS = 10
MOVE_THE_POINTER = ("copy", "processor", "after-use", "burst")
PINS = "Packages/ClipCore/Package.resolved"  # every build rewrites this tracked file


class Refused(Exception):
    """Nothing was started."""


class Stopped(Exception):
    """This round has no result."""


@dataclass(frozen=True)
class Step:
    key: str
    title: str
    screen: str
    time: str
    hands: str
    rounds: int


STEPS = [
    Step("memory", "Memory while idle; builds and installs the Orbit that all other steps measure",
         "Nothing for 12 minutes, then the panels flicker 50 times. Five rounds",
         "about 75 min and the build", "off", LAUNCHES),
    Step("speed", "You work: open by shortcut, open by hovering, paste, search, on 100,000 made-up clips",
         "Orbit with made-up clips, and an empty text window that you open", "30 min, guess", "yours", 1),
    Step("speed-small", "The same on 1,000 made-up clips, only opening and searching",
         "The same, shorter", "15 min, guess", "yours", 1),
    Step("copy", "A copy shows up within a second",
         "No window. The pointer twitches and the clipboard changes 20 times", "5 min, guess", "off", 1),
    Step("processor", "Processor and wake-ups, on your own Orbit with your agents. It only measures",
         "The pointer moves for 10 minutes, then nothing for 11. Five rounds", "about 1 h 55 min",
         "off, don't touch the mouse", LAUNCHES),
    Step("after-use", "Memory after heavy use, and leaks",
         "The panels open 50 times and scroll. Five rounds", "35 min, guess", "off", LAUNCHES),
    Step("burst", "Memory during 20 huge made-up screenshots",
         "The pointer twitches by itself, the clipboard gets 20 big pictures. Five rounds", "20 min, guess", "off", LAUNCHES),
    Step("scale", "Memory with 100,000 clips against 1,000",
         "Orbit opens and quits 10 times, the panels stay closed", "about 25 min", "off", 1),
    Step("disk", "Disk space after the cleanup",
         "Nothing. Orbit starts and quits by itself", "10 min, guess", "free, but copy nothing", 1),
]


class Mac:
    """Everything outside this program. The tests use a made-up one."""

    def __init__(self):
        self.locked_at = []  # when the screen was seen locked: Orbit rests then

    def glance(self):
        if day_guard.locked():
            self.locked_at.append(self.now())

    def output(self, *command):
        """(exit code, what it printed) of a short command that only reads, or makes a trace export."""
        try:
            done = subprocess.run([str(part) for part in command], capture_output=True, text=True)
        except OSError:
            return 127, ""
        return done.returncode, done.stdout + done.stderr

    def reasons(self, orbit):
        return day_guard.reasons(orbit)

    def call(self, *command, watch=None):
        """Run one of our scripts to its end: (exit code, its standard output). Its messages go to the terminal.
        If we're stopped, it and everything it started are asked to stop too, and get time to clean up.
        Every few seconds it looks whether the screen is locked, and calls `watch`."""
        # mem-gate.sh takes shorter waits from these names, for smoke tests. Never here.
        environment = {name: value for name, value in os.environ.items() if not name.startswith("ORBIT_GATE_")}
        child = subprocess.Popen([str(part) for part in command], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                 text=True, start_new_session=True, env=environment)
        try:
            while True:
                try:
                    printed, _ = child.communicate(timeout=GLANCE_SECONDS)
                    return child.returncode, printed
                except subprocess.TimeoutExpired:
                    self.glance()
                    if watch:
                        watch()
        except BaseException:
            with undisturbed():
                # Twice: bash misses an interrupt that arrives between two of its commands.
                for kind, patience in ((signal.SIGINT, 12), (signal.SIGINT, 20), (signal.SIGTERM, 10)):
                    if child.poll() is None:
                        os.killpg(child.pid, kind)
                        try:
                            child.wait(timeout=patience)
                        except subprocess.TimeoutExpired:
                            pass
            raise

    def record(self, pid, trace):
        return subprocess.Popen(["/usr/bin/xcrun", "xctrace", "record", "--instrument", "os_signpost", "--attach", pid,
                                 "--output", str(trace)], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                start_new_session=True)

    def orbits(self):
        """{pid: when it started and its command line} of every running Orbit from Applications."""
        code, printed = self.output("/usr/bin/env", "LC_ALL=C", "/bin/ps", "-axww", "-o", "pid=,lstart=,command=")
        if code:
            raise Stopped("can't see which programs run")
        rows = [line.split(None, 1) for line in printed.splitlines() if line.strip()]
        return {pid: rest.strip() for pid, rest in rows if re.search(rf"{re.escape(day_guard.ORBIT)}( |$)", rest)}

    def terminate(self, pid):
        os.kill(int(pid), signal.SIGTERM)

    def rows(self, pid):
        return signpost_report.running_store_rows(pid)

    def history_open(self, pid, store=None):
        """Whether this Orbit really has its made-up store open. If it can't open it, it runs on without a history."""
        try:
            orbit_work.require_open_history(pid, store)
            return True
        except (OSError, ValueError, subprocess.SubprocessError):
            return False

    def copied_since(self, store, moment):
        """How many clips came into the made-up store after its making. Opened read-only, and only counted."""
        with closing(sqlite3.connect((Path(store) / "orbit.sqlite").as_uri() + "?mode=ro", uri=True, timeout=5)) as connection:
            return connection.execute("SELECT COUNT(*) FROM item WHERE firstCopiedAt >= ?", (moment,)).fetchone()[0]

    clip_note = staticmethod(own_clip.note)
    clip = staticmethod(own_clip.look)
    empty_clip = staticmethod(own_clip.empty)
    move_pointer = staticmethod(pointer.move)
    pointer = staticmethod(pointer.where)  # last: from here on the name means this

    def exists(self, path):
        return os.path.lexists(path)

    def keep_awake(self):
        return subprocess.Popen(["/usr/bin/caffeinate", "-di", "-w", str(os.getpid())])

    def at_terminal(self):
        return sys.stdin.isatty()

    def ask(self, text):
        input(text)

    sleep = staticmethod(time.sleep)
    now = staticmethod(time.time)


def say(text):
    print(text, file=sys.stderr, flush=True)


def budgets():
    return json.loads((ROOT / "bench/budgets.json").read_text(encoding="utf-8"))["budgets"]


# --- the build that is measured

def installed_hash(mac):
    """The installed app's code hash. Only this line of codesign's output: the rest names the signer."""
    code, _ = mac.output("/usr/bin/codesign", "--verify", "--strict",
                         '-R=anchor apple generic and identifier "com.sunnybagal.orbit"', APP)
    return code_hash(mac, APP) if code == 0 else None


def code_hash(mac, app):
    code, printed = mac.output("/usr/bin/codesign", "-dvvv", app)
    match = re.search(r"^CDHash=([0-9a-f]{40,})$", printed, re.MULTILINE)
    return match[1] if code == 0 and match else None


def read_build(results):
    try:
        build = json.loads((results / "build-record.json").read_text(encoding="utf-8"))
    except FileNotFoundError:
        return None
    return build if re.fullmatch(r"[0-9a-f]{40}", build["commit"]) and build["code_hash"] else None


def proven_build(mac, results):
    build = read_build(results)
    if build is None:
        raise Refused("step 1 comes first: it installs the Orbit that all other steps measure")
    if installed_hash(mac) != build["code_hash"]:
        raise Refused("the Orbit in Applications is not the one step 1 installed. Put that one back, or start again with step 1")
    return build


def linked_as(mac, app):
    """The number the linker gave the program. Signing it again, as for the test copy, leaves it as it was."""
    code, printed = mac.output("/usr/bin/xcrun", "dwarfdump", "--uuid", app / "Contents/MacOS/Orbit")
    return sorted(re.findall(r"^UUID: ([0-9A-F-]{36}) ", printed, re.MULTILINE)) if code == 0 else []


def copy_line(mac, build):
    """Sitting 1 checks the test copy. It counts for the build of step 1 only if the copy was made from that one."""
    copy = Path.home() / prepare_test_copy.FOLDER / prepare_test_copy.APP_NAME
    if not mac.exists(copy):
        return "Test copy: there is none. Make it after step 1, from the Orbit that step 1 installed."
    if not build or installed_hash(mac) != build["code_hash"]:
        return "Test copy: can't be compared, because the Orbit in Applications isn't the one step 1 installed."
    ours, theirs = linked_as(mac, APP), linked_as(mac, copy)
    if not ours or not theirs:
        return "Test copy: can't be compared, its build can't be read."
    if ours == theirs:
        return "Test copy: the same build as step 1."
    return ("Test copy: ANOTHER BUILD than step 1. What it showed in sitting 1, B08's pastes included, doesn't count "
            "for this build. Make a new test copy and repeat sitting 1.")


# --- results: numbers only

def save(results, step, build_hash, valid, numbers, at):
    for name, number in numbers.items():
        if not re.fullmatch(r"\w+", name) or not (number is None or isinstance(number, (bool, int, float))):
            raise ValueError("a result may hold numbers only")
    results.mkdir(mode=0o700, exist_ok=True)
    taken = [int(path.stem.rsplit("-", 1)[1]) for path in results.glob(f"{step}-{build_hash[:12]}-*.json")]
    path = results / f"{step}-{build_hash[:12]}-{max(taken, default=0) + 1}.json"
    text = json.dumps({"step": step, "code_hash": build_hash, "valid": bool(valid), "at": int(at), "numbers": numbers},
                      indent=2, sort_keys=True)
    unfinished = path.with_suffix(".part")
    unfinished.write_text(text + "\n", encoding="utf-8")
    unfinished.rename(path)


def load(results, step, build):
    """The rounds of this step on this build, in the order they were measured: (counted, not counted)."""
    rounds = []
    if build and results.is_dir():
        for path in results.glob(f"{step}-{build['code_hash'][:12]}-*.json"):
            saved = json.loads(path.read_text(encoding="utf-8"))
            if saved["code_hash"] == build["code_hash"]:
                rounds.append((int(path.stem.rsplit("-", 1)[1]), saved))
    rounds = [saved for _, saved in sorted(rounds, key=lambda pair: pair[0])]
    return [r["numbers"] for r in rounds if r["valid"]], [r["numbers"] for r in rounds if not r["valid"]]


def set_aside(results, step, build):
    """Measured rounds are never thrown away: the table still says how many were set aside."""
    aside = results / "set-aside"
    aside.mkdir(mode=0o700, exist_ok=True)
    for path in results.glob(f"{step}-{build['code_hash'][:12]}-*.json"):
        name = path.name
        while (aside / name).exists():
            name = "again-" + name
        path.rename(aside / name)


def count_aside(results, step, build):
    return len(list((results / "set-aside").glob(f"*{step}-{build['code_hash'][:12]}-*.json"))) if build else 0


# --- opening and closing Orbit

@contextmanager
def undisturbed():
    """A second Control-C doesn't cut the cleanup short. It takes at most half a minute."""
    kinds = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    before = [signal.signal(kind, signal.SIG_IGN) for kind in kinds]
    try:
        yield
    finally:
        for kind, handler in zip(kinds, before):
            signal.signal(kind, handler)


def refuse_real_history(command, store):
    """The last look before Orbit opens. Without exactly these words it would open your real history."""
    words = [str(word) for word in command]
    if store and (words.count("-OrbitBenchHooks") != 1 or words[words.index("-OrbitBenchHooks") + 1] != "YES"
                  or words[-2:] != ["-OrbitStoreDirectory", str(store)]):
        raise Refused("this would have opened your real history, not the made-up one")


def find_ours(running, store):
    # Ours is the one on the store made a moment ago. An ordinary launch has no such mark, so then it must be alone.
    matching = [item for item in running.items() if (item[1].endswith(f" {store}") if store else " -Orbit" not in item[1])]
    return matching[0] if len(matching) == 1 and (store or len(running) == 1) else None


@contextmanager
def opened(mac, store=None, offscreen=False):
    """Open the installed Orbit, on `store` or the ordinary way, and close exactly that one at the end."""
    if mac.orbits():
        raise Refused("an Orbit is already running")
    command = ["/usr/bin/open", "-n", "-g", APP]
    if store:
        command += ["--args", "-OrbitBenchHooks", "YES", *(["-OrbitBenchOffscreen", "YES"] if offscreen else []),
                    "-OrbitStoreDirectory", store]
    refuse_real_history(command, store)
    ours, may_come = None, True
    try:
        code, _ = mac.output(*command)
        if code:
            may_come = False
            raise Stopped("Orbit could not be opened")
        for _ in range(50):
            running = mac.orbits()
            ours = find_ours(running, store)
            if len(running) > bool(ours):
                may_come = False
                raise Stopped("another Orbit was opened meanwhile; quit it yourself")
            if ours:
                break
            mac.sleep(0.2)
        if ours is None:
            raise Stopped("Orbit did not start")
        yield ours[0]
        if mac.orbits() != dict([ours]):
            raise Stopped("Orbit quit by itself, or a second one was opened, during the measurement")
    finally:
        with undisturbed():
            # Stopped in the first moments: ours may still be coming up.
            for _ in range(50):
                ours = ours or find_ours(mac.orbits(), store)
                if ours or not may_come:
                    break
                mac.sleep(0.2)
            if ours:
                close(mac, *ours)


def close(mac, pid, identity):
    """Only while it is still the program we opened: same number, same start time, same command line."""
    if mac.orbits().get(pid) != identity:
        return
    mac.terminate(pid)
    for _ in range(75):
        if mac.orbits().get(pid) != identity:
            return
        mac.sleep(0.2)
    raise Stopped("the Orbit this step opened does not quit; quit it yourself")


def wait(mac, seconds):
    say(f"Waiting {seconds} seconds. Leave the keyboard and the pointer alone.")
    end = mac.now() + seconds
    while (left := end - mac.now()) > 0:
        mac.sleep(min(5, left))
        mac.glance()
        if len(mac.orbits()) != 1:
            raise Stopped("Orbit quit by itself, or a second one was opened, while waiting")


def settle(mac, pid, store, seconds):
    """Wait, then make sure that Orbit works on the made-up clips and not on nothing."""
    wait(mac, seconds)
    if not mac.history_open(pid, store):
        raise Stopped("Orbit runs without the made-up clips")


# --- the clipboard

def empty_own_clip(mac, pasted_after=None):
    """Only the step's own made-up clip goes. Whatever was copied since stays, and nothing is read.
    `pasted_after`: the clipboard's number before an Orbit pasted from the made-up store."""
    with undisturbed():
        try:
            held = mac.clip()
            pasted = pasted_after is not None and held["by_orbit"] and held["count"] != pasted_after
            if (pasted or held["count"] == own_clip.noted(mac.clip_note())) and mac.empty_clip(held["count"]):
                say("The clipboard held the last made-up clip. It is empty now.")
        except (OSError, ValueError, KeyError, subprocess.SubprocessError):
            say("The clipboard could not be checked. Copy any word before you open your own Orbit.")


@contextmanager
def pastes_emptied(mac, store):
    """The same for what you paste from the made-up store: Orbit writes it, so there is no number of ours."""
    before, since = mac.clip()["count"], mac.now()
    try:
        yield
    finally:
        with undisturbed():
            try:
                yours = mac.copied_since(store, since)
            except (OSError, sqlite3.Error):
                yours = None
            if yours == 0:
                empty_own_clip(mac, before)
            else:
                say("Something may have been copied during the step, so the clipboard was left as it is. "
                    "Copy any word before you open your own Orbit.")


def refuse_test_clip(mac):
    """An ordinary launch stores what is on the clipboard, in your real history."""
    held = mac.clip()
    if held["by_orbit"] or held["test_clip"] or held["count"] == own_clip.noted(mac.clip_note()):
        raise Refused("the clipboard may still hold a test clip, and your own Orbit would store it. Copy any word first")


@contextmanager
def fresh_store(mac, work, rows=None):
    with tempfile.TemporaryDirectory(prefix="store-", dir=work) as folder:
        store = Path(folder).resolve() / "store"
        say("Making a fresh store of made-up clips. This takes a few minutes.")
        code, _ = mac.call(ROOT / "scripts/bench-seed.sh", "--db", store, *(["--scale", rows] if rows else []))
        if code:
            raise Stopped("the made-up store could not be made")
        yield store


def report_of(mac, script, *options):
    """The JSON a measuring script prints. Its exit code 1 still is a result: over the limit, for example."""
    code, printed = mac.call(ROOT / "scripts" / script, "--owner-run", *options)
    if code not in (0, 1):
        raise Stopped(f"{script} could not finish")
    try:
        return json.loads(printed)
    except ValueError:
        raise Stopped(f"{script} gave no result") from None


# --- one round of each step: returns (does it count, numbers)

def b1_option(results, build):
    median = b1_median(results, build)
    return [] if median is None else ["--b1-median-mib", median]


def b1_median(results, build):
    rounds, _ = load(results, "memory", build)
    return statistics.median(r["idle_mib"] for r in rounds) if len(rounds) >= LAUNCHES else None


def round_after_use(mac, work, results, build):
    with fresh_store(mac, work) as store, opened(mac, store) as pid:
        settle(mac, pid, store, IDLE_SECONDS)
        report = report_of(mac, "churn-leaks.sh", *b1_option(results, build))
    return True, {"after_use_mib": report["B02"]["after_use_footprint_mib"], "leaks": report["B12"]["leak_count"],
                  "leaked_bytes": report["B12"]["total_leaked_bytes"]}


def round_burst(mac, work, results, build):
    with fresh_store(mac, work) as store, opened(mac, store) as pid:
        settle(mac, pid, store, IDLE_SECONDS)
        since = mac.now()
        report = report_of(mac, "burst-footprint.sh", *b1_option(results, build))
        stored = mac.copied_since(store, since)
    if not stored:
        say("Orbit stored none of the pictures.")
    return report["sampling_valid"] and stored > 0, {
        "peak_mib": report["peak_mib"], "before_mib": report["baseline_mib"],
        "pictures": report["workload"]["copies"], "stored": stored}


def round_copy(mac, work, results, build):
    with fresh_store(mac, work) as store, opened(mac, store, offscreen=True) as pid:
        settle(mac, pid, store, 10)
        report = report_of(mac, "copy-latency.sh", "--store-dir", store)["B09"]
    return report["status"] in ("within", "over", "missed"), {
        "copies": report["planned_trials"], "missed": report["all"]["misses"], "slowest_ms": report["all"]["max_ms"]}


def round_processor(mac, work, results, build):
    code, setting = mac.output("/usr/bin/defaults", "read", "com.sunnybagal.orbit", "OrbitShowRunningAgents")
    if code == 0 and setting.strip() != "1":
        raise Refused("running agents are off in Orbit's Settings. Switch them on first: this check measures Orbit as you use it")
    code, paused = mac.output("/usr/bin/defaults", "read", "com.sunnybagal.orbit", "OrbitCapturePaused")
    if code == 0 and paused.strip() == "1":
        raise Refused("saving copies is paused in Orbit's menu, so it would do less work than usual. Resume it there first")
    refuse_test_clip(mac)
    with opened(mac):
        wait(mac, IDLE_SECONDS)
        report = report_of(mac, "cpu-wakeups.sh")["B11"]
    moving, still = report["pointer_moving"], report["pointer_still"]
    return all(phase["hid_valid"] and phase["full_duration"] for phase in (moving, still)), {
        "moving_cpu_percent": moving["cpu_percent"], "still_cpu_percent": still["cpu_percent"],
        "moving_wakeups_per_s": moving["wakeups_per_sec"], "still_wakeups_per_s": still["wakeups_per_sec"],
        # top's IDLEW stays near zero even while Orbit polls twice a second (decision 2 in T357).
        "wakeup_number_can_fail": "idlew_delta" not in still}


def round_scale(mac, work, results, build):
    report = report_of(mac, "scale-footprint.sh")["B10"]
    return report["status"] != "incomplete", {
        "small_median_mib": report["small_scale"]["median_mib"], "large_median_mib": report["large_scale"]["median_mib"],
        "median_delta_mib": report["median_delta_mib"], "largest_delta_mib": report["max_paired_delta_mib"],
        "launches_each": report["runs_per_scale"], "within": report["passed"]}


def round_disk(mac, work, results, build):
    report = report_of(mac, "retention-check.sh")
    return report["seed_over_budget"], {
        "total_bytes": report["after"]["total_bytes"], "orphans": report["after"]["orphan_blob_count"],
        "evicted": report["evicted_item_count"], "pins_untouched": report["pins_untouched"], "within": report["passed"]}


WORK_FOR_YOU = """
Orbit is open on made-up clips and is being recorded. In an empty TextEdit window, at your own pace, about 110 times each:
  {tasks}
Copy nothing yourself. If you lose count, do more, not fewer.
"""
OPEN_AND_SEARCH = ["press the shortcut, wait for the panels, press Esc",
                   "type letters in the search, and let each result show"]
HOVER_AND_PASTE = ["rest the pointer on the notch until the panels show and the pictures are there, then leave",
                   "press the shortcut, then Return, so a made-up clip is pasted into the text window"]


def round_speed(rows):
    def measure(mac, work, results, build):
        with fresh_store(mac, work, rows) as store, pastes_emptied(mac, store), opened(mac, store) as pid:
            settle(mac, pid, store, 10)
            tasks = OPEN_AND_SEARCH + (HOVER_AND_PASTE if rows == LARGE else [])
            # The raw recording is deleted with this folder: it can name other programs.
            with tempfile.TemporaryDirectory(prefix="trace-", dir=work) as folder:
                export = record_trace(mac, pid, Path(folder), WORK_FOR_YOU.format(tasks="\n  ".join(tasks)))
                return judge_trace(export, mac.rows(pid), rows)
    return measure


def record_trace(mac, pid, folder, text):
    trace, export = folder / "orbit.trace", folder / "orbit.xml"
    recorder = mac.record(pid, trace)
    patience = 300
    try:
        mac.sleep(5)
        if recorder.poll() is not None:
            raise Stopped("the recording did not start")
        mac.ask(text + "\nPress Return here when you're done: ")
    except BaseException:
        patience = 20  # nobody reads this recording
        raise
    finally:
        if recorder.poll() is None:
            recorder.send_signal(signal.SIGINT)  # xctrace then saves what it has
        try:
            recorder.wait(timeout=patience)
        except subprocess.TimeoutExpired:
            recorder.kill()
    code, _ = mac.output("/usr/bin/xcrun", "xctrace", "export", "--input", trace, "--xpath",
                         '/trace-toc/run[@number="1"]/data/table[@schema="os-signpost"]', "--output", export)
    if code:
        raise Stopped("the recording could not be read")
    return export


def judge_trace(export, store_rows, rows):
    """The same rules as scripts/signpost-report.sh, as numbers."""
    try:
        tables = signpost_report.read_tables(export)
        samples, problems = signpost_report.collect(tables), signpost_report.trace_problems(tables)
    except (OSError, ValueError, signpost_report.ET.ParseError):
        raise Stopped("the recording could not be read") from None
    limits = signpost_report.load_budgets()
    minimums, _ = signpost_report.load_minimums()
    wanted = ("B04", "B05", "B06", "B07", "B08") if rows == LARGE else ("B04", "B07")
    numbers, short = {"rows": store_rows}, []
    for (name, outcome), (label, limit) in limits.items():
        if label not in wanted:
            continue
        durations = samples.get((name, outcome), signpost_report.Samples()).durations_ns
        slow, _ = signpost_report.other_endings(samples, name, outcome, limit * signpost_report.NS_PER_MS)
        p50 = p95 = None
        if durations:
            ranked = sorted(durations) + [math.inf] * sum(slow.values())
            p50 = statistics.median_low(ranked) / signpost_report.NS_PER_MS
            p95 = signpost_report.nearest_rank_p95(ranked) / signpost_report.NS_PER_MS
        numbers |= {f"{label}_count": len(durations), f"{label}_slow_endings": sum(slow.values()),
                    f"{label}_p50_ms": None if p50 is None or math.isinf(p50) else round(p50, 3),
                    f"{label}_p95_ms": None if p95 is None or math.isinf(p95) else round(p95, 3)}
        if len(durations) < minimums[label]:
            short.append(f"{label} has {len(durations)} of {minimums[label]}")
    if short:
        say("Too few to count: " + ", ".join(short) + ".")
    return not short and not problems and store_rows == rows, numbers


ROUNDS = {"after-use": round_after_use, "burst": round_burst, "copy": round_copy, "processor": round_processor,
          "scale": round_scale, "disk": round_disk, "speed": round_speed(LARGE), "speed-small": round_speed(SMALL)}


# --- running a step

def run_step(mac, step, results, again):
    say(f"Step {STEPS.index(step) + 1}: {step.title}.\nOn the screen: {step.screen}. Time: {step.time}. Your hands: {step.hands}.")
    refuse_if(mac.reasons("none"))
    os.environ["ORBIT_OWN_CLIP"] = str(mac.clip_note())  # the copying scripts note their last change there
    empty_own_clip(mac)  # what a forced stop left
    if step.key == "memory":
        return run_memory(mac, step, results, again)
    if step.key in ("speed", "speed-small") and not mac.at_terminal():
        raise Refused("this step needs you at the terminal")
    build = proven_build(mac, results)
    if again:
        set_aside(results, step.key, build)
    done = len(load(results, step.key, build)[0])
    if done >= step.rounds:
        raise Refused("this step is done. To measure it once more, add --again: the old numbers are set aside, not deleted")
    pointer_was = mac.pointer() if step.key in MOVE_THE_POINTER else None
    awake = mac.keep_awake()
    try:
        work = orbit_work.begin("test-day", "Hands and clipboard: as said above. Control-C stops it; the finished rounds stay.")
        for number in range(done + 1, step.rounds + 1):
            refuse_if(mac.reasons("none"))
            say(f"Round {number} of {step.rounds}.")
            mac.locked_at.clear()
            try:
                valid, numbers = ROUNDS[step.key](mac, work / "tmp", results, build)
            finally:
                empty_own_clip(mac)
            # What came up meanwhile spoils the round as much as it would have stopped it.
            meanwhile = mac.reasons("none")
            if installed_hash(mac) != build["code_hash"]:
                meanwhile.append("the installed Orbit was replaced")
            if mac.locked_at and day_guard.LOCKED not in meanwhile:
                meanwhile.append("the screen was locked during the round")
            save(results, step.key, build["code_hash"], valid and not meanwhile, numbers, mac.now())
            if meanwhile or not valid:
                raise Stopped("this round doesn't count: " + ("; ".join(meanwhile) or
                              "it was disturbed or cut short") + ". Start the step again to repeat it")
    finally:
        with undisturbed():
            awake.terminate()
            if pointer_was and mac.pointer() != pointer_was:
                mac.move_pointer(pointer_was)


def refuse_if(reasons):
    if reasons:
        raise Refused("; ".join(reasons))


def git(mac, *command):
    code, printed = mac.output("/usr/bin/git", "-C", ROOT, *command)
    if code:
        raise Refused("the source folder can't be read by git")
    return printed.strip()


def run_memory(mac, step, results, again):
    """mem-gate.sh builds and installs its own app. So it goes first, and what it installed is what every
    other step measures: one build, and Orbit is moved out of Applications only once."""
    gate = MEM_GATE.read_text(encoding="utf-8")
    if "--owner-run)" not in gate:
        raise Refused("mem-gate.sh still quits and deletes an installed Orbit without asking. It waits for decision 1 (patch 1)")
    build = read_build(results)
    ours = build is not None and mac.exists(APP) and installed_hash(mac) == build["code_hash"]
    options, done = [], 0
    if ours:
        done = 0 if again else len(load(results, step.key, build)[0])
        if done >= step.rounds:
            raise Refused("this step is done. To measure it once more, add --again: the old numbers are set aside, not deleted")
        if "--installed)" not in gate:
            raise Refused("mem-gate.sh can't measure an Orbit that is already installed (patch 7). Without it, drag that "
                          "Orbit out of Applications; then step 1 makes a new build and every other step has to be repeated")
        if again:
            set_aside(results, step.key, build)
        options = ["--installed", build["code_hash"]]
    elif mac.exists(APP):
        raise Refused("there is an Orbit in Applications. Drag it out first, don't delete it; nothing was replaced")
    status = git(mac, "status", "--porcelain", "--untracked-files=all").splitlines()
    changed = [line for line in status if "bench/results/" not in line and line.strip() != f"M {PINS}"]
    if changed or not same_pins(mac):
        raise Refused("the source folder has changes, so the build could not be named. Use a fresh checkout")
    commit, short = git(mac, "rev-parse", "HEAD"), git(mac, "rev-parse", "--short", "HEAD")
    if ours and commit != build["commit"]:
        raise Refused("the source folder is at another commit than the installed build")

    # mem-gate.sh names its files after the commit, and adds this once a tracked file has changed.
    dirty = "-dirty" if any(not line.startswith("??") for line in status) else ""
    looks = {}  # each Orbit it opened, and when that one was first seen with the made-up clips open

    def watch():
        try:
            for opened_one in mac.orbits().items():
                if opened_one not in looks and mac.history_open(opened_one[0]):
                    looks[opened_one] = mac.now()
        except Stopped:
            pass  # not seen, so not counted

    builds = orbit_work.builds()
    before, started = set(builds.glob("mem-gate-build.*")), mac.now()
    awake = mac.keep_awake()
    try:
        mac.call(MEM_GATE, "--owner-run", "--mode", "full", "--runs", step.rounds - done, *options, watch=watch)
    finally:
        # Also after a stop: what it installed and measured until then counts.
        with undisturbed():
            awake.terminate()
            if not ours:
                build = record_build(mac, results, set(builds.glob("mem-gate-build.*")) - before, commit)
            if build and installed_hash(mac) == build["code_hash"]:
                meanwhile = mac.reasons("one" if still_closing(mac) else "none")
                for number in range(1, step.rounds - done + 1):
                    raw = ROOT / f"bench/results/raw/{short}{dirty}-full-run{number}.json"
                    if raw.is_file() and (ended := raw.stat().st_mtime) >= started:
                        run = json.loads(raw.read_text(encoding="utf-8"))
                        if run.get("code_hash", build["code_hash"]) != build["code_hash"]:
                            continue  # patch 7 writes it down: a round of another build
                        # A lock spoils only its own round. Locking the screen after the last one spoils nothing.
                        spoiled = [reason for reason in meanwhile if reason != day_guard.LOCKED]
                        if any(started <= moment <= ended for moment in mac.locked_at):
                            spoiled.append("the screen was locked")
                        if not any(started <= moment <= ended for moment in looks.values()):
                            spoiled.append("Orbit was never seen with the made-up clips open")
                        if spoiled:
                            say(f"Round {number} doesn't count: {'; '.join(spoiled)}.")
                        started = ended
                        save(results, step.key, build["code_hash"], not spoiled and run["idle_footprint_mb"] is not None,
                             {"idle_mib": run["idle_footprint_mb"], "after_mib": run["after_use_footprint_mb"],
                              "peak_mib": run["peak_footprint_mb"], "still_cpu_percent": run["cpu_percent_pointer_still"]},
                             mac.now())
    if build is None:
        raise Stopped("the build could not be proven, so nothing was recorded. If there is an Orbit in Applications now, drag it out")
    if len(load(results, step.key, build)[0]) < step.rounds:
        raise Stopped("not all rounds were measured. Start the step again to go on")


def still_closing(mac):
    """After a stop mem-gate.sh may still be closing the Orbit it opened on made-up clips. That one spoils no round.
    It gets a moment to go. True if it is the only one left even then."""
    try:
        for _ in range(75):
            running = mac.orbits().values()
            if not running or not all(" -OrbitBenchHooks YES " in command for command in running):
                return False
            mac.sleep(0.2)
        return True
    except Stopped:
        return False


def same_pins(mac):
    """A build adds the app's own package to this file. The versions that were in it must still be there."""
    try:
        now, before = (json.loads(text)["pins"] for text in ((ROOT / PINS).read_text(encoding="utf-8"),
                                                             git(mac, "show", f"HEAD:{PINS}")))
    except (OSError, ValueError, KeyError):
        return False
    return all(pin in now for pin in before)


def record_build(mac, results, made, commit):
    """The commit and code hash of the installed app, if it is the very app mem-gate.sh just built from it."""
    if len(made) != 1:
        return None
    built = code_hash(mac, next(iter(made)) / "DerivedData/Build/Products/Release/Orbit.app")
    if not built or installed_hash(mac) != built or git(mac, "rev-parse", "HEAD") != commit:
        return None
    build = {"commit": commit, "code_hash": built}
    results.mkdir(mode=0o700, exist_ok=True)
    record = results / "build-record.json"
    if record.exists():  # the record of an earlier build; its results stay beside it, under its own hash
        record.rename(results / f"build-record-until-{int(mac.now())}.json")
    record.write_text(json.dumps(build) + "\n", encoding="utf-8")
    return build


# --- the table

def judge_launches(values, limit):
    """bench/budgets.json, _pass_rule: median of at least 5 within the limit, no single one more than 10% over."""
    if max(values) > limit * SINGLE_RUN_OVER or len(values) >= LAUNCHES and statistics.median(values) > limit:
        return "FAIL"
    return "pass" if len(values) >= LAUNCHES else "not finished"


def table(results, build):
    """[check, measured, limit, verdict, note]. Whatever can't be judged says why."""
    limit = budgets()
    rounds = {step.key: load(results, step.key, build)[0] for step in STEPS}
    base = b1_median(results, build)
    rows = []

    def launches(check, step, key, limit_value, unit, note=""):
        values = [r[key] for r in rounds[step]]
        if not values:
            rows.append([check, "-", f"{limit_value:g} {unit}", "not measured", note])
            return
        measured = f"median {statistics.median(values):.3g}, highest {max(values):.3g} {unit} ({len(values)} launches)"
        rows.append([check, measured, f"{limit_value:g} {unit}", judge_launches(values, limit_value), note])

    launches("B01 memory while idle", "memory", "idle_mib", limit["B1_idle_footprint_mb"]["max"], "MiB")
    for check, step, key, name in (("B02 memory after heavy use", "after-use", "after_use_mib", "B2_after_use_footprint_mb"),
                                   ("B03 memory during big pictures", "burst", "peak_mib", "B3_burst_peak_footprint_mb")):
        over = limit[name]["max_over_B1_median"]
        allowed = limit[name]["max"] if base is None else min(limit[name]["max"], base + over)
        launches(check, step, key, allowed, "MiB")
        if base is None and rows[-1][3] == "pass":
            rows[-1][3:] = ["can't judge", f"also at most {over:g} above B01, which has no 5 launches yet"]
        fewest = min((r.get("stored", 0) - r.get("pictures", 0) for r in rounds["burst"]), default=0) if step == "burst" else 0
        if fewest < 0 and rows[-1][3] == "pass":
            rows[-1][3:] = ["can't judge", f"Orbit missed up to {-fewest} of the pictures, so it had less work than meant"]

    speed = rounds["speed"][-1] if rounds["speed"] else None
    names = {"B04": "shortcut to panels", "B05": "hover to panels", "B06": "pictures shown", "B07": "letter to results",
             "B08": "Return to paste"}
    for label, limit_ms in signpost_report.load_budgets().values():
        check = f"{label} {names[label]}"
        if speed is None:
            rows.append([check, "-", f"{limit_ms:g} ms", "not measured", ""])
            continue
        p95 = speed[f"{label}_p95_ms"]
        verdict = "FAIL" if p95 is None or p95 > limit_ms else "pass"
        note = ""
        if label == "B08" and verdict == "pass":
            verdict, note = "can't judge", "the time is within; the correct pastes come from A004 and A005"
        shown = "too many unfinished" if p95 is None else f"95 of 100 within {p95:g} ms"
        if speed.get(f"{label}_p50_ms") is not None:
            shown = f"half within {speed[f'{label}_p50_ms']:g}, {shown}"
        rows.append([check, f"{shown} ({speed[f'{label}_count']})", f"{limit_ms:g} ms", verdict, note])

    copy, limit_ms = rounds["copy"], limit["B9_copy_to_visible_s"]["max"] * 1000
    if copy:
        last = copy[-1]
        good = last["missed"] == 0 and last["slowest_ms"] is not None and last["slowest_ms"] <= limit_ms
        rows.append(["B09 copy shows up", f"slowest {last['slowest_ms'] or 0:.0f} ms, {last['missed']} missed ({last['copies']})",
                     f"{limit_ms:g} ms", "pass" if good else "FAIL", ""])
    else:
        rows.append(["B09 copy shows up", "-", f"{limit_ms:g} ms", "not measured", ""])

    scale, limit_mib = rounds["scale"], limit["B10_scale_footprint_delta_mb"]["max"]
    rows.append(["B10 memory, 100,000 against 1,000", f"{scale[-1]['median_delta_mib']:+.3g} MiB" if scale else "-",
                 f"+{limit_mib:g} MiB", ("pass" if scale[-1]["within"] else "FAIL") if scale else "not measured", ""])
    small = rounds["speed-small"][-1] if rounds["speed-small"] else None
    noise = allowed_noise()
    for label in ("B04", "B07"):
        row = [f"B10 {names[label]}, 100,000 against 1,000", "-", "unchanged" if noise is None else f"+{noise:g} ms",
               "not measured", ""]
        if speed and small:
            pair = speed[f"{label}_p95_ms"], small[f"{label}_p95_ms"]
            if None in pair:
                row[1:2], row[3] = ["too many unfinished"], "FAIL"
            else:
                row[1] = f"{pair[0] - pair[1]:+.3g} ms"
                row[3] = "can't judge" if noise is None else "pass" if pair[0] - pair[1] <= noise else "FAIL"
                row[4] = "the limit has no number yet (decision 5)" if noise is None else ""
        rows.append(row)

    cpu, wakeups = limit["B11_idle_cpu_percent"], limit["B11_wakeups_per_sec"]
    launches("B11 processor, pointer moving", "processor", "moving_cpu_percent", cpu["pointer_moving_max"], "%")
    launches("B11 processor, at rest", "processor", "still_cpu_percent", cpu["pointer_still_max"], "%")
    for check, key, allowed in (("B11 wake-ups, pointer moving", "moving_wakeups_per_s", wakeups["active_max"]),
                                ("B11 wake-ups, at rest", "still_wakeups_per_s", wakeups["idle_max"])):
        launches(check, "processor", key, allowed, "a second")
        if rows[-1][3] == "pass" and not all(r["wakeup_number_can_fail"] for r in rounds["processor"]):
            rows[-1][3:] = ["can't judge", "this number stays near zero whatever Orbit does (decision 2)"]

    leaks = [r["leaks"] for r in rounds["after-use"]]
    allowed = limit["B12_leaks_in_app_code"]["max"]
    row = ["B12 leaks", f"highest {max(leaks)} ({len(leaks)} launches)" if leaks else "-", str(allowed), "not measured", ""]
    if leaks and max(leaks) > allowed:
        row[3:] = ["can't judge", "someone must check whether they are Orbit's own or macOS's"]
    elif leaks:
        row[3] = "pass" if len(leaks) >= LAUNCHES else "not finished"
    rows.append(row)

    disk = rounds["disk"]
    rows.append(["B13 disk after the cleanup", f"{disk[-1]['total_bytes'] / 1e6:.0f} MB" if disk else "-",
                 f"{limit['B13_disk_after_eviction_bytes']['max'] / 1e6:.0f} MB",
                 ("pass" if disk[-1]["within"] else "FAIL") if disk else "not measured", ""])
    return rows


def allowed_noise():
    """B10's limit for B04 and B07 in ms, once features.json names one."""
    features = json.loads((ROOT / "features.json").read_text(encoding="utf-8"))["features"]
    text = next(f["description"] for f in features if f["id"] == "B10")
    match = re.search(r"no more than (\d+(?:\.\d+)?) ms above", text)
    return float(match[1]) if match else None


def show_table(results, mac):
    build = read_build(results)
    print(f"Build: {build['commit'][:7]}, code {build['code_hash'][:12]}" if build else "No build yet: step 1 comes first.")
    print(copy_line(mac, build))
    rows = [["Check", "Measured", "Limit", "Verdict", ""], *table(results, build)]
    widths = [max(len(row[column]) for row in rows) for column in range(4)]
    for row in rows:
        print("  ".join([*(cell.ljust(width) for cell, width in zip(row, widths)), row[4]]).rstrip())
    for step in STEPS:
        spoiled, aside = len(load(results, step.key, build)[1]), count_aside(results, step.key, build)
        if spoiled or aside:
            print(f"{step.key}: {spoiled} round(s) didn't count, {aside} set aside.")
    print("A pass here is not yet a tick in features.json: the planner checks it first.")


def show_steps(results):
    build = read_build(results)
    print("Nothing is started by this list. To start a step: scripts/test-day.sh step NUMBER --owner-run")
    print("Quit every clipboard manager and Orbit first, plug in the Mac, and don't let it lock.\n")
    for number, step in enumerate(STEPS, 1):
        done = len(load(results, step.key, build)[0])
        state = "done" if done >= step.rounds else f"{done} of {step.rounds} rounds done" if done else "to do"
        print(f"{number}. {step.title} [{state}]\n   Screen: {step.screen}.\n   Time: {step.time}. Your hands: {step.hands}.")
    print("\nThe results so far: scripts/test-day.sh table")


def main(arguments=None, mac=None):
    parser = argparse.ArgumentParser(prog="test-day.sh", description=__doc__, allow_abbrev=False,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("what", nargs="?", choices=["step", "table"])
    parser.add_argument("number", nargs="?", type=int, choices=range(1, len(STEPS) + 1), metavar="NUMBER")
    parser.add_argument("--owner-run", action="store_true", help="really start the step")
    parser.add_argument("--again", action="store_true", help="measure a finished step once more")
    args = parser.parse_args(arguments)
    if (args.what == "step") != (args.number is not None):
        parser.error("say which step, for example: step 4")
    results = Path.home() / "Projects/orbit-work/builds" / RESULTS
    if args.what != "step":
        show_table(results, mac or Mac()) if args.what else show_steps(results)
        return 0
    step = STEPS[args.number - 1]
    if not args.owner_run:
        say(f"Nothing was started. Step {args.number}: {step.title}.\nOn the screen: {step.screen}. Time: {step.time}. "
            f"Your hands: {step.hands}.\nWhen you're ready: scripts/test-day.sh step {args.number} --owner-run")
        return 2

    kinds = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)

    def stop(*_):
        # The first press stops the step. From then on it only cleans up and saves, and no other press cuts that short.
        for kind in kinds:
            signal.signal(kind, signal.SIG_IGN)
        raise KeyboardInterrupt
    for kind in kinds:
        signal.signal(kind, stop)
    mac = mac or Mac()
    try:
        orbit_work.builds()
        run_step(mac, step, results, args.again)
    except Refused as reason:
        say(f"Refused: {reason}.")
        return 2
    except Stopped as reason:
        say(f"Stopped: {reason}. The finished rounds are kept.")
        return 1
    except KeyboardInterrupt:
        say("Stopped by you. The finished rounds are kept; the same command goes on.")
        return 130
    except (OSError, ValueError, KeyError, TypeError, sqlite3.Error, subprocess.SubprocessError) as error:
        say(f"Stopped: {type(error).__name__}. The finished rounds are kept.")
        return 1
    show_table(results, mac)
    return 0


if __name__ == "__main__":
    sys.exit(main())

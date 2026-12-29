"""Exercise owner boundaries with synthetic files and process doubles only."""
import contextlib
import io
import os
import runpy
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import burst_footprint
import churn_leaks
import copy_latency
import cpu_wakeups
import orbit_work
import retention_check
import scale_footprint

HERE = Path(__file__).resolve().parent
MODULES = (burst_footprint, churn_leaks, copy_latency, cpu_wakeups, retention_check, scale_footprint)


class ScriptSafetyTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(dir=orbit_work.builds())
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.enterContext(patch.dict(os.environ, HOME=str(self.home)))
        self.root = orbit_work.builds()
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.fake("xcrun", "exit 72\n")
        self.fake("swift", "exit 72\n")
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", TMPDIR=str(self.home))

    def shell(self, name, *args):
        return subprocess.run(["/bin/bash", HERE / name, *args], env=self.env,
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20)

    def fake(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\nset -eu\n" + body)
        path.chmod(0o700)

    def test_full_probe_discovery_matches_reviewed_files(self):
        # Review additions and removals explicitly. A rename must not shrink the denominator.
        reviewed = """
            AccessibilityAudit AccessibilityHint AccessibilityWelcome AgentClosedNotch AgentDashboard AgentDashboardHost
            AgentDiscovery AgentHeldPress AgentHerdr AgentHerdrCost AgentHerdrTruth AgentHiddenOpen AgentInk AgentLogin AgentLostLookup AgentNotch AgentOpen AgentSession AgentSources
            AgentLiveLook AgentLoading AgentPage AgentRestCost AgentTitlePress AgentWords
            AgentStatusFile AppNameFit AppPresence BrowserChats BugSweepRegression CalendarAccess ChatRegistration
            CalendarDay CalendarTimeZone CaptureSkipNotice CaptureWaitDestination CheckedMenuFeedback ClassicLibrary ClipActions ClipOriginRefresh
            ClipOriginLateRead CompactRowBuffer CompanyLogo CompanyLogoPages
            AppLists ClipboardDoor CodeFont ContrastAudit CopyHalfWritten CopyJoin CopyNeverWritten CopyPause CopyQuit CopyRelaunch CopySwitch DeleteLastHourMenu DeletePaths DeletedRow DirectPasteSettings DocumentIcon DropHoverIcon DropToNotch EarlyReturn EmptyStatesAndLeaks ExpiryAsks ExportFirst FaultHalfWritten FaultLogo FaultRepairs FaultSearchTwo HoldAndExpire RefusedDeleteAgain RefusedWrites ScreenAtStart UnfinishedExport UnreadableSettings UnsavedCopy UnsavedSlot
            FaultSearchThree
            FeedRowActionLabels FirstMinutes FrostedSettingsHeaderPlate FrostedTheme HerdrAdapter HerdrClose HistoryOrdering HistoryUnavailable
            Hover IdleMemoryPurge IgnoreNextOwnText IgnoredAtStart Image LibraryActionPaths LibraryBackdrops LibraryDisplayOptions LibraryFailedDelete LibraryFocusRing LibraryHeaderCounts LibraryHeaderFirst LibraryHoverIntent LibraryIconsSidebar LibraryKeptRows LibraryKeyboard LibraryLeftover LibraryMotion LibraryPages LibraryPreviewPane LibraryScale LibrarySections LibrarySelection LibrarySettingsSections LibrarySidebarHover LibraryThemeContrast LibraryThemeLayout LibraryTimeColumn LibraryUndoDelete LibraryWindow LimitsAtOnce LoginItem LogoColours MemoryRetention MissingFile NotchHandoff NotchHoverSelection NotchLeave NotchShell NotchWords PanelBackground PanelMotion PanelTabOrder PasteDestination PasteFromOrbit PasteQueue PasteQueueGate PasteQueueNext PasteQueueNotch PasteQueueRepeat PasteQueueTurns PauseEndsClosed PictureLimit PinnedBudget Pins Preview PreviewPerf PreviewRest PreviewReuse PreviewSelection
            AppTexts KeysAndVoice LibrarySearchTiming
            QuitClearScope QuitConfirmedDeletion QuitDropShutdown QuitFailureNotice QuitLateUserDeletion
            QuitOrderedDeletion QuitRepairedClearNotice SaveFailure SealedPoll Search SecondReading Settings SettingsSegmentedKeyboard SettingsToolbar ShelfGridPlace ShelfKeys ShelvesLoseNothing StudyLibrary T3CodeAdapter T3CodeLook T3CodeOpen T3CodePort T3CodeSetup T3CodeSilence UndoLeftovers WatchAppQuit WatchChannelLabel WatchSignal Workspace WorkspaceNavigation
            ClearedAtQuit TimerClock TimerClockLaunch ToldOnce
            FocusStays SecondReader SettingsPinsLine SmallFaults StayInDock
            WorkspaceRecord ZoomableImage ZoomableImageResolution
            LibraryKeepsPlace
            AgentBannerRest AgentDustMemory AgentOpenOrder AgentPageRest AgentSilkRest AgentUnlock AgentUnlockCost ClaudeCare ClaudeConnect ClaudeCost ClaudeFacts ClaudeRequests ClaudeVersions CodexHalf CodexLive CodexReading HerdrReply AgentWeekCharts AgentLogos LibraryAgentsReturn
            CopyChanged CopyChangedOffMain SelectionTakenBack
            Collect CollectKeepsKeyboard QueueTicked
            LateRegexTimeout StaleSeal WithdrawnFile UnreadableRecord QueueDeletedFile QueueLivingClip PasteNextTakesItsClip DeletedHalfPlaces
            UnreadLateText StartHalfWritten AnnouncedText MarkDuringFileLook TakenBackCopy LateMarkRace TakenBackHalf LateQuestionLimit AskedPicture
            DragOut DragOutShelf DragLargePictureEnds
            ClipboardThreads
            ClipboardKinds
            ClipboardSlowApp
            LookCopy
            SecretGaps
            LibraryChartsRest LibraryRightPicture
            AgentRecent KeptSettings PinNames CalendarReads KeyboardLayouts LibraryCapsLock LibraryQueueUndo QuitDuringAlerts QuitWhileAsking
            SystemPage SystemPicture SystemCost
            LibraryPictureCache LimitsNobodyChose AgentWaits PlainPasteMany
            QuitHistoryShut FinishClearAsks ClickPastes
            DeletedLeavesLater
        """.split()
        expected = sorted(name + "AppProbe" for name in reviewed)
        files = (HERE.parent / "App/Tests").glob("*AppProbe.swift")
        self.assertEqual(sorted(path.stem for path in files if path.is_file()), expected)
        result = self.shell("run-app-probes.sh", "--root", str(HERE.parent), "--list")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), expected)
        for stream in (result.stdout, result.stderr):
            self.assertNotIn("FAIL", stream)
        counts = runpy.run_path(str(HERE / "run-app-probes.sh"))["CHILD_COUNTS"]
        self.assertEqual({name: counts[name] for name in expected if counts.get(name)}, {
            "DeletePathsAppProbe": 51, "DeletedRowAppProbe": 9, "QuitFailureNoticeAppProbe": 15,
            "QuitRepairedClearNoticeAppProbe": 27, "AccessibilityAuditAppProbe": 20,
            "AgentClosedNotchAppProbe": 1,
        })

    def test_listing_rejects_fail_on_either_stream(self):
        tests = self.home / "App/Tests"
        tests.mkdir(parents=True)
        for name, stream in (("NotchShellAppProbe", "stderr"), ("FAILAppProbe", "stdout")):
            with self.subTest(name=name):
                (tests / (name + ".swift")).write_text("// missing requested-window checks\n")
                result = self.shell("run-app-probes.sh", "--root", str(self.home), "--list", "--filter", name)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("FAIL", getattr(result, stream))
                self.assertEqual(result.stdout.splitlines(), [name])

    def test_probe_requires_exactly_one_completed_parent(self):
        check = runpy.run_path(str(HERE / "run-app-probes.sh"))["completion_error"]
        home = self.home / "home"
        home.mkdir()
        complete = "ORBIT-COMPLETE token 40\n"
        end = "ORBIT-END 40 orders=0\n"
        own = home / "sound-40.log"
        start = "ORBIT-MUTE ready pid=40\nORBIT-ENTER token 40 isolated=0\n"
        (self.home / "processes.log").write_text("-\nP token 40 10 22\n")
        for bad in ("", complete * 2, "ORBIT-COMPLETE token 41\n", "ORBIT-COMPLETE stale 40\n"):
            own.write_text(start + bad)
            self.assertIn("stopped before its end", check(self.home, "Example", complete + end, "token", 40))
            own.write_text(start + complete)
            self.assertIn("stopped before its end", check(self.home, "Example", bad + end, "token", 40))
        self.assertIsNone(check(self.home, "Example", complete + end, "token", 40))
        self.assertIn("undo boundary", check(self.home, "LibraryUndoDeleteAppProbe", complete, "token", 40))
        self.assertIn("accessibility", check(self.home, "AccessibilityAuditAppProbe", complete + end, "token", 40))

    def test_probe_stage_identity_cannot_be_replaced_by_a_duplicate(self):
        runner = runpy.run_path(str(HERE / "run-app-probes.sh"))
        check = runner["stage_evidence"]
        for name, pairs in runner["EXPECTED"].items():
            def line(case, stage):
                if name == "DeletePathsAppProbe" and stage != "source":
                    return f"ok {case} {stage} checked\n"
                label = "ISOLATED" if name == "AccessibilityAuditAppProbe" else "PASS"
                return f"{label} case={case} stage={stage}\n"
            rows = [line(*pair) for pair in pairs]
            with self.subTest(name=name):
                self.assertTrue(check(name, "".join(rows)))
                self.assertFalse(check(name, "".join(rows[:-1])))
                self.assertFalse(check(name, "".join(rows[:-1] + rows[:1])))
                self.assertFalse(check(name, "".join(rows + rows[:1])))

    def test_audit_requires_distinct_surface_and_check_pairs(self):
        check = runpy.run_path(str(HERE / "run-app-probes.sh"))["audit_evidence"]
        rows = [f"RESULT | ShortcutRecording | check {i} | PASS | synthetic\n" for i in range(148)]
        summary = "SUMMARY total=149 passed=149 failed=0\n"
        counts = [f"{design}-{mode}=1" for design in ("Classic", "Graphite", "Paper", "Slate", "Harbor", "Frosted", "macOS")
                  for mode in ("dark", "light")]
        def audit(values):
            return "".join(rows) + "RESULT | Designs14x | contrast | PASS | " + " ".join(values) + "\n" + summary
        self.assertTrue(check(audit(counts)))
        for bad in (counts[:-1], counts[:-1] + counts[:1], counts[:-1] + ["macOS-light=0"],
                    counts[:-1] + ["Unknown-light=1"], counts + counts[:1]):
            self.assertFalse(check(audit(bad)))
        self.assertFalse(check("".join(rows) + "RESULT | Other | contrast | PASS | synthetic\n" + summary))
        rows.append("RESULT | Designs14x | contrast | PASS | " + " ".join(counts) + "\n")
        rows[1] = rows[0]
        self.assertFalse(check("".join(rows) + summary))

    def test_each_guarded_child_must_finish_once(self):
        check = runpy.run_path(str(HERE / "run-app-probes.sh"))["child_error"]
        home = self.home / "home"
        home.mkdir()
        journal = self.home / "processes.log"
        journal.write_text("-\nP token 40 1 0\nP token 41 1 1\nP token 42 1 2\n")
        for pid in (41, 42):
            start = f"ORBIT-MUTE ready pid={pid}\nORBIT-ENTER token {pid} isolated=0\n"
            end = f"ORBIT-COMPLETE token {pid}\n"
            path = home / f"sound-{pid}.log"
            path.write_text(start + end)
        self.assertIsNone(check(self.home, "Example", "token", 40))
        self.assertIn("count", check(self.home, "DeletedRowAppProbe", "token", 40))
        for probe in ("CalendarAccess", "CheckedMenuFeedback", "ClassicLibrary", "ClipActions", "DocumentIcon", "LibraryActionPaths", "NotchShell",
                      "StudyLibrary", "Workspace", "WorkspaceNavigation", "WorkspaceRecord"):
            self.assertIn("count", check(self.home, probe + "AppProbe", "token", 40))
        for bad in ("", end, start, start + end * 2, end + start,
                    start + "ORBIT-COMPLETE token 41\n", start + "ORBIT-COMPLETE stale 42\n"):
            path.write_text(bad)
            self.assertIn("guarded child", check(self.home, "Example", "token", 40))
        path.unlink()
        self.assertIn("missing", check(self.home, "Example", "token", 40))

    def test_only_audit_allows_exactly_twenty_isolated_children(self):
        check = runpy.run_path(str(HERE / "run-app-probes.sh"))["child_error"]
        home = self.home / "home"
        home.mkdir()
        journal = self.home / "processes.log"
        journal.write_text("-\nP token 40 1 0\n")
        for pid in range(41, 62):
            with journal.open("a") as log:
                log.write(f"P token {pid} 1 {pid}\n")
            (home / f"sound-{pid}.log").write_text(
                f"ORBIT-MUTE ready pid={pid}\nORBIT-ENTER token {pid} isolated=1\n")
            error = check(self.home, "AccessibilityAuditAppProbe", "token", 40)
            self.assertEqual(error is None, pid == 60)
            self.assertIsNotNone(check(self.home, "Example", "token", 40))

    def test_defaults_proof_is_specific_to_panel_background(self):
        check = runpy.run_path(str(HERE / "run-app-probes.sh"))["child_error"]
        home = self.home / "home"
        home.mkdir()
        (self.home / "processes.log").write_text("-\nP token 40 1 0\nP token 41 1 1\n")
        own = home / "sound-40.log"
        for line in ("", "ORBIT-DEFAULTS 42\n", "ORBIT-DEFAULTS 41\n" * 2):
            own.write_text(line)
            self.assertIsNotNone(check(self.home, "PanelBackgroundAppProbe", "token", 40))
        own.write_text("ORBIT-DEFAULTS 41\n")
        self.assertIsNone(check(self.home, "PanelBackgroundAppProbe", "token", 40))
        self.assertIsNotNone(check(self.home, "Example", "token", 40))

    def test_probe_cleanup_rejects_foreign_or_reused_pids(self):
        close = runpy.run_path(str(HERE / "run-app-probes.sh"))["close_processes"]
        journal = self.home / "processes.log"
        pid = os.getpid() + 10
        record = f"+\nP token {pid} 10 22\n"
        with patch("os.kill") as kill, patch.dict(close.__globals__, live_identity=lambda _: (os.getuid(), 10, 23)):
            journal.write_text(record)
            self.assertEqual(close(journal, "token", 40), [])
            journal.write_text(record)
            with self.assertRaises(RuntimeError):
                close(journal, "wrong", 40)
            kill.assert_not_called()

    def test_owner_step_explains_signing_before_consent(self):
        script = (HERE / "owner-session.sh").read_text()
        step = next(line for line in script.splitlines() if "Step 1 [build]" in line)
        for text in ("without local signing settings", "--skip-build", "installed signed app"):
            self.assertIn(text, step)

    def test_missing_and_abbreviated_owner_flags_stop_before_any_process(self):
        for module in MODULES:
            for flags in ([], ["--owner-r"]):
                args = ["test", *flags]
                if module is copy_latency:
                    args.extend(["--store-dir", str(self.root / "store")])
                with self.subTest(module=module, flags=flags), patch.object(sys, "argv", args), \
                     patch("subprocess.Popen", side_effect=AssertionError), patch("orbit_work.begin") as begin, \
                     contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as result:
                    module.main()
                self.assertEqual(result.exception.code, 2)
                begin.assert_not_called()
        for flag in ("1", "--owner-r"):
            run = self.shell("paste-trials.sh", flag)
            self.assertEqual(run.returncode, 2)
            self.assertIn("--owner-run", run.stderr)

    def test_each_notice_precedes_live_tools_and_missing_workspace_stops_run(self):
        for module, word in zip(MODULES, ("clipboard", "keyboard", "clipboard", "pointer", "retention", "stops")):
            args = ["test", "--owner-run"]
            if module is copy_latency:
                args.extend(["--store-dir", str(self.root / "store")])
            err = io.StringIO()
            with self.subTest(module=module), patch.object(sys, "argv", args), \
                 patch("subprocess.Popen", side_effect=AssertionError), \
                 patch("orbit_work.builds", side_effect=ValueError("blocked")), \
                 patch("os.umask"), contextlib.redirect_stderr(err):
                try:
                    code = module.main()
                except SystemExit as exc:
                    code = exc.code
                self.assertNotEqual(code, 0)
                self.assertIn(word, err.getvalue().lower())

    def test_empty_or_failed_workspace_helper_stops_before_build(self):
        for code in ("0", "1"):
            self.fake("python3", "exit " + code + "\n")
            for name, args in (("paste-trials.sh", ["--owner-run"]), ("bench-seed.sh", ["--db", self.root / "new"])):
                result = self.shell(name, *args)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertNotIn("Log: ", result.stdout)
        self.assertFalse(list(self.root.iterdir()))

    def test_builds_rejects_linked_parent_and_tmp_never_falls_back(self):
        with patch.object(tempfile, "tempdir", str(self.home)), patch("os.umask"), \
             contextlib.redirect_stderr(io.StringIO()):
            work = orbit_work.begin("owner-session", "test")
            self.assertEqual(work.parent, self.root)
            self.assertEqual(Path(tempfile.gettempdir()), work / "tmp")
            for key in ("TMPDIR", "TMP", "TEMP", "SWIFTPM_MODULECACHE_OVERRIDE", "CLANG_MODULE_CACHE_PATH"):
                self.assertIn(work, Path(os.environ[key]).parents)
        other = self.home / "new-home"
        other.mkdir()
        (other / "Projects").symlink_to(self.home)
        with patch.dict(os.environ, HOME=str(other)), self.assertRaises(ValueError):
            orbit_work.builds()

    def test_seed_requires_single_new_physical_database_and_cleans_only_its_work(self):
        self.fake("swift", r'''
[[ "$TMPDIR" == "$HOME/Projects/orbit-work/builds/bench-seed-"*/tmp/ ]]
[[ "$*" == *"--scratch-path "* && "$*" == *"--cache-path "* && "$*" == *"--scale 1000" ]]
echo "$TMPDIR"
''')
        keep = self.root / "existing"
        keep.write_text("sentinel")
        (self.root / "escape").symlink_to(self.home)
        for store in (keep, self.home / "outside", self.root / "escape/store", self.root / "../store"):
            self.assertNotEqual(self.shell("bench-seed.sh", "--db", store).returncode, 0)
        self.assertNotEqual(self.shell("bench-seed.sh", "--db", self.root / "one", "--db", keep).returncode, 0)
        result = self.shell("bench-seed.sh", "--db", self.root / "new store", "--scale", "1000")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(Path(result.stdout.strip()).exists())
        self.assertEqual(keep.read_text(), "sentinel")

    def test_paste_fake_compiler_runner_and_failure_cleanup(self):
        self.fake("xcrun", r'''
[[ "$TMPDIR" == "$HOME/Projects/orbit-work/builds/paste-trials-"*/tmp/ ]]
out="${!#}"
[[ "$out" == "$TMPDIR"orbit-paste-scratch.*/runner ]]
cat > "$out" <<'STUB'
#!/bin/bash
[[ "$1" == "--owner-run" && "$2" == 3 && -d "$3" && -f "$4" ]] || exit 4
echo "$3"
STUB
chmod 700 "$out"
''')
        run = self.shell("paste-trials.sh", "--owner-run", "3")
        self.assertEqual(run.returncode, 0, run.stderr)
        scratch, log = run.stdout.splitlines()
        self.assertFalse(Path(scratch).exists())
        self.assertTrue(Path(log.removeprefix("Log: ")).is_file())
        self.assertIn("TextEdit", run.stderr)
        self.fake("xcrun", "exit 3\n")
        self.assertNotEqual(self.shell("paste-trials.sh", "--owner-run").returncode, 0)
        self.assertFalse(list(self.root.glob("*/tmp/orbit-paste-scratch.*")))

    def test_fixture_requires_exact_store_seed_and_open_lock(self):
        store = self.root / "fixture one"
        store.mkdir()
        for name in ("orbit.sqlite", ".orbit-bench.lock"):
            (store / name).touch()
        seal = store / ".orbit-bench.json"
        command = f"Orbit -OrbitBenchHooks YES -OrbitBenchOffscreen YES -OrbitStoreDirectory {store}"
        with patch("subprocess.run") as run:
            run.return_value.stdout = command
            with self.assertRaises(ValueError):
                orbit_work.require_fixture("42", store)
            seal.write_text('{"version":1,"itemCount":5}')
            orbit_work.require_fixture("42", store)
            self.assertEqual(run.call_args.args[0][-1], str(store / ".orbit-bench.lock"))
            with self.assertRaises(ValueError):
                orbit_work.require_fixture("42", self.root / "another")
            for wrong in ("Orbit", command + " -OrbitBenchHooks NO", command.replace("YES", "NO")):
                run.return_value.stdout = wrong
                with self.assertRaises(ValueError):
                    orbit_work.require_fixture("42", store)
            run.side_effect = [subprocess.CompletedProcess([], 0, command), subprocess.CalledProcessError(1, "lsof")]
            with self.assertRaises(subprocess.CalledProcessError):
                orbit_work.require_fixture("42", store)

    def test_owner_dry_run_has_no_side_effects_or_global_kill_and_previews_offscreen_b09(self):
        result = self.shell("owner-session.sh", "--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        for text in ("-OrbitBenchOffscreen YES", "paste-trials.sh --owner-run", "Quit normal Orbit",
                     str(self.root), "synthetic text and PNGs", "git archive HEAD"):
            self.assertIn(text, result.stdout)
        self.assertFalse(list(self.root.iterdir()))
        script = (HERE / "owner-session.sh").read_text()
        for text in ("pkill", "rm -rf /Applications", "rm -rf \"$RAW_DIR", "TMPDIR:-/tmp"):
            self.assertNotIn(text, script)
        for text in ("can_install && mkdir /Applications/Orbit.app", "Refusing to replace trace",
                     '""|[Ss])', "BENCH_PID=$!", "codesign --verify --strict /Applications/Orbit.app"):
            self.assertIn(text, script)

    def test_child_cleanup_only_signals_its_own_job_and_refuses_foreign_paths(self):
        script = (HERE / "owner-session.sh").read_text()
        functions = script[script.index('ACTIVE_FIXTURE_ROOT=""'):script.index("trap cleanup_tmp EXIT")]
        # No owner step is sourced or invoked. Shadow all process and cleanup operations.
        test = r'''
jobs() { echo 123; }
kill() { echo "kill $*"; }
wait() { echo "wait $*"; }
rm() { echo "rm $*"; }
WORK="$HOME/work"
BENCH_PID=123
ACTIVE_FIXTURE_ROOT="$WORK/tmp/orbit-b09-fixture.123"
cleanup_tmp || exit 1
ACTIVE_FIXTURE_ROOT="$HOME/foreign"
cleanup_tmp && exit 2
BENCH_PID=999
cleanup_tmp && exit 3
exit 0
'''
        result = subprocess.run(["/bin/bash", "-c", functions + test], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("kill -TERM 123", result.stdout)
        self.assertIn("wait 123", result.stdout)
        self.assertNotIn("kill -TERM 999", result.stdout)
        self.assertNotIn("foreign", result.stdout)
        self.assertEqual(result.stdout.count("rm -rf"), 1)

    def test_scale_rechecks_for_orbit_before_each_child(self):
        with patch("subprocess.run") as run, patch("subprocess.Popen", side_effect=AssertionError):
            for status in (0, 2):
                run.return_value.returncode = status
                with self.assertRaises(scale_footprint.ScaleCheckError):
                    scale_footprint.measure_launch_footprint_bytes("fake", "store", 0)

    def test_live_swift_entry_points_check_owner_before_input(self):
        for name in ("paste-trials", "cpu-wakeups", "copy-latency", "churn-leaks", "burst-footprint"):
            source = (HERE / (name + ".swift")).read_text()
            self.assertIn('"--owner-run"', source)
            self.assertIn("FileHandle.standardError.write", source[source.index('"--owner-run"'):])
        paste = (HERE / "paste-trials.swift").read_text()
        self.assertLess(paste.index('"--owner-run"'), paste.index("let trials = Trials("))
        self.assertIn("canonicalPath(args[4])", paste)
        self.assertIn("canonicalPath(args[2]) == folder.path", paste)

    def test_paste_runner_accepts_only_the_scratch_folder_the_script_makes(self):
        # The fake-compiler case stubs the runner, so compare the real folder check with mktemp's template.
        script = (HERE / "paste-trials.sh").read_text()
        template = re.findall(r'mktemp -d "\$WORK/tmp/(orbit-paste-scratch[^"/X]*)(X+)"', script)
        self.assertEqual(len(template), 1, "one scratch template in paste-trials.sh")
        prefix, length = template[0][0], len(template[0][1])
        paste = (HERE / "paste-trials.swift").read_text()
        self.assertEqual(set(re.findall(r'"(orbit-paste-scratch[^"]*)"', paste)), {prefix})
        self.assertIn(f'scratchPrefix = "{prefix}"', paste)
        self.assertIn("scratchName.hasPrefix(scratchPrefix)", paste)
        self.assertIn(f"scratchName.count == scratchPrefix.count + {length}", paste)
        self.assertIn('folder.deletingLastPathComponent().lastPathComponent == "tmp"', paste)


if __name__ == "__main__":
    unittest.main()

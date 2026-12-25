"""The test copy is made from a made-up app with every system command faked. Nothing is signed or opened."""
import contextlib
import io
import plistlib
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

import orbit_work
import prepare_test_copy as copy


class PrepareTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(dir=orbit_work.builds())
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.source = self.root / "Applications/Orbit.app"
        (self.source / "Contents/MacOS").mkdir(parents=True)
        self.write_info(copy.REAL_ID)
        self.folder = self.root / copy.FOLDER
        self.calls, self.running, self.failing, self.stop_after = [], [1, 1], None, None

    def write_info(self, bundle_id):
        (self.source / "Contents/Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleIdentifier": bundle_id, "CFBundleExecutable": "Orbit", "LSUIElement": True}))

    def run_fake(self, command, **_):
        name = Path(command[0]).name
        if name == "pgrep":
            return SimpleNamespace(returncode=self.running.pop(0), stdout="", stderr="")
        self.calls.append(command)
        if name == "ditto":
            target = Path(command[2]) / "Contents"
            target.mkdir(parents=True)
            (target / "Info.plist").write_bytes((Path(command[1]) / "Contents/Info.plist").read_bytes())
            for names in Path(command[1]).glob("Contents/Resources/*.lproj/InfoPlist.strings"):
                (target / "Resources" / names.parent.name).mkdir(parents=True)
                (target / "Resources" / names.parent.name / names.name).write_bytes(names.read_bytes())
        if len(self.calls) == self.stop_after:
            raise KeyboardInterrupt
        text = "Identifier=x\nAuthority=Apple Development: Made Up\nAuthority=Root\n" if "-dvv" in command else ""
        return SimpleNamespace(returncode=int(name == self.failing), stdout="", stderr=text)

    def prepare(self, stamp="1"):
        return copy.prepare(self.source, self.folder, run=self.run_fake, stamp=stamp)

    def names(self):
        return [Path(call[0]).name for call in self.calls]

    def test_the_copy_has_its_own_id_home_and_settings_and_is_signed_like_the_original(self):
        before = (self.source / "Contents/Info.plist").read_bytes()
        app = self.prepare()
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        self.assertEqual(info["CFBundleIdentifier"], copy.BUNDLE_ID)
        self.assertEqual(info["LSEnvironment"], {"CFFIXED_USER_HOME": str(self.folder / "home")})
        self.assertEqual((info["CFBundleExecutable"], info["LSUIElement"]), ("Orbit", True))
        self.assertEqual((self.source / "Contents/Info.plist").read_bytes(), before, "the original is only read")
        self.assertEqual(self.names(), ["codesign", "codesign", "defaults", "defaults", "defaults", "ditto", "codesign", "codesign", "open"])
        self.assertIn("Apple Development: Made Up", self.calls[6])
        write = self.calls[2]
        self.assertEqual(write[1:5], ["write", copy.BUNDLE_ID, "OrbitSettings", "-data"])
        self.assertEqual(plistlib.loads(bytes.fromhex(write[5])), copy.settings())
        self.assertEqual(self.calls[4][1:], ["write", copy.BUNDLE_ID, "OrbitShowRunningAgents", "-bool", "NO"],
                         "the copy doesn't look for your running agents or show their requests over the notch")
        self.assertEqual(self.calls[8][1:], ["-g", str(app)])
        for call in self.calls[2:]:
            self.assertNotIn(str(self.source), call[2:] if Path(call[0]).name == "ditto" else call)

    def test_the_copy_never_shows_the_name_of_the_real_app(self):
        names = self.source / "Contents/Resources/en.lproj/InfoPlist.strings"
        names.parent.mkdir(parents=True)
        names.write_text('"CFBundleDisplayName" = "Soltro";\n', encoding="utf-8")
        app = self.prepare()
        copied = (app / "Contents/Resources/en.lproj/InfoPlist.strings").read_text(encoding="utf-8")
        self.assertEqual(copied, '"CFBundleDisplayName" = "Orbit Test Copy";\n"CFBundleName" = "Orbit Test Copy";\n')
        self.assertEqual(names.read_text(encoding="utf-8"), '"CFBundleDisplayName" = "Soltro";\n', "the original is only read")

    def test_a_hotkey_saved_in_the_last_copy_is_replaced_by_the_default_each_time(self):
        for stamp in ("1", "2"):
            self.calls, self.running = [], [1, 1]
            self.prepare(stamp=stamp)
            self.assertEqual(self.calls[3][1:], ["write", copy.BUNDLE_ID, "KeyboardShortcuts_OrbitOpenHistory", "-string",
                                                 '{"carbonKeyCode":9,"carbonModifiers":4352}'])

    def test_settings_let_in_only_the_drivers_clips_and_never_throw_history_away(self):
        values = copy.settings()
        self.assertEqual((values["ignoreAllAppsExceptListed"], values["ignoredApps"]), (True, [copy.CLIP_SOURCE]))
        self.assertEqual((values["clearOnQuit"], values["launchAtLogin"], values["historyLimit"]), (False, False, 100_000))
        self.assertNotIn("expireAfterDays", values)

    def test_a_running_orbit_or_an_unreadable_process_list_stops_it_before_anything_changes(self):
        for code in (0, 2, 3):
            with self.subTest(code=code):
                self.running = [code]
                with self.assertRaisesRegex(copy.Refused, "Quit it"):
                    self.prepare()
        self.assertEqual(self.calls, [])
        self.assertFalse(self.folder.exists())

    def test_an_orbit_opened_meanwhile_keeps_the_copy_closed(self):
        self.running = [1, 0]
        with self.assertRaises(copy.Refused):
            self.prepare()
        self.assertNotIn("open", self.names())
        self.assertEqual(self.bundle_ids(), [], "the copy has no name that macOS could open yet")

    def test_a_failed_step_keeps_the_copy_closed(self):
        for name in ("codesign", "ditto", "defaults"):
            with self.subTest(name=name):
                self.calls, self.running, self.failing = [], [1, 1], name
                with self.assertRaises(copy.Refused):
                    self.prepare(stamp=name)
                self.assertNotIn("open", self.names())

    def test_an_app_that_is_not_orbit_is_not_copied(self):
        self.write_info(copy.BUNDLE_ID)
        with self.assertRaises(copy.Refused):
            self.prepare()
        self.assertEqual(self.calls, [])

    def test_the_last_copy_and_its_clips_are_set_aside_not_deleted(self):
        self.prepare()
        (self.folder / "home/clip").write_text("made up")
        self.running = [1, 1]
        self.prepare(stamp="2")
        self.assertEqual((self.folder / "old-2/home/clip").read_text(), "made up")
        self.assertTrue((self.folder / "old-2" / copy.APP_NAME).is_dir())
        self.assertFalse((self.folder / "home/clip").exists())

    def test_a_linked_folder_is_refused(self):
        self.folder.parent.mkdir(parents=True)
        (self.root / "elsewhere").mkdir()
        self.folder.symlink_to(self.root / "elsewhere")
        with self.assertRaisesRegex(copy.Refused, "link"):
            self.prepare()
        self.assertEqual(list((self.root / "elsewhere").iterdir()), [])

    def bundle_ids(self):
        """What macOS could open in the folder: every .app, by the ID it has now."""
        return [plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"]
                for app in self.folder.glob("*.app")]

    def test_stopped_at_any_step_nothing_that_can_be_opened_is_left(self):
        steps = ["codesign", "codesign", "defaults", "defaults", "defaults", "ditto", "codesign", "codesign", "open"]
        for stop in range(1, len(steps)):
            with self.subTest(after=f"{stop} {steps[stop - 1]}"):
                self.calls, self.running, self.stop_after = [], [1, 1], stop
                with self.assertRaises(KeyboardInterrupt):
                    self.prepare(stamp=str(stop))
                self.assertEqual(self.names(), steps[:stop])
                self.assertEqual(self.bundle_ids(), [])
        self.assertNotIn(".", copy.UNFINISHED, "with any ending macOS would open it")

    def test_the_settings_are_written_before_there_is_anything_to_open(self):
        self.prepare()
        self.assertLess(self.names().index("defaults"), self.names().index("ditto"))

    def test_what_a_stopped_run_left_is_set_aside_and_the_next_run_starts_fresh(self):
        self.stop_after = 6
        with self.assertRaises(KeyboardInterrupt):
            self.prepare()
        self.stop_after, self.running = None, [1, 1]
        app = self.prepare(stamp="2")
        self.assertEqual(self.bundle_ids(), [copy.BUNDLE_ID])
        self.assertTrue(app.is_dir())
        self.assertTrue((self.folder / "old-2" / copy.UNFINISHED).is_dir())

    def test_an_app_with_a_link_inside_is_refused_before_anything_changes(self):
        real = self.source / "Contents"
        before = (real / "Info.plist").read_bytes()
        whole = self.root / "Linked.app"
        whole.mkdir()
        (whole / "Contents").symlink_to(real)
        deep = self.source / "Contents/Resources/deep"
        deep.mkdir(parents=True)
        (deep / "link").symlink_to("/nowhere")
        for source in (whole, self.source):
            with self.subTest(source=source.name), self.assertRaisesRegex(copy.Refused, "link"):
                self.running = [1, 1]
                copy.prepare(source, self.folder, run=self.run_fake, stamp="1")
        self.assertEqual(self.calls, [])
        self.assertFalse(self.folder.exists())
        self.assertEqual((real / "Info.plist").read_bytes(), before)

    def test_a_folder_that_cannot_be_read_is_refused_since_a_link_could_hide_in_it(self):
        locked = self.source / "Contents/Locked"
        locked.mkdir()
        (locked / "link").symlink_to("/nowhere")
        locked.chmod(0)
        self.addCleanup(locked.chmod, 0o700)
        with self.assertRaises(PermissionError):
            self.prepare()
        self.assertEqual(self.calls, [])
        self.assertFalse(self.folder.exists())

    def test_without_the_owner_flag_nothing_starts(self):
        error = io.StringIO()
        with contextlib.redirect_stderr(error):
            self.assertEqual(copy.main([]), 2)
        self.assertIn("Nothing was started", error.getvalue())


if __name__ == "__main__":
    unittest.main()

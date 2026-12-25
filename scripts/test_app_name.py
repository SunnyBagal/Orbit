"""The app is called Soltro. A text that a person can read must not say Orbit any more; the inner names must go on doing so.
If the first test fails, run scripts/app_name.py --write and look at what it changed. Text only: nothing is built or started."""
import re
import unittest

import app_name

ROOT = app_name.ROOT


def changed(source, file="Some.swift"):
    return app_name.swift(source, file)


class AppNameTests(unittest.TestCase):
    def test_no_visible_text_says_orbit(self):
        self.assertEqual(app_name.listed(app_name.changes()), [], "scripts/app_name.py --write changes these")

    def test_the_bundle_says_soltro_and_keeps_its_inner_names(self):
        project = (ROOT / "project.yml").read_text(encoding="utf-8")
        plist = (ROOT / "App/Info.plist").read_text(encoding="utf-8")
        shown = (ROOT / "App/Resources/en.lproj/InfoPlist.strings").read_text(encoding="utf-8")
        for key in ("CFBundleDisplayName", "CFBundleName"):
            self.assertIn(f'"{key}" = "Soltro";\n', shown)
        # Finder shows that name only while the plain one is the name of the file, so this one stays Orbit.
        for key, value in (("CFBundleDisplayName", "Orbit"), ("CFBundleName", "Soltro")):
            self.assertRegex(plist, rf"<key>{key}</key>\s*<string>{value}</string>")
        self.assertRegex(plist, r"<key>LSHasLocalizedDisplayName</key>\s*<true/>")
        for line in ("CFBundleDisplayName: Orbit", "CFBundleName: Soltro", "LSHasLocalizedDisplayName: true", "PRODUCT_NAME: Orbit", "PRODUCT_BUNDLE_IDENTIFIER: com.sunnybagal.orbit",
                     "PRODUCT_BUNDLE_IDENTIFIER: com.sunnybagal.orbit.chats", "PRODUCT_BUNDLE_IDENTIFIER: com.sunnybagal.orbit.agents"):
            self.assertIn(f"        {line}\n", project)

    def test_what_people_already_have_keeps_its_name(self):
        for file, text in (
            ("Packages/ClipCore/Sources/ClipCore/BenchStoreLease.swift", '.appendingPathComponent("Orbit", isDirectory: true)'),
            ("Packages/ClipCore/Sources/ClipCore/ClipboardExporter.swift", 'secureSubdirectoryName = "Orbit Secure Texts"'),
            ("App/Sources/T3CodeSignIn.swift", 'item[kSecAttrLabel] = "Orbit: T3 Code"'),
            ("App/Sources/AgentLook.swift", 'case orbit = "Orbit"'),
            ("App/Sources/PanelBackgrounds.swift", 'case graphite = "Orbit Graphite"'),
            ("App/Sources/AppSettings.swift", 'valuesKey = "OrbitSettings"'),
            ("App/Sources/OrbitStatusItem.swift", '"OrbitStatusItem"'),
            ("Packages/ClipCore/Sources/ClipCore/Snapshot.swift", '"com.sunnybagal.orbit.item-id"'),
        ):
            with self.subTest(file):
                self.assertIn(text, (ROOT / file).read_text(encoding="utf-8"))

    def test_the_shown_name_of_a_saved_background_is_not_its_saved_one(self):
        source = (ROOT / "App/Sources/PanelBackgrounds.swift").read_text(encoding="utf-8")
        self.assertIn("withTitle: theme.title,", source)
        self.assertNotIn("withTitle: theme.rawValue", source)

    def test_an_old_name_is_found_wherever_it_hides(self):
        for old, new in (
            ('"Quit Orbit"', '"Quit Soltro"'),
            (r'"Paused.\n\nOrbit isn’t saving"', r'"Paused.\n\nSoltro isn’t saving"'),
            (r'"\(name(of: "Orbit")): Orbit’s own"', r'"\(name(of: "Soltro")): Soltro’s own"'),
            ('"An Orbit window, an Orbit menu"', '"A Soltro window, a Soltro menu"'),
            ('#"{"name":"orbit","title":"Orbit"}"#', '#"{"name":"orbit","title":"Soltro"}"#'),
            ('"""\n  Orbit "keeps" it\n  """', '"""\n  Soltro "keeps" it\n  """'),
            ('f(/a"b/); say("Orbit")', 'f(/a"b/); say("Soltro")'),
            ('#"""#; "Orbit-Clip"', '#"""#; "Soltro-Clip"'),
        ):
            with self.subTest(old):
                self.assertEqual(changed(old), new)
                self.assertEqual(changed(new), new, "a second run changes nothing")

    def test_code_comments_and_inner_names_are_left_alone(self):
        for source in (
            "// Orbit's own", '/* "Orbit" /* Orbit */ "Orbit" */', "let Orbit = Orbit(1)", '"OrbitSettings"', '"com.sunnybagal.orbit"',
            '"/Applications/Orbit.app/Contents/MacOS/Orbit"', '"~/Library/Application Support/Orbit"', r'"\(Orbit.name)"', '"Orbits"',
            '"in Orbit Secure Texts/"', '"delete “Orbit: T3 Code”"',
        ):
            with self.subTest(source):
                self.assertEqual(changed(source), source)

    def test_a_word_that_stays_in_one_file_is_found_in_another(self):
        self.assertEqual(changed('"Orbit"', "AgentLook.swift"), '"Orbit"')
        self.assertEqual(changed('"Orbit"', "LibraryWindow.swift"), '"Soltro"')
        self.assertEqual(changed(r'"Orbit \(x)"', "AgentLook.swift"), r'"Soltro \(x)"')

    def test_docs_change_prose_and_the_names_of_menus_only(self):
        for old, new in (
            ("Orbit keeps `Orbit.app` and `Quit Orbit`.\n", "Soltro keeps `Orbit.app` and `Quit Soltro`.\n"),
            ("[Orbit](https://github.com/x/Orbit)\n", "[Soltro](https://github.com/x/Orbit)\n"),
            ("an **Orbit Test Copy**\n```\nOrbit\n```\nOrbit\n", "an **Orbit Test Copy**\n```\nOrbit\n```\nSoltro\n"),
        ):
            with self.subTest(old):
                self.assertEqual(app_name.doc(old, "docs/x.md"), new)

    def test_every_file_it_should_read_is_there(self):
        for file in (*app_name.KEYS, *app_name.DOCS, *app_name.SWIFT, app_name.PROBES):
            self.assertTrue((ROOT / file).exists(), file)
        self.assertGreater(len(app_name.swift_files()), 100)

    def test_every_exception_is_still_needed(self):
        texts = "\n".join(path.read_text(encoding="utf-8") for path in app_name.swift_files() + [ROOT / file for file in app_name.DOCS])
        for file, text, why in (*app_name.KEEP, *app_name.KEEP_WHOLE):
            self.assertTrue(why)
            self.assertTrue(re.search(re.escape(text), texts), text)


if __name__ == "__main__":
    unittest.main()

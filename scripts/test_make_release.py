"""The release script against stand-ins. Nothing is built, signed or sent, and the real tools for that never run."""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
import unittest.mock

import orbit_work

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "release"))
import make_release as release  # noqa: E402

IDENTITY = "Developer ID Application: Test Person (ABCDE12345)"
PROFILE = "secret-profile-name"
CALENDARS = "com.apple.security.personal-information.calendars"
STATE = {"object": {"dependencies": [
    {"packageRef": {"identity": n}, "state": {"name": "sourceControlCheckout", "checkoutState": {"version": v}}}
    for n, v in (("grdb.swift", "7.12.1"), ("keyboardshortcuts", "3.1.0"))]}}

# One program stands in for every tool. It keeps what it was asked in calls.jsonl and what is signed in signed.json,
# and `faults` (a JSON object in faults.json) makes it lie.
STAND_IN = r'''
import json, os, pathlib, plistlib, shutil, sys, tarfile
here = pathlib.Path(__file__).parent
tool, args = sys.argv[1], sys.argv[2:]
with (here / "calls.jsonl").open("a") as log:
    log.write(json.dumps([tool, args, sorted(k for k in os.environ if k.startswith("ORBIT_"))]) + "\n")
faults = json.loads((here / "faults.json").read_text())
signed = json.loads((here / "signed.json").read_text())
certificates = faults.get("certificates", ["Developer ID Application: Test Person (ABCDE12345)"])
def end(code=0, out="", err=""):
    sys.stdout.write(out); sys.stderr.write(err); sys.exit(code)
def after(flag): return args[args.index(flag) + 1]
if tool in faults.get("not_ready", []) and args[0] in ("-checkFirstLaunchStatus", "history"): end(69, err="no answer for %s\n" % faults["secret"])
if args[0] == "-checkFirstLaunchStatus": end()
if faults.get("fail") == tool: end(1, err="broke for %s in %s\n" % (faults["secret"], os.environ["HOME"]))
if tool == "xcodebuild":
    app = pathlib.Path(after("-derivedDataPath")) / "Build/Products/Release/Orbit.app"
    (app / "Contents/MacOS").mkdir(parents=True); (app / "Contents/Resources").mkdir()
    for name in ["Orbit", "agents-helper", "chats-helper"] + faults.get("extra", []):
        (app / "Contents/MacOS" / name).write_bytes(bytes.fromhex("cffaedfe") + name.encode())
    shutil.copy("App/Info.plist", app / "Contents/Info.plist")
    packages = pathlib.Path(after("-derivedDataPath")) / "SourcePackages"
    packages.mkdir()
    (packages / "workspace-state.json").write_text(json.dumps(faults["packages"]))
elif tool == "codesign":
    path = pathlib.Path(args[-1])
    if "--sign" in args:
        by = after("--sign")
        if len(by) == 40: by = certificates[int(by, 16) - 1] # a SHA-1, as `security` lists it below
        signed[path.name] = {"by": by,"time": "--timestamp" in args, "runtime": "--options" in args,
            "name": after("--identifier") if "--identifier" in args else "com.sunnybagal.orbit",
            "rights": plistlib.loads(pathlib.Path(after("--entitlements")).read_bytes()) if "--entitlements" in args else {}}
        (here / "signed.json").write_text(json.dumps(signed))
    elif "--verify" in args: end(faults.get("verify", 0))
    else:
        s = {**signed[path.name], **faults.get("signature", {}).get(path.name, {})}
        if "--entitlements" in args: end(out=plistlib.dumps(s["rights"]).decode() if s["rights"] else "")
        end(err="Identifier=%s\nCodeDirectory v=1 flags=%s hashes=1\nAuthority=%s\n%sTeamIdentifier=%s\n" % (
            s["name"], "0x10000(runtime)" if s["runtime"] else "0x0(none)", s["by"],
            "Timestamp=1 Jan 2027\n" if s["time"] else "", s.get("team", "ABCDE12345")))
elif tool == "security":
    end(out="".join('  %d) %040X "%s"\n' % (n, n, name) for n, name in enumerate(certificates, 1)) + "     %d valid identities found\n" % len(certificates))
elif tool == "notarytool":
    if args[0] == "history": end(out='{"history": []}')
    if args[0] == "log": end(out='{"issues": ["bad thing", "teamId: ABCDE12345"]}')
    count = sum('["notarytool", ["submit"' in l for l in (here / "calls.jsonl").read_text().splitlines())
    status = faults["notary"][count - 1] if "notary" in faults else "Accepted"
    end(out="oops" if status is None else json.dumps({"id": "abc", "status": status}))
elif tool == "stapler":
    path = pathlib.Path(args[-1])
    ticket = path / "Contents/CodeResources" if path.is_dir() else path
    if args[0] == "staple":
        with ticket.open("ab") as f: f.write(b"TICKET")
    elif not ticket.is_file() or not ticket.read_bytes().endswith(b"TICKET"): end(65)
elif tool == "hdiutil":
    if args[0] == "create":
        with tarfile.open(args[-1], "w") as t: t.add(after("-srcfolder"), ".")
    elif args[0] == "attach":
        trusted = {"filter": "fully_trusted"} if hasattr(tarfile, "fully_trusted_filter") else {} # not in the Mac's own Python
        with tarfile.open(args[1]) as t: t.extractall(after("-mountpoint"), **trusted)
    elif args[0] == "detach":
        tries = sum('["hdiutil", ["detach"' in l for l in (here / "calls.jsonl").read_text().splitlines())
        if tries <= faults.get("held", 0) and "-force" not in args: end(16, err="Resource busy\n")
elif tool == "spctl":
    end(faults.get("gatekeeper", 0), err="accepted\nsource=%s\n" % faults.get("source", "Notarized Developer ID"))
'''


class MakeReleaseTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(dir=orbit_work.builds())
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.repo, self.bin, self.out = self.home / "repo", self.home / "bin", self.home / "out"
        (self.repo / "App/Sources").mkdir(parents=True)
        self.bin.mkdir()
        for name in ("LICENSE", "THIRD_PARTY_NOTICES.md", "project.yml", "App/Info.plist", "App/Orbit.entitlements", "App/Sources/CalendarPage.swift"):
            (self.repo / name).write_bytes((release.ROOT / name).read_bytes())
        self.git("init", "-q")
        self.git("add", ".")
        self.git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "one")
        (self.bin / "tool.py").write_text(STAND_IN)
        (self.bin / "signed.json").write_text("{}")
        (self.bin / "calls.jsonl").write_text("")
        self.env = {"HOME": str(self.home), "PATH": "/usr/bin:/bin", "TMPDIR": str(self.home),
                    release.IDENTITY: IDENTITY, release.PROFILE: PROFILE}
        names = ("xcodegen", "xcodebuild", "codesign", "notarytool", "stapler", "hdiutil", "spctl", "security")
        self.tools = {n: [sys.executable, "-I", str(self.bin / "tool.py"), n] for n in names}

    def git(self, *args):
        subprocess.run(["/usr/bin/git", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args],
                       cwd=self.repo, check=True, capture_output=True)

    def make(self, *args, **faults):
        (self.bin / "faults.json").write_text(json.dumps({"packages": STATE, "secret": f"{IDENTITY} {PROFILE}", **faults}))
        printed = io.StringIO()
        with contextlib.redirect_stdout(printed), contextlib.redirect_stderr(printed):
            code = release.main(list(args) or ["--out", str(self.out), "--go"], self.env, self.tools, self.repo)
        for secret in (IDENTITY, PROFILE, "Test Person", "ABCDE12345", str(self.home)):
            self.assertNotIn(secret, printed.getvalue())
        return code, printed.getvalue()

    def calls(self, tool=None):
        calls = [json.loads(line) for line in (self.bin / "calls.jsonl").read_text().splitlines()]
        return [c for c in calls if tool in (None, c[0])]

    def test_nothing_happens_without_go(self):
        code, said = self.make("--out", str(self.out))
        self.assertEqual((code, self.calls(), self.out.exists()), (0, [], False))
        self.assertIn("Nothing was done", said)

    def test_a_whole_release(self):
        code, said = self.make()
        self.assertEqual(code, 0, said)
        self.assertIn("PASS Soltro 0.0.1", said)
        self.assertNotIn("Orbit", said)
        self.assertEqual(sorted(p.name for p in self.out.iterdir()), ["Soltro-0.0.1.dmg", "Soltro-0.0.1.dmg.sha256", "work"])
        dmg = self.out / "Soltro-0.0.1.dmg"
        self.assertTrue(dmg.read_bytes().endswith(b"TICKET"))
        self.assertEqual((self.out / (dmg.name + ".sha256")).read_text(), f"{hashlib.sha256(dmg.read_bytes()).hexdigest()}  {dmg.name}\n")
        subprocess.run(["/usr/bin/shasum", "-a", "256", "-c", dmg.name + ".sha256"], cwd=self.out, check=True, capture_output=True)

        signs = [args for _, args, _ in self.calls("codesign") if "--sign" in args]
        self.assertEqual([Path(a[-1]).name for a in signs], ["agents-helper", "chats-helper", "Orbit.app", "Soltro-0.0.1.dmg"])
        for args in signs:
            self.assertIn("--timestamp", args)
            self.assertEqual(args[args.index("--sign") + 1], IDENTITY)
        for args in signs[:3]:
            self.assertEqual(args[args.index("--options") + 1], "runtime")
        signed = json.loads((self.bin / "signed.json").read_text())
        self.assertEqual([signed[n]["rights"] for n in ("agents-helper", "chats-helper", "Orbit.app")], [{}, {}, {CALENDARS: True}])

        order = [(t, a[0]) for t, a, _ in self.calls() if t in ("notarytool", "stapler", "hdiutil") and a[0] != "history"]
        self.assertEqual(order[:7], [("notarytool", "submit"), ("stapler", "staple"), ("stapler", "validate"), ("hdiutil", "create"),
                                     ("notarytool", "submit"), ("stapler", "staple"), ("stapler", "validate")])
        self.assertEqual(order[-1], ("hdiutil", "detach"))
        self.assertTrue(all(not seen for _, _, seen in self.calls()), "a tool saw the names in its environment")
        self.assertTrue((self.out / "work/image/Orbit.app/Contents/Resources/THIRD_PARTY_NOTICES.md").is_file())

    def test_a_whole_release_with_the_macs_own_python(self):
        """macOS brings Python 3.9 and no newer one."""
        (self.bin / "faults.json").write_text(json.dumps({"packages": STATE}))
        run = ("import json, pathlib, sys; sys.path.insert(0, sys.argv[1]); import make_release as r; "
               "sys.exit(r.main(['--out', sys.argv[2], '--go'], *map(json.loads, sys.argv[3:5]), pathlib.Path(sys.argv[5])))")
        python = "/usr/bin/python3"
        tools = {name: [python, *command[1:]] for name, command in self.tools.items()}
        done = subprocess.run([python, "-B", "-c", run, str(HERE / "release"), str(self.out),
                               json.dumps(self.env), json.dumps(tools), str(self.repo)], capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue((self.out / "Soltro-0.0.1.dmg.sha256").is_file())

    def test_refuses_before_it_makes_anything(self):
        def refused(words):
            code, said = self.make()
            self.assertEqual((code, [c for c in self.calls() if c[1] != ["-checkFirstLaunchStatus"]]), (1, []), said)
            self.assertIn(words, said)

        (self.repo / "new.txt").write_text("x")
        refused("aren't committed")
        (self.repo / "new.txt").unlink()
        licence = (self.repo / "LICENSE").read_bytes()
        (self.repo / "LICENSE").write_text("x")
        refused("aren't committed")
        (self.repo / "LICENSE").write_bytes(licence)
        for name, value, words in ((release.IDENTITY, "Apple Development: Test Person (ABCDE12345)", "Developer ID"),
                                   (release.IDENTITY, "", "Developer ID"), (release.PROFILE, "", "keychain profile")):
            old, self.env[name] = self.env[name], value
            refused(words)
            self.env[name] = old
        for name, old, new, words in (("project.yml", '"0.0.1"', '"next"', "version number"), ("LICENSE", None, None, "LICENSE is missing"),
                                      ("THIRD_PARTY_NOTICES.md", None, None, "THIRD_PARTY_NOTICES.md is missing")):
            file = self.repo / name
            text = file.read_text()
            if old:
                self.assertIn(old, text)
                file.write_text(text.replace(old, new))
            else:
                file.unlink()
            self.git("add", "-A")
            self.git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "two")
            refused(words)
            file.write_text(text)
            self.git("add", "-A")
            self.git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "three")
        self.assertFalse(self.out.exists())
        self.out.mkdir()
        refused("already")
        self.out = self.repo / "out"
        refused("outside the repository")

    def test_what_the_mac_lacks_stops_it_before_it_makes_anything(self):
        def refused(words, **faults):
            with self.subTest(words=words, faults=faults):
                (self.bin / "calls.jsonl").write_text("")
                code, said = self.make(**faults)
                self.assertEqual(code, 1, said)
                self.assertIn(words, said)
                self.assertFalse(self.out.exists())
                self.assertLessEqual({(t, a[0]) for t, a, _ in self.calls()}, {
                    ("xcodebuild", "-checkFirstLaunchStatus"), ("security", "find-identity"), ("notarytool", "history")})

        for tool in ("xcodegen", "security"):
            old, self.tools[tool] = self.tools[tool], ["no-such-program"]
            refused(f"{tool} is missing")
            self.tools[tool] = old
        self.tools["git"] = ["/usr/bin/false"] # as on a Mac without Xcode
        refused("Xcode isn't ready", not_ready=["xcodebuild"])
        del self.tools["git"]
        other = "Developer ID Application: Other Person (ZZZZZ12345)"
        refused("no valid Developer ID", certificates=[])
        refused("no valid Developer ID", certificates=["Apple Development: Test Person (ABCDE12345)", other])
        refused("More than one certificate", certificates=[IDENTITY, IDENTITY])
        refused("notary service can't be reached", not_ready=["notarytool"])
        self.env[release.IDENTITY] = f"{1:040x}"
        refused("no valid Developer ID", certificates=["Apple Development: Test Person (ABCDE12345)", IDENTITY])
        code, said = self.make(certificates=[IDENTITY, IDENTITY])
        self.assertEqual(code, 0, "the SHA-1 tells two of one name apart: " + said)

    def test_no_certificate_name_is_printed(self):
        sha = "ab" * 20
        clean = release.Release({release.IDENTITY: sha, release.PROFILE: PROFILE}).clean
        kinds = ("Developer ID Application", "Developer ID Installer", "Apple Development", "Apple Distribution", "Mac Developer",
                 "iPhone Developer", "iPhone Distribution", "3rd Party Mac Developer Application", "3rd Party Mac Developer Installer")
        for kind in kinds:
            for name in (kind, kind.upper(), kind.lower()):
                said = clean(f'1) "{name}: Pat O\'Test (ABCDE12345)"\nnext line')
                self.assertEqual(said, f'1) "{name}: [hidden]"\nnext line')
        self.assertEqual(clean(f"{sha} {sha.upper()} {PROFILE.upper()}"), "[hidden] [hidden] [hidden]")

    def test_a_fault_stops_it(self):
        no_runtime = {"signature": {"chats-helper": {"runtime": False}}}
        for number, (faults, words) in enumerate([
                (no_runtime, "chats-helper isn't signed with the hardened runtime"),
                ({"signature": {"Orbit.app": {"rights": {CALENDARS: True, "com.apple.security.get-task-allow": True}}}}, "get-task-allow"),
                ({"signature": {"agents-helper": {"rights": {"com.apple.security.get-task-allow": True}}}}, "get-task-allow"),
                ({"signature": {"agents-helper": {"time": False}}}, "agents-helper has no secure timestamp"),
                ({"signature": {"agents-helper": {"team": "ZZZZZ12345"}}}, "one team"),
                ({"signature": {"Orbit.app": {"by": "Apple Development: x"}}}, "Orbit isn't signed with a Developer ID"),
                ({"verify": 1}, "signature isn't valid"),
                ({"extra": ["surprise"]}, "surprise"),
                ({"packages": {"object": {"dependencies": STATE["object"]["dependencies"][:1]}}}, "keyboardshortcuts 3.1.0"),
                ({"fail": "xcodebuild"}, "xcodebuild failed")]):
            with self.subTest(words=words, number=number):
                self.out = self.home / f"out{number}"
                code, said = self.make(**faults)
                self.assertEqual(code, 1)
                self.assertIn(words, said)
                self.assertNotIn("submit", [a[0] for _, a, _ in self.calls("notarytool")], "a bad app went to Apple")
                self.assertEqual([p.name for p in self.out.iterdir()], ["work"])

    def test_no_from_the_notary_stops_it(self):
        for number, (answers, words) in enumerate([(["Invalid"], "Invalid"), (["Accepted", "Invalid"], "Invalid"), ([None], "no answer")]):
            with self.subTest(answers=answers):
                (self.bin / "calls.jsonl").write_text("")
                self.out = self.home / f"out{number}"
                code, said = self.make(notary=answers)
                self.assertEqual(code, 1)
                self.assertIn(words, said)
                self.assertEqual([p.name for p in self.out.iterdir()], ["work"])
                self.assertEqual(sum(a[0] == "staple" for _, a, _ in self.calls("stapler")), len(answers) - 1)
        log = (self.home / "out0/work/notary-app.json").read_text()
        self.assertIn("bad thing", log)
        self.assertNotIn("ABCDE12345", log)

    def test_it_waits_until_the_image_is_let_go(self):
        for number, (held, tries, forced) in enumerate([(0, 1, False), (2, 3, False), (99, 6, True)]):
            with self.subTest(held=held), unittest.mock.patch("time.sleep") as sleep:
                (self.bin / "calls.jsonl").write_text("")
                self.out = self.home / f"out{number}"
                code, said = self.make(held=held)
                self.assertEqual(code, 0, said)
                detached = [args for _, args, _ in self.calls("hdiutil") if args[0] == "detach"]
                self.assertEqual((len(detached), "-force" in detached[-1]), (tries, forced))
                self.assertFalse(any("-force" in args for args in detached[:-1]))
                self.assertEqual(sleep.call_count, tries - 1)

    def test_the_last_check_looks_at_the_download(self):
        code, said = self.make(source="Developer ID")
        self.assertEqual(code, 1)
        self.assertIn("Gatekeeper doesn't accept the app", said)
        self.assertEqual([p.name for p in self.out.iterdir()], ["work"])

        self.out = self.home / "good"
        self.assertEqual(self.make()[0], 0)
        dmg = self.out / "Soltro-0.0.1.dmg"
        self.assertEqual(self.make("--check", str(dmg))[0], 0)
        with dmg.open("ab") as file:
            file.write(b"x")
        code, said = self.make("--check", str(dmg))
        self.assertEqual(code, 1)
        self.assertIn("checksum", said)
        self.assertIn("the disk image has no ticket", said)


if __name__ == "__main__":
    unittest.main()

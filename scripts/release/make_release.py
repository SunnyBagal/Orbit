#!/usr/bin/env python3
"""Make the download: build, sign, notarize, staple, pack and check Soltro.

  scripts/release/make_release.py --out NEW_FOLDER          say what would happen, and do nothing
  scripts/release/make_release.py --out NEW_FOLDER --go     do it
  scripts/release/make_release.py --check Soltro-1.0.dmg     look at a finished download again

From the environment, never from the command line:
  ORBIT_SIGN_IDENTITY    "Developer ID Application: ..." or the certificate's SHA-1
  ORBIT_NOTARY_PROFILE   the keychain profile made with `xcrun notarytool store-credentials`

It builds what is committed, from a copy, so nothing uncommitted can get in. It publishes nothing.
What it prints and logs has no identity, team, profile, email address or home folder in it.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_entitlements as rules  # noqa: E402

IDENTITY, PROFILE = "ORBIT_SIGN_IDENTITY", "ORBIT_NOTARY_PROFILE"
# Everything in the app that runs, with the name it is signed with. The app itself comes last, over the others.
PROGRAMS = {**rules.HELPERS, "Orbit": rules.BUNDLE_ID}
PAPERS = ["LICENSE", "THIRD_PARTY_NOTICES.md"]
VERSION = r"[0-9]+(\.[0-9]+){1,2}"
MACH_O = {bytes.fromhex(m) for m in ("cffaedfe", "cefaedfe", "cafebabe", "cafebabf")}
PLAN = """Nothing was done. With --go, for {version}, this would
  1. refuse unless every change is committed
  2. build a copy of the commit, for Apple silicon
  3. sign it with your Developer ID, a timestamp and the hardened runtime
  4. upload it to Apple's notary service, twice: the app, then the disk image
  5. staple Apple's tickets to both
  6. check the result, and leave it with its checksum in the new folder
Nothing would be published."""


class Stop(Exception):
    """In words for the person."""


class Release:
    def __init__(self, env, tools=None, root=ROOT):
        self.root = root
        self.secrets = [env[k] for k in (IDENTITY, PROFILE) if env.get(k)]
        self.identity, self.profile = env.get(IDENTITY, ""), env.get(PROFILE, "")
        # No build step or tool gets to see the two names, except on the calls that need them.
        self.env = {k: v for k, v in env.items() if k not in (IDENTITY, PROFILE)}
        self.home = env.get("HOME", "")
        self.tools = {
            "git": ["/usr/bin/git"], "tar": ["/usr/bin/tar"], "ditto": ["/usr/bin/ditto"],
            "xcodegen": ["xcodegen"], "xcodebuild": ["/usr/bin/xcodebuild"], "codesign": ["/usr/bin/codesign"],
            "notarytool": ["/usr/bin/xcrun", "notarytool"], "stapler": ["/usr/bin/xcrun", "stapler"],
            "hdiutil": ["/usr/bin/hdiutil"], "spctl": ["/usr/sbin/spctl"],
            "security": ["/usr/bin/security"], **(tools or {})}

    # Tools

    def clean(self, text):
        for secret in self.secrets:
            text = re.sub(re.escape(secret), "[hidden]", text, flags=re.I)
        if self.home:
            text = text.replace(self.home, "~")
        # Every kind of certificate: "Apple Development: ...", "Developer ID Installer: ..." and so on.
        text = re.sub(r'\b((?:Developer ID|Apple|Mac|iPhone)(?: Developer)?(?: (?:Application|Installer|Development|Distribution))?: )[^\n"]*',
                      r"\1[hidden]", text, flags=re.I)
        text = re.sub(r"(TeamIdentifier=|teamId\W+)\w+", r"\1[hidden]", text)
        text = re.sub(r"\([A-Z0-9]{10}\)", "([hidden])", text)
        return re.sub(r"[\w.+-]+@[\w-]+\.[\w.-]+", "[hidden]", text)

    def run(self, tool, *args, cwd=None, ok=False):
        """The finished call. Stops when it fails, unless `ok`."""
        done = subprocess.run([*self.tools[tool], *map(str, args)], cwd=cwd, env=self.env,
                              stdin=subprocess.DEVNULL, capture_output=True)
        if done.returncode and not ok:
            said = self.clean((done.stderr + done.stdout).decode(errors="replace")).strip().splitlines()[-15:]
            raise Stop("\n".join([f"{tool} failed.", *said]))
        return done

    def say(self, text):
        print(self.clean(text), flush=True)

    # Steps

    def ready(self, out):
        """Everything that can be refused is refused here, before anything is made."""
        if not (self.identity.startswith("Developer ID Application: ") or re.fullmatch(r"[0-9A-Fa-f]{40}", self.identity)):
            raise Stop(f"Set {IDENTITY} to a Developer ID Application certificate. No other kind works for a download.")
        if not self.profile:
            raise Stop(f"Set {PROFILE} to the name of your notarytool keychain profile.")
        if out.exists():
            raise Stop("The output folder is there already. Give a new one.")
        if self.root == out or self.root in out.parents:
            raise Stop("Put the output folder outside the repository.")
        if not out.parent.is_dir():
            raise Stop("The folder to put the output folder in doesn't exist.")
        # What a new Mac may lack. Xcode comes before git, which needs it or the Command Line Tools.
        for tool, command in self.tools.items():
            if not shutil.which(command[0], path=self.env.get("PATH")):
                raise Stop(f"{tool} is missing. scripts/release/README.md names what you need.")
        if self.run("xcodebuild", "-checkFirstLaunchStatus", ok=True).returncode:
            raise Stop("Xcode isn't ready. Install all of Xcode, not only the Command Line Tools, and open it once.")
        if self.run("git", "status", "--porcelain", "--untracked-files=normal", cwd=self.root).stdout.strip():
            raise Stop("There are changes that aren't committed. Commit them, or use a fresh checkout.")
        for paper in PAPERS:
            if not (self.root / paper).is_file():
                raise Stop(f"{paper} is missing.")
        # XcodeGen writes the app's Info.plist from this file.
        version = re.search(r'^ +CFBundleShortVersionString: "?([^"\s]*)', (self.root / "project.yml").read_text(), re.M)
        if not version or not re.fullmatch(VERSION, version[1]):
            raise Stop("project.yml has no usable version number.")
        self.certificate()
        # This signs in to Apple and sends nothing.
        done = self.run("notarytool", "history", "--keychain-profile", self.profile, "--output-format", "json", ok=True)
        if done.returncode:
            raise Stop(f"Apple's notary service can't be reached with the profile in {PROFILE}.\n"
                       + self.clean((done.stderr + done.stdout).decode(errors="replace")).strip()[-800:])

    def certificate(self):
        """codesign takes a part of the name too, but only if one certificate fits."""
        listed = self.run("security", "find-identity", "-v", "-p", "codesigning").stdout.decode(errors="replace")
        fits = {sha for sha, name in re.findall(r'^ *\d+\) ([0-9A-F]{40}) "(Developer ID Application: .*)"', listed, re.M)
                if self.identity.upper() == sha or self.identity in name}
        if not fits:
            raise Stop(f"The keychain has no valid Developer ID Application certificate that fits {IDENTITY}, with its private key.")
        if len(fits) > 1:
            raise Stop(f"More than one certificate fits {IDENTITY}. Set it to the SHA-1 of the right one.")

    def build(self, work):
        commit = self.run("git", "rev-parse", "HEAD", cwd=self.root).stdout.decode().strip()
        source, archive = work / "source", work / "source.tar"
        source.mkdir()
        self.run("git", "archive", "--format=tar", "-o", archive, commit, cwd=self.root)
        self.run("tar", "-xf", archive, "-C", source)
        for paper in PAPERS:
            if not (source / paper).is_file():
                raise Stop(f"{paper} is missing from the commit.")
        self.run("xcodegen", "generate", cwd=source)
        self.run("xcodebuild", "-project", "Orbit.xcodeproj", "-scheme", "Orbit", "-configuration", "Release",
                 "-destination", "generic/platform=macOS", "-derivedDataPath", work / "build",
                 "ARCHS=arm64", "ONLY_ACTIVE_ARCH=NO", "CODE_SIGNING_ALLOWED=NO", "build", cwd=source)
        self.match_notices(source, work / "build/SourcePackages/workspace-state.json")
        app = work / "Orbit.app"
        self.run("ditto", work / "build/Build/Products/Release/Orbit.app", app)
        for paper in PAPERS:
            shutil.copyfile(source / paper, app / "Contents/Resources" / paper)
        return commit, source, app

    @staticmethod
    def match_notices(source, state):
        """A build can pick up a package, or a version, that the notices don't name."""
        notices = (source / "THIRD_PARTY_NOTICES.md").read_text()
        named = {(name.lower(), version) for name, version in re.findall(r"^\| \[([^\]]+)\]\([^)]*\) \| ([^ |]+) \|", notices, re.M)}
        built = {(d["packageRef"]["identity"].lower(), d["state"]["checkoutState"].get("version"))
                 for d in json.loads(state.read_text())["object"]["dependencies"] if d["state"]["name"] == "sourceControlCheckout"}
        if built != named:
            odd = ", ".join(f"{n} {v}" for n, v in sorted(built ^ named, key=str))
            raise Stop("THIRD_PARTY_NOTICES.md doesn't match what was built: " + odd)

    def sign(self, source, app):
        self.only_known_programs(app)
        base = ["--force", "--timestamp", "--options", "runtime", "--sign", self.identity]
        for name, identifier in PROGRAMS.items():
            if name != "Orbit":
                self.run("codesign", *base, "--identifier", identifier, app / "Contents/MacOS" / name)
        self.run("codesign", *base, "--entitlements", source / rules.ENTITLEMENTS, app)

    @staticmethod
    def only_known_programs(app):
        def is_program(path):
            if path.is_symlink() or not path.is_file():
                return False
            with path.open("rb") as file:
                return file.read(4) in MACH_O
        found = {str(p.relative_to(app)) for p in app.rglob("*") if is_program(p)}
        if found != {"Contents/MacOS/" + name for name in PROGRAMS}:
            raise Stop("The app doesn't hold the programs this script knows how to sign: " + ", ".join(sorted(found)))

    def notarize(self, file, log):
        done = self.run("notarytool", "submit", file, "--keychain-profile", self.profile,
                        "--wait", "--timeout", "1h", "--output-format", "json", ok=True)
        try:
            answer = json.loads(done.stdout)
        except ValueError:
            answer = {}
        if done.returncode == 0 and answer.get("status") == "Accepted":
            return
        # Its log names each problem.
        if answer.get("id"):
            why = self.run("notarytool", "log", answer["id"], "--keychain-profile", self.profile, ok=True)
            log.write_text(self.clean(why.stdout.decode(errors="replace")))
            raise Stop(f"Apple's notary service didn't accept {file.name}: {answer.get('status')}. The reasons are in {log.name}.")
        raise Stop("Apple's notary service gave no answer.\n" + self.clean((done.stderr + done.stdout).decode(errors="replace"))[-800:])

    def staple(self, path):
        self.run("stapler", "staple", path)
        self.run("stapler", "validate", path)

    def pack(self, app, dmg, work):
        folder = work / "image"
        folder.mkdir()
        self.run("ditto", app, folder / "Orbit.app")
        (folder / "Applications").symlink_to("/Applications")
        for paper in PAPERS:
            shutil.copyfile(app / "Contents/Resources" / paper, folder / paper)
        self.run("hdiutil", "create", "-volname", "Soltro", "-srcfolder", folder, "-format", "UDZO", dmg)
        self.run("codesign", "--force", "--timestamp", "--sign", self.identity, dmg)

    # Checks

    def signature_problems(self, app):
        """The same for all programs: Developer ID, timestamp, hardened runtime, one team, no more rights than needed."""
        problems, teams = [], set()
        if self.run("codesign", "--verify", "--strict", "--deep", app, ok=True).returncode:
            problems.append("the app's signature isn't valid")
        for name, identifier in PROGRAMS.items():
            path = app if name == "Orbit" else app / "Contents/MacOS" / name
            details = self.run("codesign", "-dvv", path, ok=True).stderr.decode(errors="replace")
            raw = self.run("codesign", "-d", "--entitlements", "-", "--xml", path, ok=True).stdout
            found = plistlib.loads(raw) if raw.strip() else {}
            if not re.search(r"^Authority=Developer ID Application", details, re.M):
                problems.append(f"{name} isn't signed with a Developer ID")
            if not re.search(r"^Timestamp=", details, re.M):
                problems.append(f"{name} has no secure timestamp")
            if not re.search(r"^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*\bruntime\b", details, re.M):
                problems.append(f"{name} isn't signed with the hardened runtime")
            if f"Identifier={identifier}" not in details.splitlines():
                problems.append(f"{name} is signed with another name")
            teams.add(tuple(re.findall(r"^TeamIdentifier=(\w+)$", details, re.M)))
            problems += rules.entitlement_problems(found, rules.needed(self.root) if name == "Orbit" else [], name)
        if len(teams) != 1 or not all(teams):
            problems.append("the programs aren't all signed by one team, so the helpers couldn't talk to the app")
        return problems

    def check(self, dmg, work):
        """What a stranger's Mac will look at. Reads only."""
        problems = []
        sums = dmg.with_name(dmg.name + ".sha256")
        if not sums.is_file() or sums.read_text() != checksum(dmg):
            problems.append("the checksum file doesn't match the disk image")
        for tool, args, trouble in (
                ("hdiutil", ["verify", dmg], "the disk image is damaged"),
                ("codesign", ["--verify", "--strict", dmg], "the disk image's signature isn't valid"),
                ("stapler", ["validate", dmg], "the disk image has no ticket")):
            if self.run(tool, *args, ok=True).returncode:
                problems.append(trouble)
        self.gatekeeper(["--type", "open", "--context", "context:primary-signature"], dmg, "the disk image", problems)
        mount = work / "mounted"
        mount.mkdir()
        self.run("hdiutil", "attach", dmg, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount)
        try:
            app = mount / "Orbit.app"
            if not app.is_dir():
                return problems + ["there is no Orbit.app in the disk image"]
            problems += self.signature_problems(app)
            if self.run("stapler", "validate", app, ok=True).returncode:
                problems.append("the app has no ticket")
            self.gatekeeper(["--type", "execute"], app, "the app", problems)
            problems += [f"the app has no {p}" for p in PAPERS if not (app / "Contents/Resources" / p).is_file()]
        finally:
            self.let_go(mount)
        return problems

    def let_go(self, mount):
        """Spotlight or another program can hold a new disk for a moment."""
        for _ in range(5):
            if not self.run("hdiutil", "detach", mount, ok=True).returncode:
                return
            time.sleep(2)
        self.run("hdiutil", "detach", mount, "-force") # it's read-only, so nothing can be lost

    def gatekeeper(self, how, path, name, problems):
        done = self.run("spctl", "--assess", *how, "--verbose=2", path, ok=True)
        if done.returncode or b"source=Notarized Developer ID" not in done.stderr + done.stdout:
            problems.append(f"Gatekeeper doesn't accept {name} as notarized")

    # All of it

    def make(self, out):
        self.ready(out)
        out.mkdir(mode=0o700)
        work = out / "work"
        work.mkdir()
        self.say("Building. This takes a few minutes.")
        commit, source, app = self.build(work)
        version = plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
        if not re.fullmatch(VERSION, version):
            raise Stop("The app has no usable version number.")
        self.say(f"Signing Soltro {version}, commit {commit[:10]}.")
        self.sign(source, app)
        self.stop_on(self.signature_problems(app)) # before anything goes to Apple
        self.say("Waiting for Apple's notary service: the app.")
        self.run("ditto", "-c", "-k", "--keepParent", app, work / "Orbit.zip")
        self.notarize(work / "Orbit.zip", work / "notary-app.json")
        self.staple(app)
        dmg = work / f"Soltro-{version}.dmg"
        self.pack(app, dmg, work)
        self.say("Waiting for Apple's notary service: the disk image.")
        self.notarize(dmg, work / "notary-image.json")
        self.staple(dmg)
        sums = dmg.with_name(dmg.name + ".sha256") # last: stapling changes the file
        sums.write_text(checksum(dmg))
        self.say("Checking the result.")
        self.stop_on(self.check(dmg, work))
        # Only a download that passed leaves the work folder.
        for file in (dmg, sums):
            file.rename(out / file.name)
        self.say(f"PASS Soltro {version}, commit {commit}\n{sums.name}: {(out / sums.name).read_text().split()[0]}\n"
                 f"Publish only {dmg.name} and {sums.name}. The work folder isn't for others.")

    def stop_on(self, problems):
        if problems:
            raise Stop("\n".join("FAIL " + p for p in problems))


def checksum(file):
    """As `shasum -a 256 -c` reads it."""
    found = hashlib.sha256() # hashlib.file_digest is newer than the Mac's own Python
    with file.open("rb") as data:
        while part := data.read(1 << 20):
            found.update(part)
    return f"{found.hexdigest()}  {file.name}\n"


def main(args, env, tools=None, root=ROOT):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    what = parser.add_mutually_exclusive_group(required=True)
    what.add_argument("--out", type=Path, metavar="NEW_FOLDER")
    what.add_argument("--check", type=Path, metavar="DMG")
    parser.add_argument("--go", action="store_true", help="without it nothing is done")
    options = parser.parse_args(args)
    release = Release(env, tools, root)
    try:
        if options.check:
            import tempfile
            with tempfile.TemporaryDirectory(prefix="orbit-check-") as work:
                release.stop_on(release.check(options.check.resolve(), Path(work)))
            release.say("PASS the download is signed, notarized and stapled")
        elif options.go:
            release.make(options.out.parent.resolve() / options.out.name)
        else:
            version = plistlib.loads((root / "App/Info.plist").read_bytes())["CFBundleShortVersionString"]
            print(PLAN.format(version=version))
    except Stop as stop:
        print(release.clean(str(stop)), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], dict(os.environ)))

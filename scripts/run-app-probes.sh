#!/bin/bash
""":"
exec /usr/bin/python3 -B "$0" "$@"
":"""
"""Run the Orbit AppKit probes with a mandatory linked guard. No fallback to bare execution."""
import ctypes, errno, struct
import uuid, pwd, argparse, concurrent.futures, fcntl, hashlib, json, os, re, resource, secrets
import shutil, signal, subprocess as sp, sys, time
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
USER = Path(pwd.getpwuid(os.getuid()).pw_dir).resolve()
BASE = USER / "Projects/orbit-work/builds"
SOURCE = TOOLS / "codex/orbit-probe-offscreen-v2.m"
SOURCE_HASH = "364b8a3112aef2428fceba02da7203a177f0437d208db03121bb2ac53786880e"
MUTE = TOOLS / "codex/orbit-probe-mute.m"
MUTE_HASH = "b1183ee480eef1c78049bc3af8b19d7127c9ab82f31e29a90cc498d3e5178161"
SOUND_FRAMEWORKS = ["-framework","AppKit","-framework","AudioToolbox","-framework","ApplicationServices","-framework","AVFAudio"]
PROFILE = r'''(version 1)
(allow default)
(deny file-write* (require-not (require-any (subpath (param "RUN")) (literal "/dev/null") (literal "/dev/tty"))))
(deny file-read* (subpath "/Applications/Orbit.app")
 (subpath (param "INSTALLED"))
 (subpath (param "DATA"))
 (subpath (param "PREFS"))
 (subpath (param "CONTAINER")))
(deny user-preference-write (require-not (require-any (preference-domain-regex #"^PREFPREFIX/[^/]+$") (preference-domain-regex #"NATIVEPATTERN"))))
(deny user-preference-read user-preference-write (preference-domain "com.sunnybagal.orbit"))
(deny process-exec (require-not (require-any (literal (param "EXE")) (literal "/usr/bin/env") (literal "/usr/bin/defaults"))))
(deny network-outbound (remote ip "*:*"))
(deny appleevent-send lsopen)
(deny mach-lookup (global-name-regex #"^com[.]apple[.](audio[.]|speech[.](speechsynthesis|synthesis)|audiohald|coreaudiod|soundboardservices[.])"))
(deny mach-lookup (global-name "com.apple.launchservices.open")
                  (global-name "com.apple.Finder") (global-name "com.apple.systemevents"))
'''
# Only these independent synthetic probes can share a batch. Timing and audit runs are exclusive.
PARALLEL = {"SettingsSegmentedKeyboardAppProbe","DirectPasteSettingsAppProbe"}
LIBNAME = "orbit-probe-offscreen.dylib"

def require(ok, message):
    if not ok:
        raise RuntimeError(message)

def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def verify(path, digest):
    require(path.is_file() and not path.is_symlink() and sha(path)==digest, "missing or changed guard: "+path.name)

def put(path, text):
    require(not path.is_symlink(), "redirected output")
    if not path.exists() or path.read_text()!=text:
        path.write_text(text)

def environment(directory):
    home, tmp = directory/"home", directory/"tmp"
    for folder in (home, tmp, home/"Library/Preferences", home/"suites"):
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    return dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin",LANG="en_US.UTF-8",HOME=str(home),
                CFFIXED_USER_HOME=str(home),TMPDIR=str(tmp)+"/",TMP=str(tmp),TEMP=str(tmp),
                CLANG_MODULE_CACHE_PATH=str(directory/"clang"),SWIFTPM_MODULECACHE_OVERRIDE=str(directory/"swift"),
                SWIFT_BACKTRACE="enable=no",GIT_TERMINAL_PROMPT="0")

def compile_step(cmd, label):
    log = run/(label+".log")
    with log.open("wb") as output:
        p=sp.run(cmd,cwd=work,env=environment(work),stdout=output,stderr=sp.STDOUT)
    require(p.returncode==0, label+" failed; inspect "+str(log))

def prepare_guard():
    verify(SOURCE,SOURCE_HASH)
    verify(MUTE,MUTE_HASH)
    # Build only from the pinned source. Never accept an old binary and a mutable checksum sidecar.
    lib=work/LIBNAME
    require(not lib.is_symlink(),"invalid guard destination")
    compile_step(["clang","-mmacosx-version-min=15.0","-fblocks","-dynamiclib",*SOUND_FRAMEWORKS,str(SOURCE),"-o",str(lib)],"guard-build")
    verify(SOURCE,SOURCE_HASH)
    verify(MUTE,MUTE_HASH)
    return lib,sha(lib)

def build(root, probes, lib):
    # One host, one process per probe. Children invoking their own executable inherit the same selection.
    pkg=work/"package"
    src=pkg/"Sources"
    src.mkdir(parents=True,exist_ok=True)
    names=[]
    def copy_source(f,strip=False):
        text=f.read_text()
        if strip:
            text,n=re.subn(r"(?m)^@main\b[ \t]*","",text)
            require(n==1, "unexpected @main count: "+f.name)
        # Keep free helpers file-local as in the old one-module-per-probe build.
        if f.parent.name=="Tests":
            text=re.sub(r"(?m)^func ", "private func ", text)
            # Only these files need to mark a final _exit which bypasses the host return.
            if f.stem in {"LibraryUndoDeleteAppProbe","DeletedRowAppProbe",
                          "DeletePathsAppProbe","QuitRepairedClearNoticeAppProbe"}:
                text+='\n@_silgen_name("orbit_guard_complete") private func orbitProbeFinished()\n'
        require(f.name not in names,"duplicate source "+f.name)
        put(src/f.name,text)
        names.append(f.name)
    for f in sorted((root/"App/Sources").glob("*.swift")):
        copy_source(f,f.name=="OrbitApp.swift")
    if {"StudyLibraryAppProbe","ClipActionsAppProbe"}.intersection(probes):
        copy_source(root/"App/Tests/ProbeArchive.swift")
    cases=[]
    for name in probes:
        f=root/"App/Tests"/(name+".swift")
        copy_source(f,True)
        match=re.search(r"static func main\(\)\s*(async)?\s*(throws)?\s*\{",f.read_text())
        require(match is not None,"unsupported probe entry: "+name)
        call=("try " if match[2] else "")+("await " if match[1] else "")+name+".main()"
        if match[1]: call="runAsync { "+call+" }"
        cases.append('    case "'+name+'": '+call)
    put(src/"ProbeEntry.swift",'''import AppKit
#if !ORBIT_GUARDED_PROBE
#error("The probe host must disable live trackpad taps")
#endif
@_silgen_name("orbit_requested_window_level")
private func readRequestedLevel(_ window: UnsafeRawPointer) -> Int

@MainActor func orbitRequestedLevel(_ window: NSWindow) -> NSWindow.Level? {
  let raw = readRequestedLevel(UnsafeRawPointer(Unmanaged.passUnretained(window).toOpaque()))
  return raw == Int.min ? nil : NSWindow.Level(rawValue: raw)
}
@_silgen_name("orbit_requested_alpha") private func readAlpha(_ window: UnsafeRawPointer) -> Double
@_silgen_name("orbit_requested_flags") private func readFlags(_ window: UnsafeRawPointer) -> Int32
@_silgen_name("orbit_presentation_requests") func orbitPresentationRequests() -> UInt32
@_silgen_name("orbit_activation_requests") func orbitActivationRequests() -> UInt32
@MainActor func orbitWindowRequest(_ window: NSWindow) ->
    (alpha: Double, ignoresMouse: Bool, shadow: Bool, key: Bool, main: Bool) {
  let raw = UnsafeRawPointer(Unmanaged.passUnretained(window).toOpaque())
  let flags = readFlags(raw)
  return (readAlpha(raw), flags & 1 != 0, flags & 2 != 0, flags & 4 != 0, flags & 8 != 0)
}
@_silgen_name("orbit_muted_beep_count") func orbitMutedBeepCount() -> UInt32
@_silgen_name("orbit_muted_sound_count") func orbitMutedSoundCount() -> UInt32
@_silgen_name("orbit_guard_ready") private func guardReady() -> Int32
func requireOrbitGuard() throws {
  guard let path = ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"],
        !path.contains(":"), path.hasSuffix("/orbit-probe-offscreen.dylib"),
        guardReady() == 1 else { throw CocoaError(.userCancelled) }
}
@_silgen_name("orbit_guard_enter") private func enterGuard()
@_silgen_name("orbit_guard_complete") private func completeHost()
@main enum ProbeEntry {
  /// AppKit stops the main run loop when it posts an event to itself. An async main would return there, and Swift
  /// would exit with zero in the middle of the probe. So the loop starts again until the probe itself has ended.
  @MainActor static func runAsync(_ probe: @escaping @MainActor () async throws -> Void) -> Never {
    let whole: @MainActor () async -> Void = {
      try! await probe()
      completeHost()
      exit(0)
    }
    // As in an async main, everything before the first await runs right here and not from the main queue.
    if #available(macOS 26, *) { Task.immediate { await whole() } } else { Task { await whole() } }
    while true { CFRunLoopRun() }
  }
  @MainActor static func main() throws {
    enterGuard()
    switch ProcessInfo.processInfo.environment["ORBIT_CURRENT_PROBE"] {
'''+"\n".join(cases)+'''
    default: exit(125)
    }
    completeHost()
  }
}
''')
    names.append("ProbeEntry.swift")
    pin=re.search(r"(?m)^  KeyboardShortcuts:\s*\n(?:    .*\n)*?    exactVersion:\s*\"?([0-9.]+)",(root/"project.yml").read_text())
    require(pin is not None, "missing KeyboardShortcuts pin")
    clip=root/"Packages/ClipCore"
    put(pkg/"Package.swift",'''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name:"OrbitProbeHost",platforms:[.macOS(.v15)],dependencies:[
  .package(name:"ClipCore",path:%s),
  .package(url:"https://github.com/sindresorhus/KeyboardShortcuts.git",exact:"%s")
],targets:[.executableTarget(name:"OrbitProbeHost",dependencies:[
  .product(name:"ClipCore",package:"ClipCore"),.product(name:"ClipCoreTestSupport",package:"ClipCore"),
  .product(name:"KeyboardShortcuts",package:"KeyboardShortcuts")
],path:"Sources",sources:%s,swiftSettings:[.define("ORBIT_GUARDED_PROBE")],
    linkerSettings:[.unsafeFlags(["-Xlinker",%s])])])
'''%(json.dumps(str(clip)),pin[1],json.dumps(names),json.dumps(str(lib))))
    # Seed from local read-only SwiftPM mirrors and require the exact locked versions.
    repos=USER/"Library/Caches/org.swift.swiftpm/repositories"
    cache=work/"cache"
    (cache/"repositories").mkdir(parents=True,exist_ok=True)
    pins=json.loads((clip/"Package.resolved").read_text())["pins"]
    for prefix in ("GRDB.swift","KeyboardShortcuts"):
        mirrors=list(repos.glob(prefix+"-*"))
        require(len(mirrors)==1,"need one cached SwiftPM mirror for "+prefix)
        dest=cache/"repositories"/mirrors[0].name
        if not dest.exists():
            shutil.copytree(mirrors[0],dest,symlinks=True)
        if prefix=="KeyboardShortcuts":
            rev=sp.check_output(["git","--git-dir="+str(dest),"rev-parse","--verify",pin[1]+"^{commit}"],
                                env=environment(work),cwd=work,text=True).strip()
            pins.append(dict(identity="keyboardshortcuts",kind="remoteSourceControl",
                  location="https://github.com/sindresorhus/KeyboardShortcuts.git",state=dict(revision=rev,version=pin[1])))
    put(pkg/"Package.resolved",json.dumps(dict(pins=pins,version=2)))
    cmd=["swift","build","--package-path",str(pkg),"--scratch-path",str(work/"build"),
         "--cache-path",str(cache),"--disable-automatic-resolution","--jobs","4","-c","debug"]
    compile_step(cmd,"build")
    exe=(work/"build/debug/OrbitProbeHost").resolve(strict=True)
    require(str(lib) in sp.check_output(["otool","-L",exe],text=True,env=environment(work)),"guard not linked")
    return exe

def audit_evidence(text):
    # A successful exit alone cannot distinguish an incomplete audit or a silent child.
    summaries=re.findall(r"^SUMMARY total=(\d+) passed=(\d+) failed=0$",text,re.M)
    rows=[line for line in text.splitlines() if line.startswith("RESULT | ")]
    tags=[line.split(" | ",4) for line in rows]
    if any(len(row)!=5 or not row[1] or not row[2] or row[3]!="PASS" for row in tags):
        return False
    if len({(row[1],row[2]) for row in tags})!=len(rows):
        return False
    designs=[row[4] for row in tags if row[1]=="Designs14x"]
    expected={design+"-"+appearance for design in ("Classic","Graphite","Paper","Slate","Harbor","Frosted","macOS")
              for appearance in ("dark","light")}
    if len(designs)!=1:
        return False
    counts=designs[0].split()
    if (len(counts)!=14 or any(not re.fullmatch(r"[A-Za-z]+-(dark|light)=[1-9][0-9]*",item) for item in counts)
        or {item.split("=")[0] for item in counts}!=expected):
        return False
    if (len(summaries)!=1 or summaries[0]!=(str(len(rows)),str(len(rows))) or len(rows)<149
        or any(" | PASS | " not in line for line in rows)
        or sum(line.startswith("RESULT | ShortcutRecording | ") for line in rows)<6):
        return False
    return True

# Independent of the Swift launch loops: a repeated child cannot replace a missing one.
def pairs(cases,stages):
    return [(case,stage) for case in cases.split() for stage in stages.split()]

EXPECTED={
    "DeletePathsAppProbe": (
        pairs("panel chord library","delete reopen") +
        pairs("burst busy-main slow-copy-delete-wait","delete") +
        pairs("flagged-launch","seed launch again") + pairs("unflagged-launch","seed launch") +
        pairs("pending-quit pending-clear-quit pending-quit-locked idle-panel-delete-quit "
              "library-delete-pause-quit second-delete-queued-quit notice-none","quit launch") +
        pairs("queued-panel-delete-quit queued-panel-delete-clear-quit slow-copy-delete-quit "
              "library-delete-quit","quit verify") +
        pairs("slow-copy-delete-quit slow-copy-delete-wait","source") +
        pairs("launch-rewrite-quit","seed quit launch") +
        pairs("launch-rewrite-delete-quit","seed quit verify") +
        pairs("notice-final-precommit notice-menu-precommit","quit launch again") +
        pairs("ordinary-error","menu")),
    "DeletedRowAppProbe": pairs("component-text component-image component-failed component-image-failed "
                                "component-hover library chord context panel-failed","run"),
    "QuitFailureNoticeAppProbe": pairs("final-failure pending-failure pending-off success rebuild","quit launch again"),
    "QuitRepairedClearNoticeAppProbe": pairs("repaired pending still-pending transaction sweep both menu single mixed",
                                             "quit launch again"),
    "AccessibilityAuditAppProbe": (
        pairs("selfTestSilent selfTestWrongLine selfTestGood textLastRow libraryLastRowNative libraryLastRowDirect "
              "offMainText offMainImage offMainTilePress offMainTileChildren offMainLibrary offMainLibraryFrame","run") +
        [("viewMethod:"+method,"run") for method in (
            "tile isAccessibilityElement","tile accessibilityRole","tile isAccessibilitySelected","tile accessibilityLabel",
            "previewImage isAccessibilityElement","previewImage accessibilityRole","historyCell accessibilityChildren",
            "settingsPill accessibilityValue")]),
}
CHILD_COUNTS={name:len(expected) for name,expected in EXPECTED.items()}
CHILD_COUNTS.update(GuardTest=6,PanelBackgroundAppProbe=0,
                    AgentClosedNotchAppProbe=1,AgentDashboardAppProbe=0,AgentDashboardHostAppProbe=0,AgentDiscoveryAppProbe=0,AgentNotchAppProbe=0,
                    CalendarAccessAppProbe=0,CheckedMenuFeedbackAppProbe=0,ClassicLibraryAppProbe=0,
                    ClipActionsAppProbe=0,DocumentIconAppProbe=0,LibraryActionPathsAppProbe=0,
                    NotchShellAppProbe=0,StudyLibraryAppProbe=0,WorkspaceAppProbe=0,
                    WorkspaceNavigationAppProbe=0,WorkspaceRecordAppProbe=0)

def stage_evidence(name,text):
    expected=EXPECTED[name]
    label="ISOLATED" if name=="AccessibilityAuditAppProbe" else "PASS"
    actual=[]
    for line in text.splitlines():
        if line.startswith(label+" case="):
            match=re.fullmatch(label+r" case=(.+?) stage=(\S+)(?: .*)?",line)
        elif name=="DeletePathsAppProbe" and line.startswith("ok "):
            match=re.fullmatch(r"ok (\S+) (\S+)(?: .*)?",line)
        else:
            continue
        if not match:
            return False
        actual.append(match.groups())
    return len(set(expected))==len(expected) and sorted(actual)==sorted(expected)

def child_error(directory,name,token,parent):
    # Reconcile launches (including grandchildren) with independent per-PID
    # evidence. A missing log must never shrink the set we check.
    records=(directory/"processes.log").read_text().splitlines()
    launched={int(line.split()[2]) for line in records if line.startswith("P "+token+" ")}
    home=directory/"home"
    children=set()
    audit=name=="AccessibilityAuditAppProbe"
    for f in home.glob("sound-*.log"):
        if f.is_symlink() or not f.is_file() or not re.fullmatch(r"sound-[1-9][0-9]*\.log",f.name):
            return "invalid guard sidecar"
        pid=int(f.stem[6:])
        if pid==parent: continue
        children.add(pid)
        proof=[line for line in f.read_text().splitlines()
               if line.startswith(("ORBIT-MUTE ready","ORBIT-ENTER","ORBIT-COMPLETE"))]
        expected=["ORBIT-MUTE ready pid=%d"%pid, "ORBIT-ENTER %s %d isolated=%d"%(token,pid,audit)]
        if not audit:  # Isolated audit children use the parent's checked result lines.
            expected.append("ORBIT-COMPLETE %s %d"%(token,pid))
        if proof!=expected:
            return "guarded child stopped before its end or invalid completion: %d"%pid
    if name=="PanelBackgroundAppProbe":
        # The sole system utility is outside the guard. Its parent checks both
        # normal termination and the live change to the private suite.
        defaults=re.findall(r"^ORBIT-DEFAULTS ([1-9][0-9]*)$",
                            (home/("sound-%d.log"%parent)).read_text(),re.M)
        if len(defaults)!=1 or launched-{parent}!=set(map(int,defaults)):
            return "missing external defaults proof"
    elif launched!=children|{parent}:
        return "missing or unregistered guard evidence"
    if name in CHILD_COUNTS and len(children)!=CHILD_COUNTS[name]:
        return "unexpected guarded child count"
    return None

# Match only recognized test domains with a fresh UUID. Python, the Objective-C
# guard and the sandbox use the same grammar. Fixed names never use this path.
PREF_DIR=USER/"Library/Preferences"
# ClipCore's BenchSeedTests leave these behind, and core tests may run beside a probe run.
# They are not compared, and no probe may own one: a probe that opens such a suite fails.
CORE_TEST_SUITE="orbit-bench-pause-"
SUITE_PATTERN=(r"^(orbit-[a-z0-9-]+-|orbit[.]probe[.](ordering|quit-order)[.]|"
               r"orbit[.]sealed-poll-(big|probe)[.]|history-unavailable-|missing-file-|"
               r"save-failure-|sidebar-hover-probe-|theme-layout-probe-|accessibility-welcome-)"
               + "-".join("[0-9A-Fa-f]"*n for n in (8,4,4,4,12)) + "$")

def snapshot():
    require(PREF_DIR.resolve()==PREF_DIR and PREF_DIR.is_dir(),"unexpected preferences directory")
    return {n.lower() for n in os.listdir(PREF_DIR)
            if n.lower().endswith(".plist") and not n.lower().startswith(CORE_TEST_SUITE) and re.fullmatch(SUITE_PATTERN,n[:-6].lower())}

def owned(name,before):
    return bool(re.fullmatch(SUITE_PATTERN,name)) and not name.lower().startswith(CORE_TEST_SUITE) and name.lower()+".plist" not in before

def retain_empty_receipt(path,directory):
    # cfprefsd may persist an empty dictionary after a successful domain delete.
    # Only move a byte-for-byte empty, newly claimed regular file into evidence.
    import stat, plistlib
    empty=plistlib.dumps({},fmt=plistlib.FMT_BINARY)
    if not os.path.lexists(path): return
    st=path.lstat()
    require(stat.S_ISREG(st.st_mode) and st.st_uid==os.getuid() and st.st_nlink==1
            and st.st_size==len(empty),"unexpected preferences residue")
    with os.fdopen(os.open(path,os.O_RDONLY|os.O_NOFOLLOW),"rb") as f:
        require(os.path.samestat(os.fstat(f.fileno()),st) and f.read()==empty,
                "refusing to move nonempty domain")
        dest=directory/("empty-"+path.name)
        require(not os.path.lexists(dest) and os.path.samestat(path.lstat(),st),
                "preference path changed during cleanup")
        path.rename(dest)
        require(os.path.samestat(dest.lstat(),st),"receipt identity changed")

def live_identity(pid):
    # Darwin PROC_PIDTBSDINFO, from sys/proc_info.h. Do not infer ownership from
    # the process name, process group or PID alone.
    layout=struct.Struct("=12I48s6I2Q")
    buf=ctypes.create_string_buffer(layout.size)
    lib=ctypes.CDLL("/usr/lib/libproc.dylib",use_errno=True)
    ctypes.set_errno(0)
    size=lib.proc_pidinfo(pid,3,0,buf,layout.size)
    if size<=0 and ctypes.get_errno() in (errno.ESRCH,errno.ENOENT):
        return None
    if size<=0:
        try: os.kill(pid,0)
        except ProcessLookupError: return None
        except PermissionError as exc:
            raise RuntimeError("PID %d is inaccessible, possibly reused; refusing cleanup"%pid) from exc
    require(size==layout.size,"cannot verify process identity, refusing cleanup")
    fields=layout.unpack(buf.raw)
    require(fields[3]==pid,"unexpected process identity")
    if fields[1]==5: return None  # SZOMB cannot execute or write.
    return fields[5],fields[-2],fields[-1]

def close_processes(path,token,parent):
    # Freeze admission under the same lock as the constructor. A late guard
    # cannot start executing probe code after this point.
    with os.fdopen(os.open(path,os.O_RDWR|os.O_NOFOLLOW),"r+b",buffering=0) as f:
        fcntl.flock(f,fcntl.LOCK_EX)
        require(f.read(2)==b"+\n","invalid process journal")
        f.seek(0)
        f.write(b"-")
        f.seek(2)
        records=f.read().decode().splitlines()
    identities=set()
    violations=set()
    for line in records:
        kind,tag,raw,*args=line.split()
        require(tag==token and raw.isdigit() and int(raw)>1 and int(raw)!=os.getpid(),
                "unverified process record")
        pid=int(raw)
        if kind=="D" and len(args)==1:
            violations.add(args[0])
        else:
            require(kind=="P" and len(args)==2 and all(s.isdigit() for s in args),"bad process record")
            if pid!=parent: identities.add((pid,(os.getuid(),*map(int,args))))
    for pid,owned in identities:
        if live_identity(pid)!=owned: continue
        violations.add("surviving child")
        # Check again immediately before signalling, including after any wait.
        for sig in (signal.SIGTERM,signal.SIGKILL):
            if live_identity(pid)!=owned: break
            try: os.kill(pid,sig)
            except ProcessLookupError: break
            for _ in range(40):
                if live_identity(pid)!=owned: break
                time.sleep(.025)
        require(live_identity(pid)!=owned,"guarded child still running, refusing cleanup")
    # Include a denial written by an already registered child during teardown.
    for line in path.read_text().splitlines()[1:]:
        if line.startswith("D "):
            _,tag,_,route=line.split()
            require(tag==token,"unverified denial")
            violations.add(route)
    return sorted(violations)

def cleanup(directory,pid):
    # Also refuse cleanup while an unregistered process remains in this group.
    for _ in range(100):
        try: os.killpg(pid,0)
        except ProcessLookupError: break
        time.sleep(.05)
    else: raise RuntimeError("probe group still active, refusing cleanup")
    home=directory/"home"
    journal=home/"suites.log"
    require(not journal.is_symlink(),"redirected suite log")
    claims={p.name for p in (home/"claims").iterdir() if p.is_file() and not p.is_symlink()}
    seen=set()
    if journal.exists():
        for line in journal.read_text().splitlines():
            proc,domain=line.split(" ",1)
            require(proc.isdigit() and owned(domain,before) and domain in claims,
                    "unowned or protected preference domain")
            seen.add(domain)
    require(seen==claims,"incomplete suite journal")
    with (directory/"cleanup.log").open("x") as log:
        for name in sorted(seen):
            path=PREF_DIR/(name+".plist")
            require(owned(name,before) and not path.is_symlink(),"unsafe cleanup target")
            # Delete through cfprefsd even if its asynchronous file write has not
            # appeared. A probe may already have removed the entire domain.
            p=sp.run(["/usr/bin/defaults","delete",name],env=environment(directory),
                     stdin=sp.DEVNULL,capture_output=True,text=True,timeout=10)
            require(p.returncode==0 or "not found" in p.stderr.lower(),"service delete failed for "+name)
            retain_empty_receipt(path,directory)
            print(name,"rc",p.returncode,"absent",not os.path.lexists(path),file=log,flush=True)
            require(not os.path.lexists(path),"preference cleanup failed for "+name)


def completion_error(directory,name,text,token,parent):
    expected="ORBIT-COMPLETE %s %d"%(token,parent)
    own=directory/"home"/("sound-%d.log"%parent)
    if not own.is_file() or own.is_symlink():
        return "missing parent guard evidence"
    lines=[line for line in own.read_text().splitlines()
           if line.startswith(("ORBIT-MUTE ready","ORBIT-ENTER","ORBIT-COMPLETE"))]
    output=[line for line in text.splitlines() if line.startswith("ORBIT-COMPLETE")]
    if lines!=["ORBIT-MUTE ready pid=%d"%parent,"ORBIT-ENTER %s %d isolated=0"%(token,parent),expected] or output!=[expected]:
        return "stopped before its end or invalid parent completion"
    if name=="AccessibilityAuditAppProbe" and not audit_evidence(text):
        return "incomplete accessibility checks or missing guarded child evidence"
    if name in EXPECTED and not stage_evidence(name,text):
        return "missing, duplicate or unexpected child stage"
    if name=="LibraryUndoDeleteAppProbe":
        # The sole parent using _exit, after flushing both of its final checks.
        if (text.splitlines().count("PASS quit-and-kill-right-after-undo")!=1 or
            len(re.findall(r"^Library undo delete: .*immediate kill/quit boundaries passed\.$",text,re.M))!=1):
            return "missing undo boundary evidence"
    elif "ORBIT-END %d "%parent not in text:
        return "missing guard exit marker"
    return child_error(directory,name,token,parent)

def execute(exe, name, lib, digest, testing=False):
    verify(SOURCE,SOURCE_HASH)
    verify(MUTE,MUTE_HASH)
    verify(lib,digest)
    token=secrets.token_hex(16)
    directory=run/name
    directory.mkdir()
    journal=directory/"processes.log"
    with journal.open("x") as out: out.write("+\n")
    env=environment(directory)
    env.update(ORBIT_PROCESS_JOURNAL=str(journal),ORBIT_SUPERVISOR_PID=str(os.getpid()))
    env.update(ORBIT_GUARD_TOKEN=token,ORBIT_DENIED_FILE=str(run/"seal"),ORBIT_CURRENT_PROBE=name)
    (directory/"home/claims").mkdir()
    env.update(ORBIT_PREF_DIR=str(PREF_DIR),ORBIT_PREF_BASELINE=str(run/"protected.txt"),
               ORBIT_SUITE_PATTERN=SUITE_PATTERN,ORBIT_TEST_UUID=str(uuid.UUID(hex=token)))
    params=dict(RUN=directory,EXE=exe,INSTALLED=USER/"Applications/Orbit.app",
                DATA=USER/"Library/Application Support/Orbit",PREFS=USER/"Library/Preferences/com.sunnybagal.orbit.plist",
                CONTAINER=USER/"Library/Containers/com.sunnybagal.orbit")
    cmd=["/usr/bin/sandbox-exec"]
    for key,value in params.items():
        cmd+=["-D",key+"="+str(value)]
    prefix=str(directory/"home/suites")
    require(re.fullmatch(r"[/a-zA-Z0-9_. -]+",prefix),"invalid sandbox preference root")
    cmd+=["-p",PROFILE.replace("NATIVEPATTERN",SUITE_PATTERN).replace("PREFPREFIX",prefix.replace(".","[.]")),"/usr/bin/env","DYLD_INSERT_LIBRARIES="+str(lib),str(exe)]
    log=directory/"output.log"
    with log.open("wb") as output:
        proc=sp.Popen(cmd,cwd=directory,env=env,stdout=output,stderr=sp.STDOUT,start_new_session=True,stdin=sp.DEVNULL)
        try:
            rc=proc.wait(timeout=420 if name=="AccessibilityAuditAppProbe" else 180)
        except (sp.TimeoutExpired,KeyboardInterrupt) as exc:
            proc.kill()  # Unreaped Popen child only, never a whole group.
            proc.wait()
            if isinstance(exc, KeyboardInterrupt): raise
            rc=124
        finally:
            violations=close_processes(journal,token,proc.pid)
            cleanup(directory,proc.pid)
    text=log.read_text(errors="replace")
    require("ORBIT-GUARD %s %d\n"%(token,proc.pid) in text,"guard not confirmed for "+name)
    require("ORBIT-MUTE ready pid=%d\n"%proc.pid in text,"mute not confirmed for "+name)
    if violations:
        reason="guard denied " + ", ".join(violations)
        put(directory/"failure.txt",reason)
        if not testing: print("FAIL",name,reason,file=sys.stderr)
        return 125
    if rc==0:
        failure=completion_error(directory,name,text,token,proc.pid)
        if failure:
            put(directory/"failure.txt",failure)
            if not testing: print("FAIL",name,failure,file=sys.stderr)
            return 125
    if "ORBIT-DENY " in text or "guard denied " in text:
        return 125
    return 128-rc if rc<0 else rc

def self_test(lib,digest):
    source=work/"guard-test.m"
    put(source,r"""#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <ApplicationServices/ApplicationServices.h>
#import <dlfcn.h>
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#include <string.h>
#import <unistd.h>
#import <stdio.h>
#import <stdlib.h>
extern void orbit_guard_enter(void);
extern void orbit_guard_complete(void);
static int checkedChild(int rc) {
    if (!rc) orbit_guard_complete();
    return rc;
}
static NSUserDefaults *testSuite(NSString *label) {
    NSString *token=[NSString stringWithUTF8String:getenv("ORBIT_TEST_UUID")];
    NSUserDefaults *d=[[NSUserDefaults alloc] initWithSuiteName:
        [NSString stringWithFormat:@"orbit-guard-%@-%@",label,token]];
    if (!d) _exit(125);
    return d;
}
static BOOL sees(NSUserDefaults *d, NSString *key) {
    for (int i=0;i<100;i++) {
        if ([d synchronize] && [d boolForKey:key]) return YES;
        usleep(20000);
    }
    return NO;
}
static int childCheck(NSString *stage) {
    orbit_guard_enter();
    if ([stage isEqual:@"early"]) _exit(0);
    if ([stage isEqual:@"good"]) return 0;
    if ([stage isEqual:@"remove"]) {
        NSUserDefaults *d=testSuite(@"clear");
        if (![d boolForKey:@"seed"]) return 31;
        [d removeObjectForKey:@"seed"];
        return [d synchronize] && ![d objectForKey:@"seed"] && [d boolForKey:@"keep"] ? 0 : 32;
    }
    if ([stage isEqual:@"absent"]) {
        NSUserDefaults *d=testSuite(@"clear");
        return ![d objectForKey:@"seed"] && [d boolForKey:@"keep"] ? 0 : 33;
    }
    if ([stage isEqual:@"abrupt"]) {
        NSUserDefaults *d=testSuite(@"exit");
        [d setBool:YES forKey:@"last"];
        orbit_guard_complete();
        _exit(0); // No synchronize, delay, atexit or destructor.
    }
    if ([stage isEqual:@"reopen"]) return [testSuite(@"exit") boolForKey:@"last"] ? 0 : 34;
    if ([stage isEqual:@"overlap"]) {
        NSUserDefaults *d=testSuite(@"live");
        if (![d boolForKey:@"initial"]) return 35;
        [d setBool:YES forKey:@"child"];
        return [d synchronize] && sees(d,@"parent") ? 0 : 36;
    }
    return 125;
}
static BOOL check(NSString *stage, NSUserDefaults *live) {
    NSTask *task=[NSTask new];
    task.executableURL=[NSURL fileURLWithPath:NSProcessInfo.processInfo.arguments.firstObject];
    task.arguments=@[@"--suite-check",stage];
    if (![task launchAndReturnError:NULL]) return NO;
    BOOL ok=YES;
    if (live) {
        ok=sees(live,@"child");
        [live setBool:YES forKey:@"parent"];
        ok=[live synchronize] && ok;
    }
    [task waitUntilExit];
    ok=ok && task.terminationStatus==0 && task.terminationReason==NSTaskTerminationReasonExit;
    fprintf(stderr,"SUITE %s %s exit=%d\n",stage.UTF8String,ok?"PASS":"FAIL",task.terminationStatus);
    return ok;
}
static int checkSuites(void) {
    NSUserDefaults *d=testSuite(@"clear");
    [d setBool:YES forKey:@"seed"];
    [d setBool:YES forKey:@"keep"];
    BOOL cleared=[d synchronize] && check(@"remove",nil) && check(@"absent",nil);
    BOOL abrupt=check(@"abrupt",nil) && check(@"reopen",nil);
    NSUserDefaults *live=testSuite(@"live");
    [live setBool:YES forKey:@"initial"];
    BOOL shared=[live synchronize] && check(@"overlap",live);
    return cleared && abrupt && shared ? 0 : 37;
}

extern int orbit_negative_control(const char *);
extern int orbit_test_input(const void *const *,size_t);
static int negative(const char *mode) {
    orbit_guard_enter();
    if (!strcmp(mode,"early")) exit(0);
    if (!strcmp(mode,"child") || !strcmp(mode,"sibling") || !strcmp(mode,"after")) {
        BOOL after=!strcmp(mode,"after");
        if (after) {
            puts("PASS parent"); fflush(stdout);
            orbit_guard_complete();
        }
        if (!strcmp(mode,"sibling") && !check(@"good",nil)) return 84;
        if (!check(@"early",nil)) return 85;
        if (!after) orbit_guard_complete();
        return 0;
    }
    if (!strcmp(mode,"key")) {
        const void *bindings[] = {
            CGEventPost, CGEventPostToPid, CGEventPostToPSN, CGEventTapPostEvent,
            CGEventTapCreate, CGEventTapCreateForPid, CGEventTapCreateForPSN,
            CGEventTapEnable, CGPostKeyboardEvent, CGPostMouseEvent, CGPostScrollWheelEvent,
            CGWarpMouseCursorPosition, CGDisplayMoveCursorToPoint, CGAssociateMouseAndMouseCursorPosition,
            AXUIElementPerformAction, AXUIElementPostKeyboardEvent, AXUIElementSetAttributeValue
        };
        return orbit_test_input(bindings,sizeof(bindings)/sizeof(bindings[0]));
    }
    int rc=0;
    if (!strcmp(mode,"orphan") || !strcmp(mode,"silent")) {
        BOOL orphan=!strcmp(mode,"orphan");
        NSTask *task=[NSTask new];
        task.executableURL=[NSURL fileURLWithPath:NSProcessInfo.processInfo.arguments.firstObject];
        task.arguments=@[@"--negative-child",orphan ? @"orphan" : @"link"];
        task.standardError=NSFileHandle.fileHandleWithNullDevice;
        task.standardOutput=NSFileHandle.fileHandleWithNullDevice;
        if (![task launchAndReturnError:NULL]) return 78;
        if (orphan) {
            for (int i=0;i<250 && access("child-ready",F_OK);i++) usleep(20000);
            if (access("child-ready",F_OK) || getpgid(task.processIdentifier)==getpgrp()) return 79;
        } else {
            [task waitUntilExit];
            if (task.terminationStatus) return 80;
        }
    } else rc=orbit_negative_control(mode);
    if (!rc) orbit_guard_complete();
    return rc;
}

int main(int argc, char **argv) {
    if (argc==3 && !strcmp(argv[1],"--negative-child")) {
        orbit_guard_enter();
        if (!strcmp(argv[2],"orphan")) {
            if (getpid()!=getpgrp() && setpgid(0,0)) return 81;
            FILE *file=fopen("child-ready","wx");
            if (!file || fclose(file)) return 82;
            sleep(30);
            return 83;
        }
        return orbit_negative_control(argv[2]);
    }
    if (argc==3 && !strcmp(argv[1],"--suite-check")) {
        @autoreleasepool { return checkedChild(childCheck([NSString stringWithUTF8String:argv[2]])); }
    }
    const char *probe=getenv("ORBIT_CURRENT_PROBE");
    if (argc==1 && probe && !strncmp(probe,"Negative-",9)) {
        @autoreleasepool { return negative(probe+9); }
    }
#ifdef ORBIT_V2_TEST
    if (argc==2 && !strcmp(argv[1],"--read-private-defaults")) {
        extern int orbit_preferences_child(void);
        return checkedChild(orbit_preferences_child());
    }
#endif
    const void *bindings[] = {NSBeep,AudioServicesPlayAlertSound,AudioServicesPlaySystemSound,
        AudioServicesPlayAlertSoundWithCompletion,AudioServicesPlaySystemSoundWithCompletion,
        SpeakString,SpeakText,SpeakBuffer,SpeakCFString};
    int (*test)(const void *const *,size_t) = dlsym(RTLD_DEFAULT,"orbit_mute_test");
    if (!test) return 125;
    int rc=test(bindings,sizeof(bindings)/sizeof(bindings[0]));
#ifdef ORBIT_V2_TEST
    extern int orbit_guard_test(void);
    if (!rc) rc=orbit_guard_test();
    if (!rc) { @autoreleasepool { rc=checkSuites(); } }
    if (!rc) orbit_guard_complete();
#endif
    return rc;
}
""")
    tiny=work/"guard-test"
    compile_step(["clang","-DORBIT_V2_TEST=1",*SOUND_FRAMEWORKS,str(source),str(lib),"-o",str(tiny)],"test-build")
    for bad,expected in [(run/"missing.dylib",digest),(lib,"0"*64)]:
        try:
            execute(tiny,"MustNotStart",bad,expected,True)
        except RuntimeError as e:
            require("missing or changed guard" in str(e) and not (run/"MustNotStart").exists(),"negative control failed")
        else:
            raise RuntimeError("unsafe guard accepted")
    rc=execute(tiny,"GuardTest",lib,digest,True)
    journal=(run/"GuardTest/home/suites.log").read_text().splitlines()
    require(len({line.split()[1] for line in journal})==4,"native test suite journal incomplete")
    require(rc==0 and "PASS window refused" in (run/"GuardTest/output.log").read_text(),"guard self-test failed: "+str(rc))
    log=(run/"GuardTest/output.log").read_text()
    require("ORBIT-MUTE test requests=17 beeps=4 final=0 control=1" in log,"sound routes failed")
    sidecars=list((run/"GuardTest/home").glob("sound-*.log"))
    records=[f.read_text() for f in sidecars]
    require(len(records)==7 and all("ORBIT-ENTER " in s and "ORBIT-MUTE ready " in s for s in records)
            and sorted(s.count("ORBIT-SILENT ") for s in records)==[0]*6+[17],"guard or mute evidence missing")
    for stage in ("remove","absent","abrupt","reopen","overlap"):
        require("SUITE "+stage+" PASS exit=0" in log,"missing suite evidence: "+stage)
    for mode,reason in [
        ("child","guarded child stopped"), ("sibling","guarded child stopped"),
        ("after","guarded child stopped"),
        ("early","stopped before its end"), ("unset","unset-window-value"),
        ("orphan","surviving child"), ("key","external-input"),
        ("silent","guard denied open"), ("find","private-find"), ("drag","private-drag")
    ]:
        name="Negative-"+mode
        rc=execute(tiny,name,lib,digest,True)
        evidence=run/name/"failure.txt"
        require(rc==125 and evidence.is_file() and reason in evidence.read_text(),
                "negative control failed for "+mode+" (exit "+str(rc)+")")
        if mode in ("child","sibling","after"):
            output=(run/name/"output.log").read_text()
            require(len(list((run/name/"home").glob("sound-*.log")))==(3 if mode=="sibling" else 2) and
                    "SUITE early PASS exit=0" in output and
                    (mode!="sibling" or "SUITE good PASS exit=0" in output) and
                    (mode!="after" or "PASS parent" in output.split("SUITE early")[0]),
                    "invalid child control: "+mode)
        print("PASS refused",mode,reason,flush=True)
    print("PASS private standard, named reopen, removal, abrupt exit and concurrent two-way exchange",flush=True)
    print("PASS sound (17 requests, 4 beeps, 0 audible calls, 1 inert negative control)",flush=True)
    print("PASS guard self-test (missing, changed, window, child, URL, private board, suite, atomic writes, sandbox)",flush=True)

LEVEL_PROBES = {"NotchShellAppProbe": ("window",),
                "AccessibilityHintAppProbe": ("panel",),
                "DropToNotchAppProbe": ("highlight","cardPanel")}
LEVEL_ERROR = "missing requested-window assertions for the guarded host"

def incompatible(root, names):
    # Fail closed for old or partially migrated probes, even if an early return exits zero.
    blocked = set()
    for name, windows in LEVEL_PROBES.items():
        if name not in names:
            continue
        source = (root/"App/Tests"/(name+".swift")).read_text()
        code = re.sub(r"\s+", "", re.sub(r"//[^\n]*", "", source))
        for w in windows:
            if ("require(orbitRequestedLevel("+w+")==.statusBar," not in code or
                "require("+w+".level.rawValue<NSWindow.Level.normal.rawValue," not in code):
                blocked.add(name)
    for name, checks in {
        "NotchShellAppProbe": ("require(orbitRequestedLevel(panel)==OrbitPanel.contentLevel,",
                               "require(panel.level.rawValue<NSWindow.Level.normal.rawValue,",
                               "require(panel.level>window.level&&order()==[panel.windowNumber,window.windowNumber],"),
        "DropToNotchAppProbe": ("require(orbitWindowRequest(highlight).ignoresMouse,",),
        "LibraryIconsSidebarAppProbe": ("letrequest=orbitWindowRequest(reopenedWindow)", "require(request.alpha==0,",
                                        "require(request.ignoresMouse,"),
        "NotchHoverSelectionAppProbe": ("letrequest=orbitWindowRequest(preview)", "require(!request.key&&!request.main,"),
        "AccessibilityWelcomeAppProbe": ("require(orbitActivationRequests()==activationCount,",),
        "QuitFailureNoticeAppProbe": ("Int(orbitPresentationRequests())",),
    }.items():
        if name in names:
            code = re.sub(r"\s+", "", re.sub(r"//[^\n]*", "", (root/"App/Tests"/(name+".swift")).read_text()))
            if not all(check in code for check in checks):
                blocked.add(name)
    return blocked

def run_all(exe,names,lib,digest,jobs,blocked):
    failed=[]
    def report(name,rc):
        print("== "+name)
        if name in blocked:
            failed.append(name)
            print("FAIL %s (exit %s; %s)"%(name,rc,LEVEL_ERROR),flush=True)
            return
        if rc: failed.append(name)
        print("FAIL %s (exit %s)"%(name,rc) if rc else "PASS "+name,flush=True)
    batch=[n for n in names if n in PARALLEL and n!="AccessibilityAuditAppProbe"]
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
        pending={n:pool.submit(execute,exe,n,lib,digest) for n in batch}
        for name,future in pending.items():
            report(name,future.result())
    for name in names:
        if name not in batch:
            report(name,execute(exe,name,lib,digest))
    print("\n%d/%d probes passed."%(len(names)-len(failed),len(names)))
    if failed: print("Failed: "+" ".join(failed))
    return int(bool(failed))

def main():
    global run,work,before
    parser=argparse.ArgumentParser(description=__doc__,allow_abbrev=False)
    parser.add_argument("--root",type=Path,default=os.getenv("ORBIT_ROOT",str(TOOLS.parent)))
    parser.add_argument("--task",default=os.getenv("ORBIT_TASK"))
    parser.add_argument("--list",action="store_true")
    parser.add_argument("--keep",action="store_true",help="accepted for compatibility, everything is retained")
    parser.add_argument("--filter",action="append",help="part of a probe name; repeat it to run several sets from one host")
    parser.add_argument("--jobs",type=int,choices=(1,2),default=2)
    parser.add_argument("--self-test",action="store_true")
    args=parser.parse_args()
    if "" in (args.filter or []): parser.error("--filter needs a value")
    if args.self_test and (args.list or args.filter): parser.error("self-test is standalone")
    root=args.root.resolve()
    if not args.self_test:
        every=sorted(f.stem for f in (root/"App/Tests").glob("*AppProbe.swift"))
        names=[n for n in every if any(part in n for part in args.filter or [""])]
        for part in args.filter or []:
            require(any(part in n for n in every),"no probe matches "+part)
        require(names and all(re.fullmatch(r"[A-Za-z0-9_]+AppProbe",n) for n in names),"no matching probes or invalid name")
        blocked=incompatible(root,names)
        if args.list:
            for name in sorted(blocked):
                print("FAIL %s (%s)"%(name,LEVEL_ERROR),file=sys.stderr)
            listing="\n".join(names)
            print(listing)
            return int(bool(blocked) or "FAIL" in listing)
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}",args.task or ""): parser.error("set --task or ORBIT_TASK")
    os.umask(0o077)
    resource.setrlimit(resource.RLIMIT_CORE,(0,0))
    work=BASE/args.task
    require(work.resolve()==work and not str(work).startswith(("/tmp/","/private/tmp/","/var/folders/","/private/var/folders/")),"redirected task folder")
    work.mkdir(parents=True,exist_ok=True)
    for sub in ("home","tmp","logs","package","package/Sources","build","cache","clang","swift"):
        require((work/sub).resolve()==work/sub,"redirected work directory: "+sub)
    with (BASE/".probe-runner.lock").open("a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        run=work/"logs"/(time.strftime("%Y%m%d-%H%M%S")+"-"+secrets.token_hex(4))
        run.mkdir(parents=True)
        put(run/"seal","sandbox write boundary")
        before=snapshot()
        put(run/"protected.txt","\n"+"\n".join(sorted(before))+"\n")
        print("Evidence:",run,flush=True)
        try:
            lib,digest=prepare_guard()
            put(run/"guard.sha256",digest+"  "+lib.name+"\n")
            self_test(lib,digest)
            if args.self_test: return 0
            print("Building one host for %d probe(s)"%len(names),flush=True)
            exe=build(root,names,lib)
            put(run/"host.sha256",sha(exe)+"  "+exe.name+"\n")
            return run_all(exe,names,lib,digest,args.jobs,blocked)
        finally:
            require(not snapshot()-before,"new preference files after cleanup")
            sp.run(["/usr/bin/du","-sh",str(work)],env=environment(work))

if __name__=="__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (RuntimeError,OSError,ValueError,sp.SubprocessError) as e:
        print("orbit-probes:",e,file=sys.stderr)
        sys.exit(1)

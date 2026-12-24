"""Fail closed before allocating scratch space or driving a live benchmark."""
import atexit
import json
import shutil
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def builds():
    root = Path.home() / "Projects/orbit-work/builds"
    if not root.is_absolute() or root.resolve() != root:
        raise ValueError("orbit-work requires a physical path under ~/Projects")
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    return root


def begin(label, notice):
    print(notice, file=sys.stderr, flush=True)
    os.umask(0o077)
    work = Path(tempfile.mkdtemp(prefix=label + "-", dir=builds()))
    if label not in {"owner-session", "paste-trials", "bench-seed", "acceptance"}:
        atexit.register(shutil.rmtree, work)
    tmp = work / "tmp"
    tmp.mkdir(mode=0o700)
    os.environ.update(TMPDIR=str(tmp) + "/", TMP=str(tmp), TEMP=str(tmp),
                      CLANG_MODULE_CACHE_PATH=str(work / "clang"),
                      SWIFTPM_MODULECACHE_OVERRIDE=str(work / "swift"))
    # Do not let tempfile fall back to system paths, even if it cached one earlier.
    tempfile.tempdir = str(tmp)
    return work


def checked_store(path):
    store = Path(path)
    if (builds() not in store.parents or store.resolve() != store
            or not store.parent.is_dir() or store.is_symlink()):
        raise ValueError("use a physical store path under ~/Projects/orbit-work/builds")
    return store


def require_fixture(pid, expected=None):
    # The installed binary alone is insufficient. Verify its live BenchStoreLease.
    result = subprocess.run(["/bin/ps", "-ww", "-p", str(pid), "-o", "command="],
                            text=True, capture_output=True, check=True)
    command = result.stdout.strip()
    flag = " -OrbitStoreDirectory "
    if (command.count(flag) != 1 or " -OrbitBenchHooks YES " not in command + " "
            or command.count(" -OrbitBenchHooks ") != 1):
        raise ValueError("expected Orbit running with explicit benchmark hooks and store")
    store = checked_store(command.split(flag)[1].split(" -", 1)[0])
    if expected is not None and store != expected:
        raise ValueError("running Orbit uses a different store")
    seal = store / ".orbit-bench.json"
    lock = store / ".orbit-bench.lock"
    if any(f.is_symlink() or not f.is_file() for f in (seal, lock, store / "orbit.sqlite")):
        raise ValueError("missing or linked benchmark files")
    data = json.loads(seal.read_text(encoding="utf-8"))
    if (not isinstance(data, dict) or data.get("version") != 1
            or type(data.get("itemCount")) is not int or not 0 < data["itemCount"] <= 100_000):
        raise ValueError("benchmark seed is incomplete")
    subprocess.run(["/usr/sbin/lsof", "-a", "-p", str(pid), "--", str(lock)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return store


def require_open_history(pid, expected=None):
    """An Orbit that couldn't open its store keeps the lock and runs on without a history. So look at the database too."""
    store = require_fixture(pid, expected)
    subprocess.run(["/usr/sbin/lsof", "-a", "-p", str(pid), "--", str(store / "orbit.sqlite")],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == "__main__":
    label, *args = sys.argv[1:]
    if label not in {"owner-session", "paste-trials", "bench-seed", "acceptance"}:
        sys.exit("unknown task")
    if label == "bench-seed":
        if (len(args) not in (2, 4) or args[0] != "--db"
                or len(args) == 4 and (args[2] != "--scale" or not args[3].isdecimal())):
            sys.exit("usage: bench-seed.sh --db NEW_DIRECTORY [--scale ROWS]")
        if checked_store(args[1]).exists():
            sys.exit("refusing to replace an existing store")
    print(begin(label, "Creating a private " + label + " workspace under ~/Projects/orbit-work/builds."))

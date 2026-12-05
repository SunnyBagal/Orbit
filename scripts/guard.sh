#!/usr/bin/env bash
# OWNER-PROTECTED (.github/CODEOWNERS). Verifier-integrity guard: a tripwire plus
# structural rules.
#
# Approval is @SunnyBagal's GitHub review (CODEOWNERS + branch protection). There is
# no approval marker: nothing in a commit message or PR title changes what this does.
#
#   scripts/guard.sh --list-protected <base> <head>
#       Tripwire. Prints the protected paths the change touches (CI labels the PR
#       touches-protected). Never fails because of what it lists.
#   scripts/guard.sh --structural <ref>
#       Structural rules on the tree at <ref>. Exit 1 on any violation; no override.
#   scripts/guard.sh --pre-commit
#       Local hook: lists protected paths in the staged change as a warning, and
#       blocks the commit on structural violations in the index.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
exec python3 -I - "$@" <<'PY'
import json
import subprocess
import sys
import unicodedata

# Protected roots: the path itself, everything under it, and (for the symlink and
# submodule rule) every directory above it. Matched case- and Unicode-normalization-
# insensitively, because APFS is both: `spec.md` or `Bench/x` count too.
PROTECTED = [
    "SPEC.md", "features.json", "bench", "AcceptanceTests", "tools/acceptance-driver", "tools/parity-recorder",
    "scripts/mem-gate.sh", "scripts/guard.sh", "scripts/ci", "init.sh", ".githooks", ".github",
    "Packages/ClipCore/Package.swift", "Packages/ClipCore/Package.resolved",
    "Packages/ClipCore/Sources/ClipCoreTestSupport", "Packages/ClipCore/Tests",
]
# Adding a NEW file under this exact-case prefix is routine and isn't listed;
# modifying, deleting or renaming (= delete + add) an existing one is.
ROUTINE_ADD_PREFIX = "Packages/ClipCore/Tests/"
NOT_ROUTINE = ["Packages/ClipCore/Tests/HarnessTests"]
EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"


def key(path):
    return unicodedata.normalize("NFD", path).casefold()


def under(path, roots):
    k = key(path)
    return any(k == key(r) or k.startswith(key(r) + "/") for r in roots)


def above_protected(path):
    k = key(path)
    return any(key(r).startswith(k + "/") for r in PROTECTED)


def git(*args, may_fail=False):
    r = subprocess.run(["git", "-c", "core.quotePath=false", *args], capture_output=True)
    if r.returncode:
        if may_fail:
            return None
        sys.exit(f"guard: git {' '.join(args)} failed: {r.stderr.decode(errors='replace').strip()}")
    return r.stdout


def decode(raw):
    return raw.decode("utf-8", "surrogateescape")


def verify(ref):
    if ref != ":index" and git("rev-parse", "-q", "--verify", f"{ref}^{{tree}}", may_fail=True) is None:
        sys.exit(f"guard: not a commit or tree: {ref!r}")
    return ref


def show(ref, path):
    return git("show", f":{path}" if ref == ":index" else f"{ref}:{path}", may_fail=True)


class DuplicateKey(ValueError):
    pass


def no_duplicate_keys(pairs):
    keys = [k for k, _ in pairs]
    dupes = sorted({k for k in keys if keys.count(k) > 1})
    if dupes:
        raise DuplicateKey(f"duplicate key(s) {dupes}")
    return dict(pairs)


def features(ref):
    """(document, problem): the problem is None when features.json is well-formed.

    Read exactly as a reviewer sees it: UTF-8 without a BOM (json.loads on bytes would
    accept UTF-16/32, which GitHub shows as binary), and no duplicate key at any level
    (json.loads would silently keep the last one)."""
    raw = show(ref, "features.json")
    if raw is None:
        return None, "features.json is missing"
    if raw.startswith(b"\xef\xbb\xbf"):
        return None, "features.json must be UTF-8 without a BOM"
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as e:
        return None, f"features.json is not UTF-8 ({e})"
    try:
        doc = json.loads(text, object_pairs_hook=no_duplicate_keys)
    except DuplicateKey as e:
        return None, f"features.json has a {e}"
    except (ValueError, RecursionError) as e:
        return None, f"features.json is not valid JSON ({e})"
    entries = doc.get("features") if isinstance(doc, dict) else None
    if not isinstance(entries, list) or not entries:
        return None, "features.json has no non-empty 'features' list"
    problems, seen = [], set()
    for i, f in enumerate(entries):
        if not isinstance(f, dict) or not isinstance(f.get("id"), str) or not f["id"]:
            problems.append(f"entry {i} has no string 'id'")
            continue
        if f["id"] in seen:
            problems.append(f"duplicate id {f['id']}")
        seen.add(f["id"])
        if not isinstance(f.get("passes"), bool):
            problems.append(f"{f['id']}: 'passes' must be true or false")
    return doc, ("features.json: " + "; ".join(problems)) if problems else None


def only_passes_flips(base, head):
    (old, p1), (new, p2) = features(base), features(head)
    if p1 or p2:
        return False
    def strip(doc):
        d = dict(doc)
        d["features"] = [{k: v for k, v in f.items() if k != "passes"} for f in doc["features"]]
        return d
    return strip(old) == strip(new)


def tree(ref):
    """[(mode, path)] for every entry at ref, recursively; ':index' = staged."""
    if ref == ":index":
        out = git("ls-files", "--stage", "-z")                    # mode sha stage\tpath
    else:
        out = git("ls-tree", "-r", "-z", "--full-tree", ref)     # mode type sha\tpath
    result = []
    for record in out.split(b"\0"):
        if record:
            meta, path = record.split(b"\t", 1)
            result.append((meta.split()[0].decode(), decode(path)))
    return result


def list_protected(base, head):
    if head == ":index":
        out = git("diff", "--cached", "--name-status", "--no-renames", "-z")
    else:
        out = git("diff", "--name-status", "--no-renames", "-z", base, head)
    tokens = [decode(t) for t in out.split(b"\0")]
    listed = []
    for status, path in zip(tokens[0::2], tokens[1::2]):
        if not under(path, PROTECTED):
            continue
        if path == "features.json" and status == "M" and only_passes_flips(base, head):
            continue  # flipping "passes" is routine (any other features.json change is listed)
        if status == "A" and path.startswith(ROUTINE_ADD_PREFIX) and not under(path, NOT_ROUTINE):
            continue  # a new feature test
        listed.append(path)
    return listed


def structural(ref):
    entries = tree(ref)
    problems = []
    # 1. No symlink or submodule at, under, or above a protected path: either could
    #    point CI at files that aren't the protected ones.
    for mode, path in entries:
        if mode in ("120000", "160000") and (under(path, PROTECTED) or above_protected(path)):
            kind = "symlink" if mode == "120000" else "submodule"
            problems.append(f"{kind} at or around a protected path: {path}")
    # 2. No two paths (files or directories) that differ only in case or Unicode
    #    normalization: on APFS one silently replaces or merges into the other.
    spellings = {}
    for _, path in entries:
        parts = path.split("/")
        for i in range(1, len(parts) + 1):
            prefix = "/".join(parts[:i])
            spellings.setdefault(key(prefix), set()).add(prefix)
    for variants in spellings.values():
        if len(variants) > 1:
            problems.append("paths differ only in case or normalization: " + ", ".join(sorted(variants)))
    # 3. No version-specific manifest: SwiftPM prefers Package@swift-<version>.swift
    #    over Package.swift, so one could silently re-point the test targets.
    for _, path in entries:
        k = key(path)
        if k.startswith(key("Packages/ClipCore/Package@swift-")) and k.endswith(".swift") and "/" not in k[len("packages/clipcore/"):]:
            problems.append(f"version-specific manifest not allowed: {path}")
    # 4. features.json is always checked, whatever the size of the change.
    _, problem = features(ref)
    if problem:
        problems.append(problem)
    return problems


args = sys.argv[1:]
if len(args) == 3 and args[0] == "--list-protected":
    for path in list_protected(verify(args[1]), verify(args[2])):
        print(path)
elif len(args) == 2 and args[0] == "--structural":
    problems = structural(verify(args[1]))
    for p in problems:
        print(f"guard: {p}", file=sys.stderr)
    sys.exit(1 if problems else 0)
elif args == ["--pre-commit"]:
    base = "HEAD" if git("rev-parse", "-q", "--verify", "HEAD", may_fail=True) else EMPTY_TREE
    touched = list_protected(base, ":index")
    if touched:
        print("guard: this commit touches protected paths; the PR needs @SunnyBagal's review:", file=sys.stderr)
        for path in touched:
            print(f"  - {path}", file=sys.stderr)
    problems = structural(":index")
    for p in problems:
        print(f"guard: {p}", file=sys.stderr)
    if problems:
        print("guard: commit blocked (structural rules have no override).", file=sys.stderr)
    sys.exit(1 if problems else 0)
else:
    print("usage: guard.sh --list-protected <base> <head> | --structural <ref> | --pre-commit", file=sys.stderr)
    sys.exit(2)
PY

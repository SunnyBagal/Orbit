#!/usr/bin/env python3
"""Decide whether a PR is strictly docs-only for the ClipCore CI fast path.

Fail-closed: on any ambiguity, empty diff, error, non-PR event, protected path,
symlink, or submodule, outputs docs_only=false so the full ClipCore test suite runs.

Checks:
1. Event must be pull_request (pushes to main always run in full).
2. Extracts scripts/guard.sh from origin/main (never from the PR head).
3. Inspects NUL-separated, --no-renames diff between merge-base(origin/main, pr_head)
   and pr_head, AND (when --pr-base and --checked-out-head are supplied) between
   pr_base and the checked-out merge tree HEAD.
4. Every changed path in both diffs must:
   - have a normal status (A, M, D; never T type-change or unknown status),
   - live under docs/ or be a .md file at the repository root only (never a .md
     in scripts/, Packages/, App/, AcceptanceTests/, bench/, .claude/, or any
     other subdirectory; if code or tests ever read files under docs/ or root
     .md files, this rule must be narrowed with them),
   - not be a symlink (120000) or submodule (160000), nor sit under one, in either
     the base or head tree.
5. Main's guard (--list-protected) must report zero protected paths (which also
   rejects SPEC.md and any case/Unicode variant of protected paths), and
   --structural must exit 0.
"""
import argparse
import os
import subprocess
import sys
import tempfile


def git(*args: str, check: bool = True) -> bytes:
    proc = subprocess.run(
        ["git", "-c", "core.quotePath=false", *args],
        capture_output=True,
    )
    if check and proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"git {' '.join(args)} failed: {err}")
    return proc.stdout


def decode(raw: bytes) -> str:
    return raw.decode("utf-8", "surrogateescape")


def is_doc_path(path: str) -> bool:
    if not path or path.startswith("/") or "\\" in path:
        return False
    parts = path.split("/")
    if any(p in ("", ".", "..") for p in parts):
        return False
    if parts[0] == "docs" and len(parts) >= 2:
        return True
    return len(parts) == 1 and len(path) > 3 and path.lower().endswith(".md")


def has_symlink_or_submodule(ref: str, path: str) -> bool:
    """True if path or any ancestor directory at ref is a symlink or submodule.

    Uses check=True so any git ls-tree failure raises and fails closed (not docs-only).
    Note: `git ls-tree <valid-ref> -- <nonexistent-path>` exits 0 with empty stdout
    for added/deleted paths, whereas an invalid ref or git error exits non-zero.
    """
    parts = path.split("/")
    for i in range(1, len(parts) + 1):
        prefix = "/".join(parts[:i])
        out = git("ls-tree", "-z", ref, "--", prefix, check=True)
        for record in out.split(b"\0"):
            if not record:
                continue
            meta = record.split(b"\t", 1)[0].decode("ascii", errors="replace")
            mode = meta.split()[0] if meta.split() else ""
            if mode in ("120000", "160000"):
                return True
    return False


def parse_name_status_z(raw: bytes) -> list[tuple[str, str]]:
    tokens = [decode(t) for t in raw.split(b"\0") if t != b""]
    if not tokens or len(tokens) % 2 != 0:
        return []
    return list(zip(tokens[0::2], tokens[1::2]))


def check_range_docs_only(base: str, head: str, guard_path: str, label: str) -> tuple[bool, str, int]:
    raw = git("diff", "--name-status", "--no-renames", "-z", base, head)
    changes = parse_name_status_z(raw)
    if not changes:
        return False, f"{label}: empty or malformed diff", 0

    for status, path in changes:
        if status not in ("A", "M", "D"):
            return False, f"{label}: unsupported git status {status!r} for {path}", len(changes)
        if not is_doc_path(path):
            return False, f"{label}: non-doc path {path}", len(changes)
        if has_symlink_or_submodule(base, path) or has_symlink_or_submodule(head, path):
            return False, f"{label}: symlink or submodule at/above {path}", len(changes)

    protected = subprocess.run(
        [guard_path, "--list-protected", base, head],
        capture_output=True,
    )
    if protected.returncode != 0:
        return False, f"{label}: main guard --list-protected failed", len(changes)
    if protected.stdout.strip():
        return False, f"{label}: touches protected path(s)", len(changes)

    structural = subprocess.run(
        [guard_path, "--structural", head],
        capture_output=True,
    )
    if structural.returncode != 0:
        return False, f"{label}: main guard --structural failed", len(changes)

    return True, f"{label}: all {len(changes)} changed path(s) are unprotected docs", len(changes)


def write_outputs(path: str | None, docs_only: bool, reason: str, count: int) -> None:
    if not path:
        return
    safe_reason = reason.replace("\n", " ").replace("\r", " ")
    with open(path, "a", encoding="utf-8") as out:
        out.write(f"docs_only={'true' if docs_only else 'false'}\n")
        out.write(f"reason={safe_reason}\n")
        out.write(f"changed_count={count}\n")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--event", required=True)
    parser.add_argument("--guard-ref", required=True)
    parser.add_argument("--head", required=True)
    parser.add_argument("--pr-base", default="")
    parser.add_argument("--checked-out-head", default="")
    parser.add_argument("--github-output", default=os.environ.get("GITHUB_OUTPUT", ""))
    args = parser.parse_args()

    if args.event != "pull_request":
        reason = f"event {args.event!r} always runs full ClipCore tests"
        print(f"docs_only=false ({reason})")
        write_outputs(args.github_output, False, reason, 0)
        return 0

    try:
        guard_ref = decode(git("rev-parse", args.guard_ref)).strip()
        head = decode(git("rev-parse", args.head)).strip()
        merge_base = decode(git("merge-base", guard_ref, head)).strip()
        guard_bytes = git("show", f"{guard_ref}:scripts/guard.sh")

        with tempfile.TemporaryDirectory() as tmpdir:
            guard_path = os.path.join(tmpdir, "guard.sh")
            with open(guard_path, "wb") as f:
                f.write(guard_bytes)
            os.chmod(guard_path, 0o700)

            ok, reason, count = check_range_docs_only(merge_base, head, guard_path, "merge-base..pr-head")
            if not ok:
                print(f"docs_only=false ({reason})")
                write_outputs(args.github_output, False, reason, count)
                return 0

            if args.pr_base and args.checked_out_head:
                pr_base = decode(git("rev-parse", args.pr_base)).strip()
                checked = decode(git("rev-parse", args.checked_out_head)).strip()
                ok2, reason2, count2 = check_range_docs_only(pr_base, checked, guard_path, "pr-base..checked-out-head")
                if not ok2:
                    print(f"docs_only=false ({reason2})")
                    write_outputs(args.github_output, False, reason2, count2)
                    return 0

        print(f"docs_only=true ({reason})")
        write_outputs(args.github_output, True, reason, count)
        return 0
    except Exception as exc:
        reason = f"error during docs-only check: {exc}"
        print(f"docs_only=false ({reason})", file=sys.stderr)
        write_outputs(args.github_output, False, reason, 0)
        return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env bash
# Live acceptance runner for the signed Release app in /Applications.
# Off for now: the runner refuses before it does anything, until it is moved to the test copy.
# Run only after review, with Accessibility and Automation already granted.
# Leave the keyboard, mouse and clipboard alone while the runner owns scratch windows.
# Usage: scripts/paste-trials.sh --owner-run [normal trials per app] (default 17)
set -euo pipefail
umask 077

if [[ "${1:-}" != --owner-run ]]; then
  echo "Live paste trials require --owner-run. They take focus and overwrite the real clipboard." >&2
  exit 2
fi
shift
if [ "$#" -gt 1 ] || [[ ! "${1:-17}" =~ ^[1-9][0-9]{0,3}$ ]]; then
  echo "Usage: scripts/paste-trials.sh --owner-run [normal trials per app, 1–9999]" >&2
  exit 2
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
echo "Building the runner. If it starts, it replaces the clipboard with synthetic data and opens, focuses and closes scratch TextEdit, Safari and Terminal windows." >&2
WORK="$(python3 -IB "$HERE/orbit_work.py" paste-trials)"
[[ "$WORK" == "$HOME/Projects/orbit-work/builds/paste-trials-"* && -d "$WORK/tmp" \
   && "$(cd -P "$WORK/tmp" && pwd -P)" == "$WORK/tmp" ]] || exit 1
export TMPDIR="$WORK/tmp/" TMP="$WORK/tmp" TEMP="$WORK/tmp"
export CLANG_MODULE_CACHE_PATH="$WORK/clang" SWIFTPM_MODULECACHE_OVERRIDE="$WORK/swift"
OUT="$WORK"
LOG="$OUT/paste-trials.md"
printf '# Orbit paste trials\n\n' > "$LOG"
trap 'printf "Log: %s\n" "$LOG"' EXIT
SCRATCH="$(mktemp -d "$WORK/tmp/orbit-paste-scratch.XXXXXXXX")"
trap 'rm -rf -- "$SCRATCH"; printf "Log: %s\n" "$LOG"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if ! xcrun swiftc -swift-version 6 -module-cache-path "$SCRATCH/modules" \
    "$HERE/paste-trials.swift" "$HERE/paste-trial-types.swift" \
    "$HERE/paste-key-code.swift" "$HERE/../Packages/ClipCore/Sources/ClipCore/PasteKeyCode.swift" -o "$SCRATCH/runner" > /dev/null 2>&1; then
  printf 'Abort: could not build the trial runner.\n' >> "$LOG"
  exit 1
fi
"$SCRATCH/runner" --owner-run "${1:-17}" "$SCRATCH" "$LOG" "$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || printf '?')"

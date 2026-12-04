#!/usr/bin/env bash
# Owner-only acceptance run against the installed /Applications/Orbit.app (issue 138).
# Agents never run this: it needs Accessibility and drives the real desktop.
# Prerequisites and what it does: tools/acceptance-driver/README.md.
# Usage: tools/acceptance-driver/run.sh [driver options, e.g. --only A004]
set -euo pipefail
umask 077

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/orbit-acceptance-results.XXXXXXXX")"
if ! swift build -c release --package-path "$HERE" > "$OUT/build.log" 2>&1; then
  echo "Abort: the driver did not build; see $OUT/build.log" >&2
  exit 1
fi
BIN="$(swift build -c release --package-path "$HERE" --show-bin-path)/orbit-acceptance"
REV="$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || printf '?')"
exec "$BIN" --out "$OUT" --revision "$REV" "$@"

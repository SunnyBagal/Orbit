#!/bin/bash
# Owner only. See docs/owner-runbook.md, Step 3E.
# Measures Orbit B11 pointer-moving CPU (<= 1.0%), pointer-still CPU (<= 0.3%),
# active wakeups/s (<= 2.5/s, HIDIdleTime < 60 s), and idle wakeups/s (<= 0.6/s,
# HIDIdleTime >= 60 s; DD-26) against a signed Release /Applications/Orbit.app.
#
# Run from the repository root on AC power with both panels closed and terminal
# Accessibility granted:
#   scripts/cpu-wakeups.sh --owner-run > "$HOME/Projects/orbit-work/orbit-b11.json"
# Record the installed build SHA separately. Output is shape-only JSON.

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 -IB "$HERE/day_guard.py" one "$@"
exec python3 -B "$HERE/cpu_wakeups.py" "$@"

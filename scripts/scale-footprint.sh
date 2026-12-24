#!/bin/bash
# Owner only. Compares Orbit idle phys_footprint at 1,000 rows vs 100,000 rows
# (B10_scale_footprint_delta_mb <= 2.0 MiB in bench/budgets.json) using interleaved
# fresh launches of signed Release /Applications/Orbit.app against fresh disposable
# synthetic stores.
#
# Quit any running Orbit instance first, ensure AC power, and run from the repo root:
#   scripts/scale-footprint.sh --owner-run > "$HOME/Projects/orbit-work/orbit-b10.json"
# Record the installed build SHA separately. Output is shape-only JSON.

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 -IB "$HERE/day_guard.py" none "$@"
exec python3 -B "$HERE/scale_footprint.py" "$@"

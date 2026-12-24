#!/bin/bash
# Owner only. This replaces the real clipboard with synthetic PNGs and leaves the last one there.
# For each run, use scripts/bench-seed.sh --db to seed a fresh scratch store and launch one signed
# Release /Applications/Orbit.app with -OrbitBenchHooks YES -OrbitStoreDirectory pointing to it. Let Orbit idle for 120 s
# on AC. The pointer twitches by itself, which needs Accessibility for the terminal. Hands off keyboard, pointer and
# clipboard. Run from the repository root:
#   scripts/burst-footprint.sh --owner-run > "$HOME/Projects/orbit-work/orbit-b03.json"
# Add --b1-median-mib "$B1_MEDIAN_MIB" to compare against the measured loaded-fixture B1 median.
# Record the installed build SHA separately.

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 -IB "$HERE/day_guard.py" one "$@"
exec python3 -B "$HERE/burst_footprint.py" "$@"

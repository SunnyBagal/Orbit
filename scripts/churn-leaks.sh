#!/bin/bash
# Owner only. This drives the real keyboard shortcut, pointer, and scroll wheel.
# Start one signed Release /Applications/Orbit.app using a fresh synthetic store
# from scripts/bench-seed.sh --db, with -OrbitBenchHooks YES -OrbitStoreDirectory "$fixture_store".
# Enable Open on Hover for the test display and grant the terminal Accessibility.
# Let Orbit idle for 120 s on AC. Start with panels closed and leave input alone.
# Run from the repository root with the measured loaded-fixture B1 median:
#   scripts/churn-leaks.sh --owner-run --b1-median-mib "$B1_MEDIAN_MIB" > "$HOME/Projects/orbit-work/orbit-b02-b12.json"
# Record the installed build SHA separately. The script keeps no raw leaks output.

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 -IB "$HERE/day_guard.py" one "$@"
exec python3 -B "$HERE/churn_leaks.py" "$@"

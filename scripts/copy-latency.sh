#!/bin/bash
# Owner only. See docs/owner-runbook.md (B09 copy-to-visible latency).
# Measures copy-to-visible latency for synthetic text and PNG image copies against
# a running signed Release /Applications/Orbit.app pointed at a disposable synthetic
# store (-OrbitBenchHooks YES -OrbitStoreDirectory "$fixture_store"), verifying B9_copy_to_visible_s
# (<= 1.0 s while HIDIdleTime < 60 s).
#
# Run from the repository root with both panels closed:
#   scripts/copy-latency.sh --owner-run --store-dir "$fixture_store" > "$HOME/Projects/orbit-work/orbit-b09.json"
# Record the installed build SHA separately. Output is shape-only JSON.

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 -IB "$HERE/day_guard.py" one "$@"
exec python3 -B "$HERE/copy_latency.py" "$@"

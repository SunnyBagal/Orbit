#!/bin/bash
set -euo pipefail

# Summarize Orbit shadow-week per-type pasteboard read durations from macOS unified logs
# (SPEC.md:195, 218, 459). Prints paste-safe, shape-only JSON (UTI and ms stats only).
#
# Examples:
#   scripts/read-timings-report.sh --last 7d
#   scripts/read-timings-report.sh --last 24h --slow-ms 50
#   scripts/read-timings-report.sh --input "$HOME/Projects/orbit-work/orbit-capture.ndjson"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$SCRIPT_DIR/read_timings_report.py" "$@"

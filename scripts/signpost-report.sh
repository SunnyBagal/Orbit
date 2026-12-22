#!/bin/bash
set -euo pipefail

# Owner recording command, with the signed Release build running from /Applications:
#   xcrun xctrace record --instrument os_signpost --attach Orbit --output orbit-signposts.trace
# Run the workload, then press Ctrl-C to save the trace. Keep the trace and export local.
#   xcrun xctrace export --input orbit-signposts.trace \
#     --xpath '/trace-toc/run[@number="1"]/data/table[@schema="os-signpost"]' \
#     --output orbit-signposts.xml
#   scripts/signpost-report.sh orbit-signposts.xml --build-sha SHA --count-rows-of PID
# PID is the Orbit that was recorded, still running: the script counts its rows itself. With
# --store-rows ROWS instead, the report says the number was typed by hand.
# Exits 0 only when B04 to B08 each have at least 100 samples and are within budget, B07 ran on
# 100,000 rows, and scripts/owner-session.sh built the app and recorded the trace in one session
# (--build-record). With --build-sha the build is only stated by you: the best result is NOT PROVEN, exit 3.
# Failed, unfinished and untagged intervals count as slow; superseded, cancelled, capture-wait and
# copy-only ones count as slow when they took longer than the interval's limit.
# B05 compares visible hover opens and B07 compares shown search results. Other outcomes still appear in the report.
# B06 compares completed VisibleThumbnails intervals.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 -B "$SCRIPT_DIR/signpost_report.py" "$@"

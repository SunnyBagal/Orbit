#!/bin/bash
# Owner preflight before docs/owner-runbook.md. Read-only and shape-only: checks the installed
# /Applications/Orbit.app (signature, bundle ID, OrbitSupportsRetentionCheck), the power source,
# the running Orbit process, the data folder's mode, Spotlight marker and Time Machine exclusion
# (metadata only; the database is never opened), and the mem-gate.sh issue 124 placeholder.
# Never looks at Maccy. Exit 0 when no check fails (warnings allowed), 1 when any fails.
# Usage: scripts/preflight-check.sh [--json]

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 -I "$HERE/preflight_check.py" "$@"

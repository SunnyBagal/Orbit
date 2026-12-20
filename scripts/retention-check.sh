#!/bin/bash
# Owner only. See docs/owner-runbook.md, Step 3D.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 -B "$HERE/retention_check.py" "$@"

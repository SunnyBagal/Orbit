#!/bin/bash
# Owner only. The speed, memory and battery checks (B01 to B13), one command per step.
#   scripts/test-day.sh                        lists the steps; starts nothing
#   scripts/test-day.sh step 4 --owner-run     runs one step, or goes on with it after a stop
#   scripts/test-day.sh table                  the results so far against bench/budgets.json
# See docs/owner-runbook.md, "The day of the checks".

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 -B "$HERE/day_steps.py" "$@"

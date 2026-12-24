#!/bin/bash
# Owner only. Two helpers for the checks by hand (docs/hand-checks.md), on the test copy of Orbit only.
#   scripts/hand-check.sh private --owner-run   A023: puts six made-up texts on the clipboard and counts what was kept
#   scripts/hand-check.sh views                 A028: counts the rows and pictures the open test copy holds in memory

set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 -B "$HERE/hand_check.py" "$@"

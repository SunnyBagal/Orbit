#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec swift run --quiet --package-path "$ROOT/Packages/ClipCore" --configuration release clipcore-ingest \
  --bench-seed --workload "$ROOT/bench/workload/fixture-v1.json" "$@"

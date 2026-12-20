#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
umask 077
WORK="$(python3 -IB "$ROOT/scripts/orbit_work.py" bench-seed "$@")"
[[ "$WORK" == "$HOME/Projects/orbit-work/builds/bench-seed-"* && -d "$WORK/tmp" \
   && "$(cd -P "$WORK/tmp" && pwd -P)" == "$WORK/tmp" ]] || exit 1
export TMPDIR="$WORK/tmp/" TMP="$WORK/tmp" TEMP="$WORK/tmp"
export CLANG_MODULE_CACHE_PATH="$WORK/clang" SWIFTPM_MODULECACHE_OVERRIDE="$WORK/swift"
# Only the new database is retained. SwiftPM state belongs to this invocation.
trap 'rm -rf -- "$WORK"' EXIT
swift run --quiet --scratch-path "$WORK/build" --cache-path "$WORK/cache" \
  --config-path "$WORK/config" --security-path "$WORK/security" --package-path "$ROOT/Packages/ClipCore" --configuration release clipcore-ingest \
  --bench-seed --workload "$ROOT/bench/workload/fixture-v1.json" "$@"

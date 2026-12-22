#!/usr/bin/env bash
# Owner-only acceptance run against the test copy of Orbit (issue 138), never the installed app.
# Make the copy first: scripts/prepare_test_copy.py.
# Agents never run this: it needs Accessibility and drives the real desktop.
# Prerequisites and what it does: tools/acceptance-driver/README.md.
# Usage: tools/acceptance-driver/run.sh --owner-run [driver options, e.g. --only A004]
set -euo pipefail
umask 077

if [[ "${1:-}" != --owner-run ]]; then
  echo "Nothing was started. This run takes over your keyboard, pointer and clipboard, and quits and reopens the test copy of Orbit." >&2
  echo "When you're ready: tools/acceptance-driver/run.sh --owner-run [driver options]" >&2
  exit 2
fi
shift
for option in "$@"; do
  case "$option" in
    --out|--out=*|--revision|--revision=*|--owner-run|--owner-run=*)
      echo "The start flag, results directory and revision are set by the wrapper." >&2
      exit 2 ;;
  esac
done

HERE="$(cd "$(dirname "$0")" && pwd)"
echo "Drives the real desktop: hands off the keyboard, pointer and clipboard until it ends. Ctrl-C stops it." >&2
WORK="$(python3 -IB "$HERE/../../scripts/orbit_work.py" acceptance)"
[[ "$WORK" == "$HOME/Projects/orbit-work/builds/acceptance-"* && -d "$WORK/tmp" \
   && "$(cd -P "$WORK/tmp" && pwd -P)" == "$WORK/tmp" ]] || exit 1
export TMPDIR="$WORK/tmp/" TMP="$WORK/tmp" TEMP="$WORK/tmp"
export CLANG_MODULE_CACHE_PATH="$WORK/clang" SWIFTPM_MODULECACHE_OVERRIDE="$WORK/swift"
OUT="$WORK/results"
mkdir "$OUT"
echo "Results folder: $OUT" >&2
# The results stay. The build and temporary files belong to this run only.
trap 'rm -rf -- "$WORK/build" "$WORK/cache" "$WORK/config" "$WORK/security" "$WORK/clang" "$WORK/swift" "$WORK/tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

BUILD=(swift build -c release --package-path "$HERE" --scratch-path "$WORK/build" --cache-path "$WORK/cache"
  --config-path "$WORK/config" --security-path "$WORK/security")
if ! "${BUILD[@]}" > "$OUT/build.log" 2>&1; then
  echo "Abort: the driver did not build; see $OUT/build.log" >&2
  exit 1
fi
BIN="$("${BUILD[@]}" --show-bin-path)/orbit-acceptance"
REV="$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || printf '?')"
"$BIN" --owner-run --out "$OUT" --revision "$REV" "$@"

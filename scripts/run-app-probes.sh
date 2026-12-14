#!/usr/bin/env bash
# Builds and runs the standalone AppKit probes in App/Tests/*AppProbe.swift.
#
# Each probe has its own @main and uses App/Sources' internal types, so it is compiled into
# one module with those sources. The build happens in a generated SwiftPM package: one
# executable target per probe, App sources symlinked in, OrbitApp.swift copied without its
# @main, ClipCore as a path dependency and KeyboardShortcuts at project.yml's pin. The package
# and its build are cached in $TMPDIR/orbit-app-probes-cache (or $ORBIT_PROBE_CACHE) and
# reused by later runs. Nothing is written inside the checkout; the run's own temp directory
# is removed on exit.
#
# Usage: scripts/run-app-probes.sh [--list] [--filter <text>] [--keep]
#   --list           print the probe names and exit
#   --filter <text>  run only probes whose name contains <text> (case-sensitive)
#   --keep           keep this run's temp directory and print its path (the build cache stays)
set -euo pipefail

usage() {
  sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
}

LIST=0
KEEP=0
FILTER=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --list) LIST=1 ;;
    --keep) KEEP=1 ;;
    --filter)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "run-app-probes: --filter needs a value" >&2; exit 2; }
      FILTER="$2"; shift ;;
    --filter=*)
      FILTER="${1#--filter=}"
      [ -n "$FILTER" ] || { echo "run-app-probes: --filter needs a value" >&2; exit 2; } ;;
    -h|--help) usage; exit 0 ;;
    *) echo "run-app-probes: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_SOURCES="$ROOT/App/Sources"
PROBE_DIR="$ROOT/App/Tests"

PROBES=()
for file in "$PROBE_DIR"/*AppProbe.swift; do
  [ -e "$file" ] || continue
  name="$(basename "$file" .swift)"
  case "$name" in *"$FILTER"*) PROBES+=("$name") ;; esac
done

if [ "${#PROBES[@]}" -eq 0 ]; then
  if [ -n "$FILTER" ]; then
    echo "run-app-probes: no probe name contains '$FILTER' (see --list)" >&2
  else
    echo "run-app-probes: no probes found in App/Tests" >&2
  fi
  exit 1
fi

if [ "$LIST" -eq 1 ]; then
  printf '%s\n' "${PROBES[@]}"
  exit 0
fi

# The app's KeyboardShortcuts pin, read from project.yml so the two can't drift.
KS_VERSION="$(awk '/^  KeyboardShortcuts:/{f=1; next} f && /exactVersion:/{gsub(/[" ]/, "", $2); print $2; exit}' \
  "$ROOT/project.yml")"
[ -n "$KS_VERSION" ] || { echo "run-app-probes: no KeyboardShortcuts exactVersion in project.yml" >&2; exit 1; }

# RUN is this run's own folder: the probes' working directory, removed on exit.
# The package and its build live in one shared cache folder that every run reuses, so a run
# rebuilds only what changed and there is a single build on disk however many runs happen.
# A symlink whose target is the owner's PID locks the cache. If a live run holds it, this
# run builds in a private folder under RUN instead. A lock left by a killed run is taken over.
CACHE="${ORBIT_PROBE_CACHE:-${TMPDIR:-/tmp}/orbit-app-probes-cache}"
LOCK="$CACHE.lock"
RUN="$(mktemp -d "${TMPDIR:-/tmp}/orbit-app-probes.XXXXXXXX")"
OWN_LOCK=0
take_lock() {
  ln -s "$$" "$LOCK" 2>/dev/null && return 0
  local holder
  holder="$(readlink "$LOCK" 2>/dev/null || true)"
  if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then return 1; fi
  rm -f -- "$LOCK"
  ln -s "$$" "$LOCK" 2>/dev/null
}
if take_lock; then
  OWN_LOCK=1
  WORK="$CACHE"
else
  echo "run-app-probes: build cache in use by PID $(readlink "$LOCK" 2>/dev/null || echo '?'); building privately"
  WORK="$RUN/private"
fi
cleanup() {
  if [ "$OWN_LOCK" -eq 1 ] && [ "$(readlink "$LOCK" 2>/dev/null)" = "$$" ]; then rm -f -- "$LOCK"; fi
  if [ "$KEEP" -eq 1 ]; then echo "Kept: $RUN (build: $WORK)"; else rm -rf -- "$RUN"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Write a generated file only when its content changes, so the build stays incremental.
put_file() { # put_file <tmp> <dest>
  if cmp -s "$1" "$2"; then rm -f -- "$1"; else mv -f -- "$1" "$2"; fi
}
put_link() { # put_link <target> <link>
  [ -L "$2" ] && [ "$(readlink "$2")" = "$1" ] && return 0
  rm -f -- "$2"
  ln -s "$1" "$2"
}

PKG="$WORK/package"
mkdir -p "$PKG/Sources"
# Drop probe targets this run doesn't build (a filter, or a probe that was removed).
for existing in "$PKG/Sources"/*; do
  [ -e "$existing" ] || continue
  case " ${PROBES[*]} " in *" $(basename "$existing") "*) ;; *) rm -rf -- "$existing" ;; esac
done
TARGETS=""
for probe in "${PROBES[@]}"; do
  dir="$PKG/Sources/$probe"
  mkdir -p "$dir"
  expected=" $probe.swift "
  for source in "$APP_SOURCES"/*.swift; do
    name="$(basename "$source")"
    expected="$expected$name "
    if [ "$name" = "OrbitApp.swift" ]; then
      # Only one @main per module: the probe's. Drop the app's attribute line.
      grep -v '^@main[[:space:]]*$' "$source" > "$dir/.OrbitApp.swift.tmp"
      put_file "$dir/.OrbitApp.swift.tmp" "$dir/OrbitApp.swift"
    else
      put_link "$source" "$dir/$name"
    fi
  done
  put_link "$PROBE_DIR/$probe.swift" "$dir/$probe.swift"
  # Remove files for app sources that no longer exist.
  for existing in "$dir"/*; do
    [ -e "$existing" ] || [ -L "$existing" ] || continue
    case "$expected" in *" $(basename "$existing") "*) ;; *) rm -f -- "$existing" ;; esac
  done
  TARGETS="$TARGETS
    .executableTarget(name: \"$probe\", dependencies: [
      .product(name: \"ClipCore\", package: \"ClipCore\"),
      .product(name: \"ClipCoreTestSupport\", package: \"ClipCore\"),
      .product(name: \"KeyboardShortcuts\", package: \"KeyboardShortcuts\"),
    ]),"
done

cat > "$PKG/.Package.swift.tmp" <<EOF
// swift-tools-version: 6.0
// Generated by scripts/run-app-probes.sh. Disposable.
import PackageDescription

let package = Package(
  name: "OrbitAppProbes",
  platforms: [.macOS(.v15)],
  dependencies: [
    .package(name: "ClipCore", path: "$ROOT/Packages/ClipCore"),
    .package(url: "https://github.com/sindresorhus/KeyboardShortcuts.git", exact: "$KS_VERSION"),
  ],
  targets: [$TARGETS
  ]
)
EOF
put_file "$PKG/.Package.swift.tmp" "$PKG/Package.swift"

echo "Building ${#PROBES[@]} probe(s) in $WORK"
if ! swift build --package-path "$PKG" --scratch-path "$WORK/build" -c debug; then
  echo "run-app-probes: build failed" >&2
  exit 1
fi
BIN="$(swift build --package-path "$PKG" --scratch-path "$WORK/build" -c debug --show-bin-path)"

FAILED=()
for probe in "${PROBES[@]}"; do
  echo "== $probe"
  # Run from this run's own folder so nothing a probe writes lands in the checkout or the cache.
  if (cd "$RUN" && "$BIN/$probe"); then
    echo "PASS $probe"
  else
    echo "FAIL $probe (exit $?)"
    FAILED+=("$probe")
  fi
done

echo
echo "$(( ${#PROBES[@]} - ${#FAILED[@]} ))/${#PROBES[@]} probes passed."
if [ "${#FAILED[@]}" -gt 0 ]; then
  printf 'Failed: %s\n' "${FAILED[@]}"
  exit 1
fi

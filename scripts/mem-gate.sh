#!/usr/bin/env bash
# OWNER-PROTECTED (CLAUDE.md): agents may not edit this file, bench/workload/ or
# bench/budgets.json without the owner's approval.
#
# Memory/CPU gate, following the honest-memory-benchmarking protocol (SPEC.md,
# "Budgets and measurement method"):
#   build Release -> install to a vacant /Applications path -> n fresh launches -> per run:
#   120 s idle (B1) -> CPU% + idle wakeups over CPU_SECONDS (B11, pointer still)
#   -> 50 open/close cycles (B2 workload) -> 90 s settle (B2) -> footprint peak
#   -> quit. Writes raw per-run JSON (git-ignored) and a committed summary
#   (median, min, max, n), then checks budgets.
#
# Usage:
#   scripts/mem-gate.sh --owner-run --mode shell [--runs 5] [--cpu-seconds 600]
#       Empty-shell baseline. Records results; no budget check.
#   scripts/mem-gate.sh --owner-run --mode full  [--runs 5] [--cpu-seconds 600]
#   Without --owner-run it says what it would do and stops. It never quits an Orbit it
#   didn't start and never replaces an installed one: it refuses instead.
#   Add --allow-battery to run on battery (recorded; results not comparable to AC runs).
#   Runs on AC power by default for comparability (SPEC.md; budgets.json "_power").
#       Fixture-loaded build vs bench/budgets.json. Exit 1 on any failure,
#       including metrics that can't be measured yet.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE="" RUNS=5 CPU_SECONDS=600 CYCLES=50 ALLOW_BATTERY=0 OWNER_RUN=0
IDLE_SECONDS="${ORBIT_GATE_IDLE_SECONDS:-120}"   # override only for smoke tests
SETTLE_SECONDS="${ORBIT_GATE_SETTLE_SECONDS:-90}"
while [ $# -gt 0 ]; do
  case "$1" in
    --mode) MODE="$2"; shift 2 ;;
    --runs) RUNS="$2"; shift 2 ;;
    --cpu-seconds) CPU_SECONDS="$2"; shift 2 ;;
    --allow-battery) ALLOW_BATTERY=1; shift ;;
    --owner-run) OWNER_RUN=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ "$MODE" = shell ] || [ "$MODE" = full ] || { echo "usage: $0 --owner-run --mode shell|full [--runs N] [--cpu-seconds S]" >&2; exit 2; }

INSTALLED="/Applications/Orbit.app"

# --- the owner's Orbit is never stopped or replaced ---
if [ "$OWNER_RUN" != 1 ]; then
  cat >&2 <<TXT
mem-gate: nothing was started. With --owner-run it will:
  - build Orbit and install it to $INSTALLED (this path must be empty; the build stays there afterwards)
  - open and quit that build $RUNS times, and open and close its panels $CYCLES times in each run
  - quit nothing it didn't start: quit your own Orbit and move it out of /Applications first
TXT
  exit 2
fi
require_vacant() {  # no Orbit of any kind runs; an uncertain answer counts as running
  local code=0
  pgrep -x Orbit >/dev/null || code=$?
  [ "$code" = 1 ] || { echo "mem-gate: an Orbit is running, or that can't be checked. Quit it yourself first." >&2; exit 2; }
}
require_free_path() {
  if [ -e "$INSTALLED" ] || [ -L "$INSTALLED" ]; then
    echo "mem-gate: $INSTALLED exists. Move it away yourself first; nothing was replaced." >&2; exit 2
  fi
}
require_vacant
require_free_path

SHA="$(git -C "$ROOT" rev-parse --short HEAD)"
DIRTY="$(git -C "$ROOT" status --porcelain | grep -qv '^??' && echo "-dirty" || true)"
RAW="$ROOT/bench/results/raw"
mkdir -p "$RAW"
log() { printf '[mem-gate %s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }

# --- power: AC required unless explicitly allowed ---
POWER_SOURCE="$(pmset -g batt | head -1 | sed -E "s/.*'(.*)'.*/\1/")"
if [ "$POWER_SOURCE" != "AC Power" ] && [ "$ALLOW_BATTERY" != 1 ]; then
  echo "mem-gate: on '$POWER_SOURCE'. Connect AC power, or pass --allow-battery (recorded; not comparable)." >&2
  exit 2
fi

# --- environment (recorded, not controlled) ---
ENV_JSON=$(python3 -I - "$SHA$DIRTY" "$MODE" "$RUNS" "$CPU_SECONDS" "$POWER_SOURCE" "$ALLOW_BATTERY" <<'PY'
import json, platform, subprocess, sys
def sh(*a):
    try: return subprocess.run(a, capture_output=True, text=True).stdout.strip()
    except Exception: return ""
print(json.dumps({
  "git": sys.argv[1], "mode": sys.argv[2], "runs": int(sys.argv[3]), "cpu_seconds": int(sys.argv[4]),
  "machine": sh("sysctl", "-n", "hw.model"),
  "macos": sh("sw_vers", "-productVersion") + " (" + sh("sw_vers", "-buildVersion") + ")",
  "xcode": " ".join(sh("xcodebuild", "-version").split()),
  "power_source": sys.argv[5],
  "battery_allowed": sys.argv[6] == "1",
}))
PY
)

# --- build and install ---
mkdir -p "$HOME/Projects/orbit-work/builds"
BUILD_ROOT="$(mktemp -d "$HOME/Projects/orbit-work/builds/mem-gate-build.XXXXXX")"
log "building Release ($SHA$DIRTY)"
( cd "$ROOT" && xcodegen generate >/dev/null && \
  xcodebuild -project Orbit.xcodeproj -scheme Orbit -configuration Release \
    -derivedDataPath "$BUILD_ROOT/DerivedData" build >/dev/null )
BUILT="$BUILD_ROOT/DerivedData/Build/Products/Release/Orbit.app"
codesign --verify --strict "$BUILT"

orbit_pids() { pgrep -f "^$INSTALLED/Contents/MacOS/Orbit" || true; }
pid=""
stop_ours() {  # only the process this script started, and only while it is still that process
  if [ -n "$pid" ] && orbit_pids | grep -Fxq "$pid"; then
    kill "$pid"
    for _ in $(seq 1 50); do orbit_pids | grep -Fxq "$pid" || break; sleep 0.2; done
  fi
  pid=""
}
trap stop_ours EXIT
require_vacant
require_free_path
log "installing to $INSTALLED"
mkdir "$INSTALLED"
ditto "$BUILT" "$INSTALLED"

# --- helpers ---
footprint_mb() {  # prints "<current_mb> <peak_mb>"
  footprint -p "$1" --format bytes 2>/dev/null | python3 -I -c '
import re, sys
text = sys.stdin.read()
def mb(key):
    m = re.search(key + r":\s*(\d+)\s*B\b", text)
    return str(round(int(m.group(1)) / 1048576, 2)) if m else "null"
print(mb("phys_footprint"), mb("phys_footprint_peak"))'
}
idle_wakeups() { top -l 1 -pid "$1" -stats idlew 2>/dev/null | tail -1 | tr -dc '0-9'; }
cpu_seconds() {  # cumulative user+sys CPU seconds of the process
  ps -o time= -p "$1" | python3 -I -c '
import sys
t = sys.stdin.read().strip()
parts = [float(p) for p in t.replace("-", ":").split(":")]
s = 0.0
for p in parts: s = s * 60 + p
print(s)'
}
hid_idle_s() {  # seconds since last keyboard/mouse input (detects pointer activity during samples)
  ioreg -c IOHIDSystem | awk '/HIDIdleTime/ && !done {print int($NF/1000000000); done=1}'
}
toggle() {
  osascript -l JavaScript -e 'ObjC.import("Foundation");
    $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(
      "com.sunnybagal.orbit.bench.toggle", $(), $(), true)' >/dev/null
}

# --- runs ---
for run in $(seq 1 "$RUNS"); do
  log "run $run/$RUNS: launch"
  require_vacant
  if [ "$MODE" = full ]; then
    fixture_root="$(mktemp -d "$HOME/Projects/orbit-work/builds/mem-gate.XXXXXX")"
    fixture_store="$fixture_root/store"
    "$ROOT/scripts/bench-seed.sh" --db "$fixture_store"
    require_vacant  # the seeding takes a while: an Orbit opened meanwhile isn't ours
    open -n -g "$INSTALLED" --args -OrbitBenchHooks YES -OrbitStoreDirectory "$fixture_store"
  else
    open -n -g "$INSTALLED" --args -OrbitBenchHooks YES
  fi
  pid=""
  for _ in $(seq 1 50); do pid="$(orbit_pids | head -1)"; [ -n "$pid" ] && break; sleep 0.2; done
  [ -n "$pid" ] || { echo "Orbit did not start" >&2; exit 1; }

  log "run $run: idle ${IDLE_SECONDS}s"
  sleep "$IDLE_SECONDS"
  read -r idle_mb _ <<<"$(footprint_mb "$pid")"

  log "run $run: CPU/wakeups over ${CPU_SECONDS}s (pointer should stay still)"
  cpu0=$(cpu_seconds "$pid"); w0=$(idle_wakeups "$pid"); t0=$(date +%s)
  sleep "$CPU_SECONDS"
  cpu1=$(cpu_seconds "$pid"); w1=$(idle_wakeups "$pid"); t1=$(date +%s)
  hid_idle_end=$(hid_idle_s)

  log "run $run: $CYCLES open/close cycles"
  for _ in $(seq 1 "$CYCLES"); do toggle; sleep 0.1; toggle; sleep 0.1; done

  log "run $run: settle ${SETTLE_SECONDS}s"
  sleep "$SETTLE_SECONDS"
  read -r after_mb peak_mb <<<"$(footprint_mb "$pid")"
  stop_ours; sleep 1
  if [ "$MODE" = full ]; then rm -rf -- "$fixture_root"; fi

  python3 -I - "$RAW/$SHA$DIRTY-$MODE-run$run.json" <<PY
import json, sys
dt = $t1 - $t0
json.dump({
  "run": $run,
  "idle_footprint_mb": $idle_mb,
  "after_use_footprint_mb": $after_mb,
  "peak_footprint_mb": $peak_mb,
  "cpu_percent_pointer_still": round(100 * ($cpu1 - $cpu0) / dt, 4),
  "idle_wakeups_per_sec": round(($w1 - $w0) / dt, 3),
  "sample_seconds": dt,
  "hid_idle_seconds_at_end": $hid_idle_end,
}, open(sys.argv[1], "w"), indent=2)
PY
  log "run $run: idle=${idle_mb}MB after=${after_mb}MB peak=${peak_mb}MB"
done

# --- summary ---
SUMMARY="$ROOT/bench/results/$SHA$DIRTY-$MODE.json"
python3 -I - "$RAW" "$SHA$DIRTY-$MODE" "$SUMMARY" "$ENV_JSON" <<'PY'
import glob, json, statistics, sys
raw, prefix, out, env = sys.argv[1], sys.argv[2], sys.argv[3], json.loads(sys.argv[4])
runs = [json.load(open(p)) for p in sorted(glob.glob(f"{raw}/{prefix}-run*.json"))]
metrics = {}
for key in ["idle_footprint_mb", "after_use_footprint_mb", "peak_footprint_mb",
            "cpu_percent_pointer_still", "idle_wakeups_per_sec"]:
    values = [r[key] for r in runs if r.get(key) is not None]
    metrics[key] = {"median": statistics.median(values), "min": min(values), "max": max(values), "n": len(values)} if values else None
summary = {"environment": env, "metrics": metrics,
           "hid_idle_seconds_at_end": [r["hid_idle_seconds_at_end"] for r in runs],
           "not_measured": ["B4-B8 latencies (need os_signpost instrumentation)", "B11 pointer-moving CPU (needs synthetic mouse input)", "B3/B10/B12/B13 (need features)"]}
json.dump(summary, open(out, "w"), indent=2)
print(json.dumps(summary["metrics"], indent=2))
PY
log "summary: ${SUMMARY#$ROOT/}"
if [ "$MODE" = full ]; then
  log "full mode: budgets not checked and B3-B10, B12, B13 not measured here; compare the summary with bench/budgets.json"
  exit 1
fi

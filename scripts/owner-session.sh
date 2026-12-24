#!/usr/bin/env bash
# Owner only. Guided one-sitting release-readiness session for /Applications/Orbit.app.
#
# Walks the owner through every check that only the owner can run on a signed Release build:
#   1. build       - Build & install signed Release /Applications/Orbit.app (Step 0)
#   2. preflight   - Read-only preflight check (scripts/preflight-check.sh)
#   3. signposts   - xctrace os_signpost recording + scripts/signpost-report.sh (B04 to B08)
#   4. paste       - Live paste trials via scripts/paste-trials.sh (B08 50/50 pastes + issue 30)
#   5. b09         - Copy-to-visible latency on a disposable store via scripts/copy-latency.sh (B09)
#   6. b11         - Pointer-moving CPU and active vs idle wakeups via scripts/cpu-wakeups.sh (B11)
#   7. delete-quit - Guided Step 5 deletion, 5 s Library undo toast, and quit checklist
#
# Each live session gets a fresh directory under ~/Projects/orbit-work/builds.
# Keep raw traces local and review shape-only summaries before sharing them.
#
# Privacy rule: never enter or paste clipboard content, item titles, window titles, or raw
# traces into GitHub issues or commits. Only calls existing repository scripts; never edits
# features.json, scripts/mem-gate.sh, scripts/ci/, or Maccy.
#
# Usage:
#   scripts/owner-session.sh --dry-run [--only STEPS] [--skip-build] [--allow-battery]
#   scripts/owner-session.sh [--only STEPS] [--skip-build --build-sha SHA] [--allow-battery]
#
# Agents MUST run --dry-run only and MUST NOT execute against /Applications/Orbit.app or the real clipboard.

set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

DRY_RUN=0
SKIP_BUILD=0
ALLOW_BATTERY=0
ONLY_STEPS=""
BUILD_SHA=""
# Written only by this session's build step, after it installed what it built.
BUILD_RECORD=""

ALL_STEPS=(build preflight signposts paste b09 b11 delete-quit)

usage() {
  cat <<'EOF'
Usage: scripts/owner-session.sh [OPTIONS]

Guided one-sitting release-readiness verification for signed /Applications/Orbit.app.

Options:
  --dry-run         Print every step, exact commands, output paths, and features.json
                    ID mappings without executing anything or creating any files.
  --only STEPS      Comma-separated subset of steps to run or preview.
                    Valid steps: build, preflight, signposts, paste, b09, b11, delete-quit
                    paste and delete-quit refuse until they are moved to the test copy.
  --skip-build      Skip step 1 (build) if signed /Applications/Orbit.app is already installed.
  --build-sha SHA   Commit you say the installed app was built from. Only this session's own build
                    step proves the build, so with this the signposts step can't say PASS: it
                    prints "build stated by the owner, not proven" (UNPROVEN at best).
  --allow-battery   Pass --allow-battery to scripts/cpu-wakeups.sh (recorded; battery runs
                    never produce a passing official gate verdict).
  -h, --help        Show this help and exit.

Output paths under ~/Projects/orbit-work/builds/owner-session-<unique>/:
  Shape-only summaries: bench/results/owner-session-<sha>-<timestamp>/
  Raw traces & logs:    bench/results/raw/owner-session-<sha>-<timestamp>/

Privacy:
  Never paste clipboard content, item titles, window titles, or raw .trace/.xml files
  into GitHub issues or commits.
EOF
}

is_valid_step() {
  local needle="$1"
  local s
  for s in "${ALL_STEPS[@]}"; do
    if [[ "$s" == "$needle" ]]; then
      return 0
    fi
  done
  return 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --allow-battery)
      ALLOW_BATTERY=1
      shift
      ;;
    --build-sha)
      BUILD_SHA="${2:-}"
      if [[ ! "$BUILD_SHA" =~ ^[0-9a-f]{7,40}$ ]]; then
        echo "owner-session: --build-sha requires a commit SHA (7 to 40 hex digits)" >&2
        exit 2
      fi
      shift 2
      ;;
    --only)
      if [[ $# -lt 2 || -z "${2:-}" ]]; then
        echo "owner-session: --only requires a comma-separated list of steps" >&2
        exit 2
      fi
      ONLY_STEPS="$2"
      shift 2
      ;;
    --only=*)
      ONLY_STEPS="${1#*=}"
      if [[ -z "$ONLY_STEPS" ]]; then
        echo "owner-session: --only requires a comma-separated list of steps" >&2
        exit 2
      fi
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "owner-session: unknown option: $1" >&2
      echo "Run 'scripts/owner-session.sh --help' for usage." >&2
      exit 2
      ;;
  esac
done

SELECTED_STEPS=()
if [[ -n "$ONLY_STEPS" ]]; then
  IFS=',' read -r -a raw_steps <<< "$ONLY_STEPS"
  for step in "${raw_steps[@]}"; do
    step="${step// /}"
    if [[ -z "$step" ]] || ! is_valid_step "$step"; then
      echo "owner-session: unknown step '$step'. Valid steps: ${ALL_STEPS[*]}" >&2
      exit 2
    fi
    if [[ "$step" == "build" && "$SKIP_BUILD" -eq 1 ]]; then
      continue
    fi
    SELECTED_STEPS+=("$step")
  done
else
  for step in "${ALL_STEPS[@]}"; do
    if [[ "$step" == "build" && "$SKIP_BUILD" -eq 1 ]]; then
      continue
    fi
    SELECTED_STEPS+=("$step")
  done
fi

if [[ ${#SELECTED_STEPS[@]} -eq 0 ]]; then
  echo "owner-session: no steps selected." >&2
  exit 2
fi

if [[ "$DRY_RUN" -eq 0 && ! -t 0 ]]; then
  echo "owner-session: refusing to run non-interactively without --dry-run." >&2
  echo "Use --dry-run to preview steps without touching /Applications/Orbit.app or the clipboard." >&2
  exit 2
fi

cd "$ROOT"

if [[ -n "$BUILD_SHA" ]]; then
  BUILD_SHA="$(git rev-parse --verify --quiet --short "$BUILD_SHA^{commit}")" || {
    echo "owner-session: --build-sha is not a commit in this repository" >&2
    exit 2
  }
fi

GIT_SHA="$(git rev-parse --short HEAD 2>/dev/null || printf 'unknown')"
STAMP="$(date +%Y%m%d-%H%M%S)"
RESULTS_REL="bench/results/owner-session-${GIT_SHA}-${STAMP}"
RAW_REL="bench/results/raw/owner-session-${GIT_SHA}-${STAMP}"
if [[ "$DRY_RUN" == 1 ]]; then
  WORK="$HOME/Projects/orbit-work/builds/owner-session-<unique>"
else
  WORK="$(python3 -IB "$SCRIPT_DIR/orbit_work.py" owner-session)"
  [[ "$WORK" == "$HOME/Projects/orbit-work/builds/owner-session-"* && -d "$WORK/tmp" \
     && "$(cd -P "$WORK/tmp" && pwd -P)" == "$WORK/tmp" ]] || exit 1
  export TMPDIR="$WORK/tmp/" TMP="$WORK/tmp" TEMP="$WORK/tmp"
  export CLANG_MODULE_CACHE_PATH="$WORK/clang" SWIFTPM_MODULECACHE_OVERRIDE="$WORK/swift"
fi
RESULTS_DIR="$WORK/$RESULTS_REL"
RAW_DIR="$WORK/$RAW_REL"

# Track per-step outcomes and output files for the end-of-session summary.
STATUS_build="NOT_SELECTED"
STATUS_preflight="NOT_SELECTED"
STATUS_signposts="NOT_SELECTED"
STATUS_paste="NOT_SELECTED"
STATUS_b09="NOT_SELECTED"
STATUS_b11="NOT_SELECTED"
STATUS_delete_quit="NOT_SELECTED"

OUT_build="(installed /Applications/Orbit.app)"
OUT_preflight="$RESULTS_REL/preflight.json"
OUT_signposts="$RESULTS_REL/signpost-report.md"
OUT_paste="$RESULTS_REL/paste-trials.md"
OUT_b09="$RESULTS_REL/b09-copy-latency.json"
OUT_b11="$RESULTS_REL/b11-cpu-wakeups.json"
OUT_delete_quit="$RESULTS_REL/delete-quit-checklist.json"

set_status() {
  local key="${1//-/_}"
  local val="$2"
  eval "STATUS_${key}=\"\$val\""
}

get_status() {
  local key="${1//-/_}"
  eval "printf '%s' \"\$STATUS_${key}\""
}

get_out() {
  local key="${1//-/_}"
  eval "printf '%s' \"\$OUT_${key}\""
}

step_flips() {
  case "$1" in
    build)       printf 'none (prerequisite for all installed-app A*/B*/D* checks)' ;;
    preflight)   printf 'none (verifies signing, AC power, permissions/metadata)' ;;
    signposts)   printf 'B04, B05, B06, B07, B08 (pair B08 with paste)' ;;
    paste)       printf 'B08 (50/50 pastes, paired with signposts PastePosted p95 <= 30 ms; issue 30)' ;;
    b09)         printf 'B09 (copy-to-visible <= 1.0 s while HIDIdleTime < 60 s)' ;;
    b11)         printf 'B11 (pointer-moving/still CPU and active/idle wakeups on AC)' ;;
    delete-quit) printf 'none directly (clears Step 5 release gate; supports A019/A024/A025)' ;;
  esac
}

step_title() {
  case "$1" in
    build)       printf 'Step 1 [build]: Build and install from HEAD without local signing settings. Use --skip-build for the installed signed app.' ;;
    preflight)   printf 'Step 2 [preflight]: Read-only preflight check' ;;
    signposts)   printf 'Step 3 [signposts]: Signpost latency trace (B04 to B08)' ;;
    paste)       printf 'Step 4 [paste]: Live paste trials (B08 50/50 pastes + issue 30)' ;;
    b09)         printf 'Step 5 [b09]: Copy-to-visible latency on disposable store (B09)' ;;
    b11)         printf 'Step 6 [b11]: Pointer-moving CPU & active/idle wakeups (B11)' ;;
    delete-quit) printf 'Step 7 [delete-quit]: Installed-app deletion, Library undo toast, & quit checks' ;;
  esac
}

ACTIVE_FIXTURE_ROOT=""
BENCH_PID=""
no_orbit() {
  local code=0
  /usr/bin/pgrep -x Orbit >/dev/null || code=$?
  [[ "$code" == 1 ]] && return 0
  echo "Cannot confirm Orbit is closed. Quit it yourself before continuing." >&2
  return 1
}
can_install() {
  no_orbit && [[ ! -e /Applications/Orbit.app && ! -L /Applications/Orbit.app ]]
}
# The one running Orbit from /Applications, or nothing.
installed_pid() {
  local pids
  pids="$(/usr/bin/pgrep -f '^/Applications/Orbit\.app/Contents/MacOS/Orbit( |$)')" || return 1
  [[ "$pids" =~ ^[0-9]+$ ]] && printf '%s' "$pids"
}
# Only the code hash: the rest of codesign's output names the signing identity.
code_hash_of() {
  /usr/bin/codesign -dvvv "$1" 2>&1 | sed -n 's/^CDHash=\([0-9a-f]*\)$/\1/p'
}
installed_code_hash() { code_hash_of /Applications/Orbit.app; }
# The commit this session built and the code hash of what it built, for scripts/signpost_report.py.
# The report compares that hash with the installed app's, so a replaced app doesn't match.
write_build_record() {
  local commit="$1" code_hash
  code_hash="$(code_hash_of "$WORK/source/build/DerivedData/Build/Products/Release/Orbit.app")" && [[ "$commit" =~ ^[0-9a-f]{40}$ && "$code_hash" =~ ^[0-9a-f]+$ ]] || return 1
  (set -o noclobber; printf '{"commit": "%s", "code_hash": "%s"}\n' "$commit" "$code_hash" > "$WORK/build-record.json") || return 1
  BUILD_RECORD="$WORK/build-record.json"
}
bench_running() {
  [[ -n "$BENCH_PID" ]] && jobs -pr | grep -Fxq "$BENCH_PID"
}
cleanup_tmp() {
  if [[ -n "$BENCH_PID" ]]; then
    if bench_running; then
      kill -TERM "$BENCH_PID" || return 1
    elif kill -0 "$BENCH_PID" 2>/dev/null; then
      echo "Cannot verify child. Leaving fixture in place." >&2
      return 1
    fi
    wait "$BENCH_PID" 2>/dev/null || true
    BENCH_PID=""
  fi
  if [[ -n "$ACTIVE_FIXTURE_ROOT" ]]; then
    [[ "$ACTIVE_FIXTURE_ROOT" == "$WORK/tmp/orbit-b09-fixture."* && ! -L "$ACTIVE_FIXTURE_ROOT" ]] || return 1
    rm -rf -- "$ACTIVE_FIXTURE_ROOT" || return 1
    ACTIVE_FIXTURE_ROOT=""
  fi
}
trap cleanup_tmp EXIT
trap 'exit 143' TERM
trap 'exit 129' HUP

print_banner() {
  local mode="INTERACTIVE OWNER RUN"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    mode="DRY RUN (no commands executed, no files created)"
  fi
  cat <<EOF
========================================================================
Orbit Owner Release-Readiness Session — $mode
========================================================================
Commit SHA:      $GIT_SHA (this checkout)
Installed build: ${BUILD_SHA:-not given; the build step or --build-sha names it}
Selected steps:  ${SELECTED_STEPS[*]}
Session root:    $WORK/
Summary output:  $RESULTS_DIR/
Raw artifacts:   $RAW_DIR/

Before approving a step:
  - Build exports HEAD without local signing settings, installs only into an absent path and opens signed Orbit. Use --skip-build for an existing signed app.
  - Paste and delete-quit refuse: they still use your installed Orbit's real history.
  - B09 launches an offscreen child, overwrites the clipboard with synthetic text and PNGs,
    moves the pointer and stops only that child. Quit normal Orbit yourself first.
  - Signposts records running Orbit. B11 moves the pointer.

Privacy reminder:
  - Use synthetic / non-sensitive test copies only.
  - Never paste clipboard content, item titles, window titles, or raw
    .trace/.xml files into GitHub issues or commits.
========================================================================
EOF
}

# Prompt the owner before executing a step. Returns:
#   0 -> run step
#   1 -> skip step
#   2 -> quit session early
prompt_step() {
  local step="$1"
  local reply=""
  printf '\n'
  read -r -p "Run '$step'? [y = run, Enter = skip, q = quit session]: " reply || reply="q"
  case "${reply}" in
    [Rr]|[Yy])    return 0 ;;
    ""|[Ss])      return 1 ;;
    [Qq])         return 2 ;;
    *)
      echo "Unrecognized choice '$reply'; treating as skip."
      return 1
      ;;
  esac
}

print_step_header() {
  local step="$1"
  printf '\n------------------------------------------------------------------------\n'
  printf '%s\n' "$(step_title "$step")"
  printf 'Result file:     %s\n' "$(get_out "$step")"
  printf 'features.json:   %s\n' "$(step_flips "$step")"
  printf '%s\n' '------------------------------------------------------------------------'
}

step_build() {
  print_step_header build
  cat <<EOF
Commands (from docs/owner-runbook.md Step 0):
  git rev-parse --short HEAD
  pmset -g batt | head -1
  # Quit Orbit first. Use --skip-build for an existing installation.
  mkdir "$WORK/source"
  git archive HEAD | tar -xf - -C "$WORK/source"
  cd "$WORK/source"
  xcodegen generate
  xcodebuild -project Orbit.xcodeproj -scheme Orbit -configuration Release \\
    -derivedDataPath build/DerivedData build
  codesign --verify --strict build/DerivedData/Build/Products/Release/Orbit.app
  # Refuse a running Orbit or occupied installation path.
  mkdir /Applications/Orbit.app
  ditto build/DerivedData/Build/Products/Release/Orbit.app /Applications/Orbit.app
  codesign --verify --strict /Applications/Orbit.app
  open /Applications/Orbit.app

Permissions to verify in System Settings -> Privacy & Security:
  - Accessibility: Orbit (/Applications/Orbit.app) and this terminal app
  - Input Monitoring: this terminal app
  - Automation: allow this terminal app to control TextEdit, Safari, and Terminal
EOF

  if [[ "$DRY_RUN" -eq 1 ]]; then
    set_status build "DRY_RUN"
    return 0
  fi

  local rc=0
  prompt_step build || rc=$?
  if [[ "$rc" -eq 1 ]]; then set_status build "SKIPPED"; return 0; fi
  if [[ "$rc" -eq 2 ]]; then set_status build "SKIPPED"; return 99; fi

  # One commit for the whole step, even if HEAD moves meanwhile.
  local commit
  commit="$(git rev-parse --verify HEAD)"
  echo "Build SHA: $(git rev-parse --short "$commit")"
  echo "Power:     $(pmset -g batt | head -1)"
  if can_install && mkdir "$WORK/source" \
    && git archive "$commit" | tar -xf - -C "$WORK/source" \
    && (cd "$WORK/source" && xcodegen generate \
      && xcodebuild -project Orbit.xcodeproj -scheme Orbit -configuration Release \
           -derivedDataPath build/DerivedData build > "$RAW_DIR/xcodebuild-release.log" 2>&1 \
      && codesign --verify --strict build/DerivedData/Build/Products/Release/Orbit.app \
      && can_install && mkdir /Applications/Orbit.app \
      && ditto build/DerivedData/Build/Products/Release/Orbit.app /Applications/Orbit.app \
      && codesign --verify --strict /Applications/Orbit.app \
      && open /Applications/Orbit.app); then
    echo "Installed signed /Applications/Orbit.app (raw build log: $RAW_REL/xcodebuild-release.log)."
    read -r -p "Confirm Accessibility/Input Monitoring/Automation permissions, then press Enter..." _ || true
    BUILD_SHA="$(git rev-parse --short "$commit")"
    write_build_record "$commit" || echo "The build could not be recorded, so the signposts step can't prove it." >&2
    set_status build "PASS"
  else
    echo "FAIL: install requires a vacant path, closed Orbit and a successful signed build. Inspect local log: $RAW_REL/xcodebuild-release.log" >&2
    set_status build "FAIL"
  fi
}

step_preflight() {
  print_step_header preflight
  cat <<EOF
Commands (from docs/owner-runbook.md Step 0.4):
  scripts/preflight-check.sh
  scripts/preflight-check.sh --json > "$RESULTS_REL/preflight.json"
EOF

  if [[ "$DRY_RUN" -eq 1 ]]; then
    set_status preflight "DRY_RUN"
    return 0
  fi

  local rc=0
  prompt_step preflight || rc=$?
  if [[ "$rc" -eq 1 ]]; then set_status preflight "SKIPPED"; return 0; fi
  if [[ "$rc" -eq 2 ]]; then set_status preflight "SKIPPED"; return 99; fi

  if scripts/preflight-check.sh && scripts/preflight-check.sh --json > "$RESULTS_DIR/preflight.json"; then
    set_status preflight "PASS"
  else
    scripts/preflight-check.sh --json > "$RESULTS_DIR/preflight.json" || true
    echo "FAIL: preflight-check.sh reported a failure (see $RESULTS_REL/preflight.json)." >&2
    set_status preflight "FAIL"
  fi
}

step_signposts() {
  print_step_header signposts
  cat <<EOF
First launch the installed app on a seeded 100,000-row store (docs/owner-runbook.md Step 2). B07 needs those rows.

Workload against a scratch TextEdit document (synthetic copies only), at least 100 of each (SPEC.md, "Budgets and measurement method"):
  - B04 (HotkeyPanelsVisible, p95 <= 50 ms): hotkey opens from CLOSED state, then Esc.
  - B05 (HoverPanelsVisible, outcome=visible, p95 <= 50 ms): hover opens on the notch, after one hotkey open.
    A hover that brings back a Workspace section isn't timed, so open Clipboard with the hotkey first.
  - B06 (VisibleThumbnails, p95 <= 100 ms): opens with images in view, left open until they fill.
  - B07 (SearchResultsShown, outcome=shown, p95 <= 50 ms): keystrokes in the search field.
  - B08 (PastePosted, outcome=posted, p95 <= 30 ms): pastes (Return / click / context menu).
  PASS needs all five: an empty, short or slow interval, a smaller store or an unnamed build is a FAIL.
  Failed, unfinished and untagged intervals count as slow. So do superseded, cancelled, capture-wait and
  copy-only ones that took longer than the limit. PASS also needs this session's own build step: with
  --build-sha the build is stated by the owner, not proven, and the best result is UNPROVEN.
  - Press Ctrl-C in this terminal when done recording to stop xctrace and generate the table.

Commands:
  xcrun xctrace record --instrument os_signpost --attach Orbit \\
    --output "$RAW_REL/orbit-signposts.trace"
  xcrun xctrace export --input "$RAW_REL/orbit-signposts.trace" \\
    --xpath '/trace-toc/run[@number="1"]/data/table[@schema="os-signpost"]' \\
    --output "$RAW_REL/orbit-signposts.xml"
  scripts/signpost-report.sh "$RAW_REL/orbit-signposts.xml" --build-record "$WORK/build-record.json" --code-hash CDHASH --count-rows-of PID | tee "$RESULTS_REL/signpost-report.md"
EOF

  if [[ "$DRY_RUN" -eq 1 ]]; then
    set_status signposts "DRY_RUN"
    return 0
  fi

  local rc=0
  prompt_step signposts || rc=$?
  if [[ "$rc" -eq 1 ]]; then set_status signposts "SKIPPED"; return 0; fi
  if [[ "$rc" -eq 2 ]]; then set_status signposts "SKIPPED"; return 99; fi

  # Find out before the workload, not after it, that the trace couldn't pass.
  local pid rows code_hash
  if [[ -z "$BUILD_SHA" ]]; then
    echo "FAIL: name the installed build with --build-sha SHA." >&2
    set_status signposts "FAIL"
    return 0
  fi
  if ! pid="$(installed_pid)" || ! rows="$(scripts/signpost-report.sh --count-rows-of "$pid")" \
      || ! code_hash="$(installed_code_hash)" || [[ -z "$code_hash" ]]; then
    echo "FAIL: need one running, signed /Applications/Orbit.app and its store." >&2
    set_status signposts "FAIL"
    return 0
  fi
  local build=(--build-sha "$BUILD_SHA")
  if [[ -n "$BUILD_RECORD" ]]; then
    build=(--build-record "$BUILD_RECORD")
  else
    echo "Build stated by the owner, not proven: this trace can't give a plain PASS."
  fi
  echo "Installed build $BUILD_SHA, $rows rows in its store."
  if [[ "$rows" -lt 100000 ]]; then
    echo "This store is too small for B07, so this trace can't pass. Press Ctrl-C to stop the session, or record it for the table only."
  fi

  echo "Recording os_signpost attached to Orbit. Perform the workload now, then press Ctrl-C to stop..."
  local path
  for path in "$RAW_DIR/orbit-signposts.trace" "$RAW_DIR/orbit-signposts.xml"; do
    if [[ -e "$path" || -L "$path" ]]; then
      echo "Refusing to replace trace artifacts." >&2
      set_status signposts "FAIL"
      return 0
    fi
  done
  # Ignore SIGINT in the wrapper shell while xctrace handles Ctrl-C cleanly and saves the trace.
  trap ':' INT
  xcrun xctrace record --instrument os_signpost --attach Orbit \
    --output "$RAW_DIR/orbit-signposts.trace" || true
  trap - INT

  if [[ "$(installed_pid)" != "$pid" || "$(installed_code_hash)" != "$code_hash" ]]; then
    echo "FAIL: Orbit quit, relaunched or was replaced while recording." >&2
    set_status signposts "FAIL"
    return 0
  fi

  if [[ ! -e "$RAW_DIR/orbit-signposts.trace" ]]; then
    echo "FAIL: trace bundle not found at $RAW_REL/orbit-signposts.trace" >&2
    set_status signposts "FAIL"
    return 0
  fi

  if xcrun xctrace export --input "$RAW_DIR/orbit-signposts.trace" \
       --xpath '/trace-toc/run[@number="1"]/data/table[@schema="os-signpost"]' \
       --output "$RAW_DIR/orbit-signposts.xml"; then
    scripts/signpost-report.sh "$RAW_DIR/orbit-signposts.xml" "${build[@]}" --code-hash "$code_hash" \
      --count-rows-of "$pid" | tee "$RESULTS_DIR/signpost-report.md" || rc=$?
  else
    rc=1
  fi
  if [[ "$rc" -eq 0 && -n "$BUILD_RECORD" ]]; then
    echo "Saved shape-only Markdown report to $RESULTS_REL/signpost-report.md (raw trace kept local in $RAW_REL/)."
    set_status signposts "PASS"
  elif [[ "$rc" -eq 3 ]]; then
    echo "NOT PROVEN: within budget, but the build is stated by the owner ($RESULTS_REL/signpost-report.md)." >&2
    set_status signposts "UNPROVEN"
  else
    echo "FAIL: the export failed, or the verdict in $RESULTS_REL/signpost-report.md is FAIL." >&2
    set_status signposts "FAIL"
  fi
}

# These steps would fill or delete the history of the Orbit you use. The preview still shows them.
refuse_installed() {
  [[ "$DRY_RUN" -eq 1 ]] && return 1
  echo "Refused: this check still uses your installed Orbit and its real history, so it stays off until it is moved to the test copy." >&2
  set_status "$1" "REFUSED"
}

step_paste() {
  print_step_header paste
  if refuse_installed paste; then return 0; fi
  cat <<EOF
Hands-off rule: leave keyboard, mouse, and clipboard untouched while running (~2 min).
Default runs 17 normal trials/app across TextEdit, Safari, and Terminal + Shift+Return & Cmd+Return (53 trials).

Commands (from docs/owner-runbook.md Step 3A & T90-budgets.md):
  scripts/paste-trials.sh --owner-run
  # Copies shape-only paste-trials.md summary into "$RESULTS_REL/paste-trials.md"
EOF

  if [[ "$DRY_RUN" -eq 1 ]]; then
    set_status paste "DRY_RUN"
    return 0
  fi

  local rc=0
  prompt_step paste || rc=$?
  if [[ "$rc" -eq 1 ]]; then set_status paste "SKIPPED"; return 0; fi
  if [[ "$rc" -eq 2 ]]; then set_status paste "SKIPPED"; return 99; fi

  local out_log="$RAW_DIR/paste-trials-stdout.log"
  local paste_rc=0
  scripts/paste-trials.sh --owner-run 2>&1 | tee "$out_log" || paste_rc=$?
  local md_path
  md_path="$(awk '/^Log: /{sub(/^Log: /,""); print}' "$out_log" | tail -n 1)"
  if [[ "$md_path" == "$HOME/Projects/orbit-work/builds/paste-trials-"*/paste-trials.md && -f "$md_path" && ! -L "$md_path" ]] \
    && cp "$md_path" "$RESULTS_DIR/paste-trials.md"; then
    echo "Copied shape-only paste trials log to $RESULTS_DIR/paste-trials.md."
  else
    paste_rc=1
  fi
  if [[ "$paste_rc" -eq 0 ]]; then
    set_status paste "PASS"
  else
    echo "FAIL: scripts/paste-trials.sh exited with code $paste_rc." >&2
    set_status paste "FAIL"
  fi
}

step_b09() {
  print_step_header b09
  cat <<EOF
Uses a fresh disposable synthetic store (never touches your real Orbit store).
Writes 20 alternating synthetic text and PNG copies while panels stay closed and HIDIdleTime < 60 s.

Commands (from docs/owner-runbook.md Step 3F & T90-budgets.md):
  # Quit Orbit manually. An uncertain process check stops this step.
  fixture_root="\$(mktemp -d "$WORK/tmp/orbit-b09-fixture.XXXXXXXX")"
  fixture_store="\$fixture_root/store"
  scripts/bench-seed.sh --db "\$fixture_store"
  /Applications/Orbit.app/Contents/MacOS/Orbit -OrbitBenchHooks YES -OrbitBenchOffscreen YES -OrbitStoreDirectory "\$fixture_store" &
  scripts/copy-latency.sh --owner-run --store-dir "\$fixture_store" > "$RESULTS_REL/b09-copy-latency.json"
  # Stop only this child and discard its fixture. Reopen normal Orbit yourself before B11.
EOF

  if [[ "$DRY_RUN" -eq 1 ]]; then
    set_status b09 "DRY_RUN"
    return 0
  fi

  local rc=0
  prompt_step b09 || rc=$?
  if [[ "$rc" -eq 1 ]]; then set_status b09 "SKIPPED"; return 0; fi
  if [[ "$rc" -eq 2 ]]; then set_status b09 "SKIPPED"; return 99; fi

  if ! no_orbit || ! ACTIVE_FIXTURE_ROOT="$(mktemp -d "$WORK/tmp/orbit-b09-fixture.XXXXXXXX")"; then
    set_status b09 "FAIL"
    return 0
  fi
  local fixture_store="$ACTIVE_FIXTURE_ROOT/store"

  echo "Seeding disposable synthetic store..."
  if ! scripts/bench-seed.sh --db "$fixture_store" > "$RAW_DIR/b09-seed.log" 2>&1; then
    echo "FAIL: scripts/bench-seed.sh failed (see $RAW_REL/b09-seed.log)." >&2
    cleanup_tmp || exit 1
    set_status b09 "FAIL"
    return 0
  fi

  # Older signed builds silently ignore unknown defaults. Require the bench switch.
  if ! no_orbit || ! codesign --verify --strict /Applications/Orbit.app \
      || ! LC_ALL=C grep -aF 'OrbitBenchOffscreen' /Applications/Orbit.app/Contents/MacOS/Orbit >/dev/null; then
    echo "B09 requires a signed offscreen-capable build and no running Orbit." >&2
    cleanup_tmp || exit 1
    set_status b09 "FAIL"
    return 0
  fi
  /Applications/Orbit.app/Contents/MacOS/Orbit -OrbitBenchHooks YES -OrbitBenchOffscreen YES \
    -OrbitStoreDirectory "$fixture_store" > /dev/null 2>&1 &
  BENCH_PID=$!
  sleep 3
  local b09_rc=0
  bench_running && scripts/copy-latency.sh --owner-run --store-dir "$fixture_store" \
    > "$RESULTS_DIR/b09-copy-latency.json" || b09_rc=$?
  bench_running || b09_rc=1
  cleanup_tmp || exit 1
  echo "Reopen normal Orbit yourself before B11."

  if [[ "$b09_rc" -eq 0 ]]; then
    echo "PASS: B09 within budget (saved to $RESULTS_REL/b09-copy-latency.json)."
    set_status b09 "PASS"
  else
    echo "FAIL: scripts/copy-latency.sh exited $b09_rc (see $RESULTS_REL/b09-copy-latency.json)." >&2
    set_status b09 "FAIL"
  fi
}

step_b11() {
  print_step_header b11
  local b11_cmd="scripts/cpu-wakeups.sh --owner-run"
  if [[ "$ALLOW_BATTERY" -eq 1 ]]; then
    b11_cmd="$b11_cmd --allow-battery"
  fi
  cat <<EOF
Hands-off rule (~21 min on AC power; both panels closed, Open on Hover enabled, terminal Accessibility granted):
  - Phase 1 (10 min): smooth pointer motion well below notch (pointer_moving CPU <= 1.0%, active wakeups <= 2.5/s)
  - Wait >= 62 s undisturbed for HIDIdleTime >= 60 s
  - Phase 2 (10 min): pointer still (pointer_still CPU <= 0.3%, idle wakeups <= 0.6/s)

Command (from docs/owner-runbook.md Step 3E & T90-budgets.md):
  $b11_cmd > "$RESULTS_REL/b11-cpu-wakeups.json"
EOF
  if [[ "$ALLOW_BATTERY" -eq 1 ]]; then
    echo "NOTE: --allow-battery is set; battery results are recorded but never count as a passing gate verdict."
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    set_status b11 "DRY_RUN"
    return 0
  fi

  local rc=0
  prompt_step b11 || rc=$?
  if [[ "$rc" -eq 1 ]]; then set_status b11 "SKIPPED"; return 0; fi
  if [[ "$rc" -eq 2 ]]; then set_status b11 "SKIPPED"; return 99; fi

  local b11_args=(--owner-run)
  if [[ "$ALLOW_BATTERY" -eq 1 ]]; then
    b11_args+=(--allow-battery)
  fi
  local b11_rc=0
  scripts/cpu-wakeups.sh "${b11_args[@]}" > "$RESULTS_DIR/b11-cpu-wakeups.json" || b11_rc=$?
  if [[ "$b11_rc" -eq 0 ]]; then
    echo "PASS: B11 within budget (saved to $RESULTS_REL/b11-cpu-wakeups.json)."
    set_status b11 "PASS"
  else
    echo "FAIL: scripts/cpu-wakeups.sh exited $b11_rc (see $RESULTS_REL/b11-cpu-wakeups.json)." >&2
    set_status b11 "FAIL"
  fi
}

step_delete_quit() {
  print_step_header delete-quit
  if refuse_installed delete-quit; then return 0; fi
  cat <<EOF
Guided manual checklist (from docs/owner-runbook.md Step 5 + Dec 15-17 checks):
  Use a NORMAL launch of signed /Applications/Orbit.app (never -OrbitBenchHooks) with
  TEST-ONLY history and non-sensitive copies (or a separate macOS test account).
  Never enter clipboard text into this prompt — record pass / fail / pending only.

Checklist items:
  1. delete_last_hour_cancel:
       Menu bar -> Delete Last Hour... -> Cancel explains last-copy window & pin preservation; no change.
  2. delete_last_hour_confirm:
       Delete Last Hour... -> Confirm removes unpinned clips last copied in past hour (including
       re-copied older clips), keeps pins & >1 h clips, stays responsive (chunked delete).
  3. single_delete_routes_and_undo:
       Panel context-menu Delete, Cmd+Backspace, and Library Delete/Cmd+Backspace remove rows
       immediately; Library shows 5 s "Deleted" / Undo toast (no dangling "·"); Cmd+Z / Undo
       restores clip; letting 5 s expire or starting a second delete commits permanently; deleted
       text absent from search immediately, after 2-10 s deleted-terms window, and after relaunch.
  4. clear_history_and_clear_all:
       Clear History... Cancel keeps all, Confirm removes unpinned & keeps pins.
       Clear All... Cancel keeps all, Confirm removes everything including pins.
  5. delete_then_immediate_quit:
       With Clear on Quit OFF, trigger panel delete, Cmd+Backspace, Library delete (mid-5 s undo
       window), and confirmed menu delete, then immediately Quit each time; after relaunch each
       requested deletion is complete and absent from search.
  6. clear_on_quit:
       Settings -> "Clear all history when quitting" ON; add pinned + unpinned test clips; Quit
       normally and relaunch -> both gone, zero failure notice; restore Clear on Quit setting.
  7. next_launch_cleanup_notice:
       Only if a genuine storage failure occurred at quit (do NOT induce disk-full/permission
       errors; mark 'pending' if not triggered). Verify category-only text, no clip/path leak.
  8. dec15_17_ui_spotcheck:
       Optional spot-check: Frosted theme in Light & Dark, Settings toolbar window, Library ->
       Settings section bar (Cmd+1..Cmd+5 + Open in Window), About Orbit above Quit, rapid
       back-to-back copies preserved (sealed polls).
EOF

  if [[ "$DRY_RUN" -eq 1 ]]; then
    set_status delete-quit "DRY_RUN"
    return 0
  fi

  local rc=0
  prompt_step delete-quit || rc=$?
  if [[ "$rc" -eq 1 ]]; then set_status delete-quit "SKIPPED"; return 0; fi
  if [[ "$rc" -eq 2 ]]; then set_status delete-quit "SKIPPED"; return 99; fi

  local items=(
    delete_last_hour_cancel
    delete_last_hour_confirm
    single_delete_routes_and_undo
    clear_history_and_clear_all
    delete_then_immediate_quit
    clear_on_quit
    next_launch_cleanup_notice
    dec15_17_ui_spotcheck
  )
  local passed=0 failed=0 pending=0
  local json_entries=""
  local item ans status
  for item in "${items[@]}"; do
    while true; do
      read -r -p "  [$item] result ([p]ass / [f]ail / [u]ntested-pending): " ans || ans="u"
      case "$ans" in
        [Pp]|pass)    status="pass"; passed=$((passed + 1)); break ;;
        [Ff]|fail)    status="fail"; failed=$((failed + 1)); break ;;
        [Uu]|pending|untested|"") status="pending"; pending=$((pending + 1)); break ;;
        *) echo "    Enter p, f, or u." ;;
      esac
    done
    if [[ -n "$json_entries" ]]; then
      json_entries+=","
    fi
    json_entries+=$'\n'"    \"$item\": \"$status\""
  done

  cat > "$RESULTS_DIR/delete-quit-checklist.json" <<EOF
{
  "sha": "$GIT_SHA",
  "recorded_utc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "counts": {
    "pass": $passed,
    "fail": $failed,
    "pending": $pending
  },
  "checks": {$json_entries
  }
}
EOF
  echo "Saved shape-only checklist to $RESULTS_REL/delete-quit-checklist.json (pass=$passed fail=$failed pending=$pending)."
  if [[ "$failed" -gt 0 ]]; then
    set_status delete-quit "FAIL"
  else
    set_status delete-quit "PASS"
  fi
}

render_summary() {
  cat <<EOF

========================================================================
Owner Session Summary (SHA: $GIT_SHA)
Installed build: ${BUILD_SHA:-not given}
========================================================================
Summary dir: $RESULTS_REL/
Raw dir:     $RAW_REL/

EOF
  printf '%-13s %-10s %-30s %s\n' "STEP" "STATUS" "OUTPUT FILE" "FEATURES.JSON IDS"
  printf '%-13s %-10s %-30s %s\n' "----" "------" "-----------" "-----------------"
  local s out short_out
  for s in "${SELECTED_STEPS[@]}"; do
    out="$(get_out "$s")"
    short_out="${out#"$RESULTS_REL/"}"
    printf '%-13s %-10s %-30s %s\n' "$s" "$(get_status "$s")" "$short_out" "$(step_flips "$s")"
  done
  cat <<EOF

B08 passes only when both signposts and paste say PASS for the same installed build.

Remaining owner checks outside this short session (see docs/owner-runbook.md):
  - tools/acceptance-driver/run.sh --owner-run                            -> A001-A028
    (on a test copy, with your Orbit quit: scripts/prepare_test_copy.py;
     A020 on its own: add --only A020 --accessibility-denied)
  - scripts/mem-gate.sh --mode full                                       -> B01
    (read the runbook's 3B first; it always ends with exit 1, because it
     doesn't check the budgets: compare its summary with bench/budgets.json)
  - scripts/churn-leaks.sh --owner-run                                    -> B02, B12
  - scripts/burst-footprint.sh --owner-run                                -> B03
  - scripts/scale-footprint.sh --owner-run, and B04/B07 at both sizes     -> B10
  - scripts/retention-check.sh --owner-run                                -> B13
  - Installed-app drag/drop-to-notch manual checks                        -> D001-D004

Git & privacy note:
  - Both directories are outside Git under $WORK.
  - If copied into the repo, $RAW_REL/ is git-ignored and $RESULTS_REL/ is NOT git-ignored.
  - Keep raw traces local. Review shape-only summaries before sharing.
========================================================================
EOF
}

print_banner

if [[ "$DRY_RUN" -eq 0 ]]; then
  mkdir -p "$RESULTS_DIR" "$RAW_DIR"
fi

for step in "${SELECTED_STEPS[@]}"; do
  rc=0
  case "$step" in
    build)       step_build || rc=$? ;;
    preflight)   step_preflight || rc=$? ;;
    signposts)   step_signposts || rc=$? ;;
    paste)       step_paste || rc=$? ;;
    b09)         step_b09 || rc=$? ;;
    b11)         step_b11 || rc=$? ;;
    delete-quit) step_delete_quit || rc=$? ;;
  esac
  if [[ "$rc" -eq 99 ]]; then
    echo "Session stopped early by owner."
    break
  fi
done

if [[ "$DRY_RUN" -eq 0 ]]; then
  render_summary | tee "$RESULTS_DIR/session-summary.md"
  echo "Session summary written to $RESULTS_DIR/session-summary.md"
else
  render_summary
fi

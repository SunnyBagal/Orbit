#!/usr/bin/env bash
# Walking-skeleton paste trials (until the AcceptanceTests suite exists).
#
# Pastes Orbit's newest item into TextEdit, Safari and Terminal via the real path:
# ⌃⌘V (Orbit hotkey, keyboard mode) → Return (Orbit pastes, no focus-return delay),
# and checks after each trial that exactly one more copy of a synthetic token arrived.
#
# Prerequisites (owner grants these; the script never changes settings):
#   - Orbit (/Applications/Orbit.app) has Accessibility (to post ⌘V)
#   - the app running this script has Accessibility (System Events keystrokes)
#     and Automation for System Events, TextEdit, Safari, Terminal
#   - don't copy anything while it runs (the newest Orbit item must stay the token)
#
# Clipboard hygiene: ONE synthetic copy is made. Every trial re-pastes that same item,
# which Maccy dedups, so Maccy's history isn't flooded.
#
# Usage: scripts/paste-trials.sh [trials-per-app]   (default 17 → 51 total)
set -euo pipefail
N="${1:-17}"
TOKEN="orbit-paste-trial-$(uuidgen | tr -d - | cut -c1-12)"
OUT="$(mktemp -d)"
LOG="$OUT/paste-trials.md"
TERM_FILE="$OUT/terminal.txt"

pgrep -f "^/Applications/Orbit.app/Contents/MacOS/Orbit" >/dev/null || { echo "Orbit is not running" >&2; exit 2; }
printf '%s' "$TOKEN" | pbcopy
sleep 1.5   # > one 0.5 s poll

osa() { osascript -e "$@"; }
trigger() {  # ⌃⌘V opens Orbit in keyboard mode; Return pastes the selected (newest) item
  osa 'tell application "System Events" to key code 9 using {control down, command down}'
  sleep 0.35
  osa 'tell application "System Events" to key code 36'
  sleep 0.45
}
count_in() { python3 -I -c 'import sys; print(sys.stdin.read().count(sys.argv[1]))' "$TOKEN"; }

{
  echo "# Paste trials: walking skeleton"
  echo
  echo "- date: $(date '+%Y-%m-%d %H:%M')"
  echo "- orbit: $(defaults read /Applications/Orbit.app/Contents/Info CFBundleShortVersionString) ($(git rev-parse --short HEAD 2>/dev/null || echo '?'))"
  echo "- macOS: $(sw_vers -productVersion)"
  echo "- path: ⌃⌘V → Return; token is synthetic"
  echo
  echo "| # | App | Expected count | Got | Result |"
  echo "|---|---|---|---|---|"
} > "$LOG"

pass=0 total=0
record() {  # app expected got
  total=$((total + 1))
  local result=FAIL
  [ "$2" = "$3" ] && { result=pass; pass=$((pass + 1)); }
  echo "| $total | $1 | $2 | $3 | $result |" >> "$LOG"
  printf '%3d %-8s expected=%s got=%s %s\n' "$total" "$1" "$2" "$3" "$result"
}

# --- TextEdit ---
osa 'tell application "TextEdit" to activate' -e 'tell application "TextEdit" to make new document'
sleep 1
for i in $(seq 1 "$N"); do
  trigger
  got=$(osa 'tell application "TextEdit" to get text of document 1' | count_in)
  record TextEdit "$i" "$got"
done
osa 'tell application "TextEdit" to close document 1 saving no'

# --- Safari: textarea whose page title is the token count ---
PAGE="data:text/html,<title>0</title><textarea id=t autofocus oninput=\"document.title=t.value.split('$TOKEN').length-1\" style='width:90vw;height:80vh'></textarea>"
osa "tell application \"Safari\" to make new document with properties {URL:\"$PAGE\"}" -e 'tell application "Safari" to activate'
sleep 2
for i in $(seq 1 "$N"); do
  trigger
  got=$(osa 'tell application "Safari" to get name of current tab of front window')
  record Safari "$i" "$got"
done
osa 'tell application "Safari" to close current tab of front window'

# --- Terminal: each paste + newline appends one line to a file ---
: > "$TERM_FILE"
osa "tell application \"Terminal\" to do script \"stty -echo; cat >> '$TERM_FILE'\"" -e 'tell application "Terminal" to activate'
sleep 2
for i in $(seq 1 "$N"); do
  trigger
  osa 'tell application "System Events" to key code 36'   # newline so cat writes the line
  sleep 0.3
  got=$(count_in < "$TERM_FILE")
  record Terminal "$i" "$got"
done
osa 'tell application "System Events" to keystroke "d" using control down'  # EOF ends cat

{
  echo
  echo "**Result: $pass/$total passed.**"
} >> "$LOG"
echo
echo "Result: $pass/$total passed. Log: $LOG"

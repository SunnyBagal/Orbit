#!/bin/bash
# Launch an explicitly supplied build with its original argument vector and streams.
# Only a finite state is published. Orbit never runs commands from a status file.
set -eu
if [[ $# -lt 2 || -z $1 ]]; then
  echo "Usage: scripts/orbit-watch.sh NEW_STATUS_DIRECTORY command [argument ...]" >&2
  exit 64
fi
folder=$1
shift
# A fresh, private directory prevents concurrent builds from sharing a status file.
(umask 077; mkdir -- "$folder")
publish() {
  # A folder with the status file's name would swallow the move and look published.
  [[ ! -d $folder/status.json ]] || return 1
  printf '{"state":"%s"}\n' "$1" > "$folder/.status.new"
  mv -f -- "$folder/.status.new" "$folder/status.json"
}
publish Watching
printf 'In Orbit, choose Watch Status and select %s/status.json\n' "$folder" >&2
result=0
"$@" || result=$?
if [[ $result == 0 ]]; then state=Succeeded; else state=Failed; fi
# The command's own result is what the caller gets, even when its status can't be written.
publish "$state" || echo "Orbit could not be told: $state" >&2
exit "$result"

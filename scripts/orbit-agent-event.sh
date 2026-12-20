#!/bin/bash
# Opt-in signal adapter. Discard hook input and never answer permission prompts.
set -eu
exec </dev/null
umask 077
if [[ $# != 2 || -z $1 || $1 != /* ]]; then
  echo "Usage: orbit-agent-event.sh ABSOLUTE_SESSION_DIRECTORY EVENT" >&2
  exit 64
fi
case "$2" in
  UserPromptSubmit|BeforeAgent|PostToolUse) state=Watching ;;
  PermissionRequest) state="Needs attention" ;;
  Stop|AfterAgent|Interrupt|SessionEnd) state=Stopped ;;
  StopFailure) state=Failed ;;
  *) exit 64 ;;
esac
dir=$1
if [[ ! -e $dir ]]; then mkdir "$dir"; fi
[[ -d $dir && ! -L $dir && -O $dir ]] || exit 73
# Never write into a group- or world-accessible directory.
perms=$(stat -f '%Lp' "$dir")
[[ $perms == 700 ]] || exit 73
[[ ! -d $dir/status.json ]] || exit 73
path=$(mktemp "$dir/.event.XXXXXXXX")
printf '{"state":"%s"}\n' "$state" > "$path"
mv -f "$path" "$dir/status.json"
printf '{}\n'

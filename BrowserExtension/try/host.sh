#!/bin/sh
# Browsers start helpers without the shell's PATH, so look for node in the usual places.
PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
exec node "$(dirname "$0")/host.js" "$@"

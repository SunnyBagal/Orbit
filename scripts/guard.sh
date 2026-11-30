#!/usr/bin/env bash
# OWNER-PROTECTED. Verifier-integrity guard (CLAUDE.md "Protected files").
#
# Fails when a change touches a protected path, or edits features.json in any way
# other than flipping "passes" values, unless the commit message contains
# [owner-approved].
#
#   scripts/guard.sh --commit-msg <message-file>   staged changes vs HEAD (git commit-msg hook)
#   scripts/guard.sh --range <base>..<head>        every commit in a range (CI); each commit
#                                                  needs its own [owner-approved]
#   scripts/guard.sh --list-protected <base>..<head>
#                                                  protected files touched in the range, even
#                                                  if approved (CI review visibility)
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel)"
cd "$ROOT"
APPROVAL='[owner-approved]'

# Protected: the gate, the bench (workload, budgets, results), the acceptance suite,
# and the integrity tooling itself (otherwise the guard could be edited away).
PROTECTED_REGEX='^(scripts/mem-gate\.sh|bench/|AcceptanceTests/|scripts/guard\.sh|scripts/ci/|init\.sh|\.githooks/|\.github/workflows/)'

# features_verdict <old-ref> <new-ref-or-:index>: prints why a features.json change is more
# than flipping "passes" values; prints nothing when it's only flips.
features_verdict() {
  python3 -I - <(git show "$1:features.json" 2>/dev/null || echo '{}') <(show_new "$2" features.json) <<'PY'
import json, sys
try:
    old, new = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
except Exception as e:
    print(f"features.json is not valid JSON: {e}"); sys.exit()
if not old:
    print("features.json added"); sys.exit()
def strip(doc):
    d = dict(doc)
    d["features"] = [{k: v for k, v in f.items() if k != "passes"} for f in doc.get("features", [])]
    return d
if strip(old) != strip(new):
    o, n = [f.get("id") for f in old.get("features", [])], [f.get("id") for f in new.get("features", [])]
    if o != n:
        print(f"feature list changed (added: {sorted(set(n)-set(o))}, removed: {sorted(set(o)-set(n))}, or reordered)")
    else:
        changed = [a["id"] for a, b in zip(old["features"], new["features"])
                   if {k: v for k, v in a.items() if k != "passes"} != {k: v for k, v in b.items() if k != "passes"}]
        print(f"fields other than 'passes' changed in: {changed or 'top-level keys'}")
elif any(not isinstance(f.get("passes"), bool) for f in new["features"]):
    print("'passes' must be true or false")
PY
}

show_new() {  # contents of a path at a ref, or in the index for ":index"
  if [ "$1" = ":index" ]; then git show ":$2"; else git show "$1:$2"; fi
}

# check_change <old-ref-or-:index> <new-ref-or-:index> <changed-files> <message> <label>
check_change() {
  local old="$1" new="$2" files="$3" message="$4" label="$5" problems=""
  if printf '%s' "$message" | grep -qF "$APPROVAL"; then return 0; fi

  local protected
  protected="$(printf '%s\n' "$files" | grep -E "$PROTECTED_REGEX" || true)"
  [ -n "$protected" ] && problems+=$'protected paths changed:\n'"$(printf '%s\n' "$protected" | sed 's/^/  - /')"$'\n'

  if printf '%s\n' "$files" | grep -qx 'features.json'; then
    local verdict
    verdict="$(features_verdict "$old" "$new")"
    [ -n "$verdict" ] && problems+="features.json: $verdict"$'\n'
  fi

  if [ -n "$problems" ]; then
    printf 'guard: %s blocked.\n%s\nOnly the owner may approve this: add %s to the commit message.\n' \
      "$label" "$problems" "$APPROVAL" >&2
    return 1
  fi
}

case "${1:-}" in
  --commit-msg)
    msg="$(grep -v '^#' "$2" || true)"
    files="$(git diff --cached --name-only)"
    head_ref="HEAD"; git rev-parse -q --verify HEAD >/dev/null || head_ref="4b825dc642cb6eb9a060e54bf8d69288fbee4904"  # empty tree
    check_change "$head_ref" ":index" "$files" "$msg" "commit"
    ;;
  --range)
    status=0
    for commit in $(git rev-list --reverse "$2"); do
      parent="$(git rev-parse -q --verify "$commit^" || echo 4b825dc642cb6eb9a060e54bf8d69288fbee4904)"
      files="$(git diff --name-only "$parent" "$commit")"
      check_change "$parent" "$commit" "$files" "$(git log -1 --format=%B "$commit")" "commit ${commit:0:7}" || status=1
    done
    exit $status
    ;;
  --list-protected)
    # Protected paths touched anywhere in a range, approved or not (for review visibility).
    # features.json is listed only when it changed beyond "passes" flips.
    base="${2%%..*}" head="${2##*..}"
    files="$(git diff --name-only "$base" "$head")"
    printf '%s\n' "$files" | grep -E "$PROTECTED_REGEX" || true
    if printf '%s\n' "$files" | grep -qx 'features.json' && [ -n "$(features_verdict "$base" "$head")" ]; then
      echo "features.json"
    fi
    ;;
  *)
    echo "usage: $0 --commit-msg <file> | --range <base>..<head> | --list-protected <base>..<head>" >&2; exit 2 ;;
esac

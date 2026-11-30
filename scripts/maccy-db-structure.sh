#!/usr/bin/env bash
# Read-only, structure-only snapshot of Maccy's SwiftData store.
# Prints schema, row counts and blob size stats by pasteboard type.
# NEVER selects content columns (ZVALUE bytes, ZTITLE, ZAPPLICATION values).
set -euo pipefail

DIR="${MACCY_DIR:-$HOME/Library/Containers/org.p0deje.Maccy/Data/Library/Application Support/Maccy}"
DB="$DIR/Storage.sqlite"
URI="file:${DB}?mode=ro"
q() { sqlite3 -readonly "$URI" "$@"; }

echo "## Files (bytes)"
for f in "$DB" "$DB-wal" "$DB-shm"; do
  [ -e "$f" ] && printf '%s\t%s\n' "$(stat -f %z "$f")" "$(basename "$f")"
done

echo; echo "## Schema"
q ".schema"

echo; echo "## Row counts"
for t in $(q "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name;"); do
  printf '%s\t%s\n' "$t" "$(q "SELECT COUNT(*) FROM \"$t\";")"
done

echo; echo "## Content blobs by type (count, sum, avg, max bytes)"
q -header -column "SELECT ZTYPE AS type, COUNT(*) AS n, SUM(length(ZVALUE)) AS sum_bytes,
  CAST(AVG(length(ZVALUE)) AS INTEGER) AS avg_bytes, MAX(length(ZVALUE)) AS max_bytes
  FROM ZHISTORYITEMCONTENT GROUP BY ZTYPE ORDER BY sum_bytes DESC;"

echo; echo "## Items: pinned vs unpinned, content rows per item"
q -header -column "SELECT (ZPIN IS NOT NULL) AS pinned, COUNT(*) AS items FROM ZHISTORYITEM GROUP BY 1;"
q -header -column "SELECT MIN(c) AS min_rows, CAST(AVG(c) AS REAL) AS avg_rows, MAX(c) AS max_rows FROM
  (SELECT COUNT(*) AS c FROM ZHISTORYITEMCONTENT GROUP BY ZITEM);"

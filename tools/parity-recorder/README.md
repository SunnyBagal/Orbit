# Parity recorder (shadow week)

During the shadow week (SPEC "Further Notes", cutover phase 1) Orbit and Maccy both capture
every copy. For each new copy, this tool compares what Orbit stored with what Maccy stored and
appends one **shape-only** record per difference to a local log:

```json
{"event_id":"1800000000000-7","stage":"representation","uti":"public.rtf","ours":"stored","theirs":"stored","len_ours":812,"len_theirs":815,"first_diff_byte":640,"sha256_prefix":"3fa09c1e"}
```

`ours` is Orbit and `theirs` is Maccy. Work through the log as the `replacement-parity-testing`
skill describes: group records, fix the biggest group with a fixture and a regression test,
and re-run.

**Only the owner runs it.** It reads both apps' live stores. Agents build it and run its unit
tests, which use synthetic SQLite stores the tests create; no agent ever runs it against the
real Orbit or Maccy stores.

## Owner command

From the repository root, while both apps run:

```sh
swift run -c release --package-path tools/parity-recorder parity-recorder --owner-run
```

Without `--owner-run` it stops before it opens a store. It records copies made after it starts,
checks every 5 s and runs until Ctrl-C. Leave it running in a terminal for the week. It prints a
record count when it stops. For counts, see [Grouping the log](#grouping-the-log).

| Option | Default | Meaning |
|---|---|---|
| `--orbit-store DIR` | `~/Library/Application Support/Orbit` | Orbit's data folder (`orbit.sqlite`, `blobs/`). |
| `--maccy-store FILE` | `~/Library/Containers/org.p0deje.Maccy/Data/Library/Application Support/Maccy/Storage.sqlite` | Maccy's store. |
| `--log FILE` | `~/Projects/orbit-work/parity/parity.jsonl` | The parity log. |
| `--interval SECONDS` | 5 | Whole seconds between passes, 1 to 86,400. |
| `--once` | off | One pass over copies from the last `--since` seconds, then exit. |
| `--since SECONDS` | 300 | Lookback in whole seconds, 1 to 31,536,000. |
| `--max-log-bytes N` | 5000000 | Rotate above this size, 1 to 1,000,000,000 whole bytes. |
| `--keep-logs N` | 5 | Keep 1 to 100 generations. Rotation unlinks the oldest retained file. |

macOS may ask whether your terminal may access data from other apps the first time it reads
Maccy's container. Allow it, or the tool stops with "Maccy's store could not be read".

## What it touches

- **Both stores are opened read-only:** `file:<path>?mode=ro` (`mode=ro` first) with
  `SQLITE_OPEN_READONLY`, and SQLite confirms it before the first pass. Maccy is never written
  to, quit or reconfigured. Orbit's blob files are read, never written.
- **Log files** are JSON lines rotated by size. Reserve the chosen filename and all its
  numbered generations for parity. The writer sets files to 0600 and creates folders with
  mode 0700. An existing folder must belong to you and forbid group and other writes.
  The tool leaves its mode unchanged. Both commands reject links, special files and
  locations inside either default store. Recording also excludes custom store folders.
  Only one writer can hold a log. An interrupted write can leave a partial final line.
  Inspect a damaged log privately before resuming. Rotation cannot roll back a failed move.

## Privacy

Representation bytes are read into memory only, to compute three things: their lengths, the
offset of the first differing byte, and the first 8 hex characters of a SHA-256. Nothing else
from a store leaves the process. Titles, source apps, previews and the search index are never
read.

- **Fields:**
  - `stage` and the outcomes come from a fixed vocabulary, or are counts.
  - `uti` keeps recognized type names. Other names become `unknown` on disk and in summaries of older logs.
  - `event_id` is the copy's time in milliseconds plus a sequence number.
- **The hash prefix:** it groups repeats of the same content. An 8-hex prefix can still be
  matched by guessing for very short content (a 4-digit code, say), so the log stays local at
  0600. Never paste a log into an issue or a commit; paste `summarize` output instead.
- **Tests:** `Tests/ParityCoreTests/PrivacyTests.swift` checks the statement list
  (`ParityQueries`), that only the log writes, that the log writes only record lines, that the
  command line prints only fixed phrases and counts, and, end to end on synthetic
  stores, that no piece of a copy's content reaches the log.

## Stages

Each copy goes through these stages, in order (the skill's checkpoints, as far as the stores
show them):

| `stage` | `ours` / `theirs` | Meaning |
|---|---|---|
| `keep` | `kept` / `skipped` | Only one tool stored the copy (no partner within 15 s). |
| `types` | `present` / `absent` | A pasteboard type is stored by one tool only. |
| `representation` | `stored` / `stored` | Both stored the type, with different bytes: lengths, first differing byte, hash prefix of Orbit's bytes. |
| `dedup` | copy counts | The copy counts differ. |
| `position` | positions | The positions among unpinned items differ (0 = top). |

Copies are paired when both tools stored them within 3 s of each other. The closest pair wins,
and byte-equal plain text is preferred.

## Deliberate differences

The recorder leaves these SPEC `DELIBERATE_DIFFERENCES` out of the log, because it can see them
in the stored shape:

| Rule | What it ignores |
|---|---|
| DD-14 (own writes) | Orbit's own write only moves its item (its copy count doesn't change), while Maccy re-captures it. Such pairs produce no record. The recorder reads every Orbit item's copy count once at start, so this also works for items older than the run. |
| DD-8 (re-copies) | When either copy count is above 1, Orbit has kept the newest representation set and Maccy the old one. Type and byte differences are not recorded; a copy-count difference still is. |
| DD-6 (one image) | Orbit keeps one image representation (PNG > JPEG/HEIC/GIF > TIFF→PNG). Images are compared as present, not byte for byte, and Maccy's other image types are expected. |
| DD-5 (caps, deny-list) | Types Maccy stored over Orbit's caps (50 MB allow-listed, 1 MB per unknown type, 4 MB of unknown types per item), and deny-listed types (web archives, `dyn.*`, `com.microsoft.ole.source.*`, Word links). |
| Markers | Types Orbit never stores as representations: `com.sunnybagal.orbit.item-id`, `org.nspasteboard.source`, the privacy markers and `com.apple.is-remote-clipboard`. |

These show up in the log and need a human to decide, because the stores don't hold the reason:

- **DD-18 (ignored apps):** Orbit ignores Passwords and Keychain Access by default and reads
  `org.nspasteboard.source`; Maccy uses the frontmost app and an empty list. Expect `keep`
  records with `ours: skipped`.
- **DD-21 (regex rules)** and other owner settings that differ between the two apps:
  `keep` records.
- **DD-19 (retention):** Orbit keeps 1,000 items and Maccy 200. A re-copy of an item Maccy
  has already evicted is a new item there, so expect `dedup` records with `ours` > `theirs`.
- **DD-16:** Return with no match copies the query in Maccy only. Expect a `keep` record with
  `ours: skipped` if Maccy's panel was used.
- **Not compared at all:** titles (DD-12, no OCR), the UI, paste and hotkeys (one tool owns
  them; the skill says never shadow side effects).

## Grouping the log

Work down the log by group, largest first. `summarize` reads `parity.jsonl` and its rotated
files (`parity.jsonl.1` … `.N`) and prints counts that are safe to paste into an issue:

```sh
swift run -c release --package-path tools/parity-recorder parity-recorder summarize
```

`--log FILE` reads another log (default `~/Projects/orbit-work/parity/parity.jsonl`). The output
looks like this (synthetic numbers):

```text
parity log: 6 records in 2 files
first day 2026-12-06, last day 2026-12-06 (UTC)
malformed lines skipped: 2

count  stage           uti         ours     theirs  len_delta
    4  representation  public.rtf  stored   stored  -1..3
    2  keep            -           skipped  kept    -4..15

stage totals
    2  keep
    0  types
    4  representation
    0  dedup
    0  position
```

- **Groups:** `(stage, uti, ours, theirs, len_delta)`, sorted by count. `uti` is `-` for the
  item-level stages. `len_delta` is `len_ours - len_theirs` as a sign and a band: `0`,
  `±1..3`, `±4..15`, `±16..255` or `±256..`.
- **After the groups:** a total for each stage, the record count, and the first and last day
  (UTC) only.
- **Paste-safe:** the output never contains `event_id`, `sha256_prefix`, `first_diff_byte` or
  an exact length. It holds only the grouping fields above, bucketed deltas, counts and the
  two days. Paste this output, never the log.
- **Malformed lines:** a line that isn't a valid record is counted as malformed and skipped,
  never echoed. That covers a line that isn't JSON, has other or extra keys, or has an
  outcome its stage doesn't write. It also covers a `uti` that isn't printable ASCII.
- **Summary** reads only validated log files and opens neither store. It releases the
  shared folder lock after reading the bytes, before decoding and grouping records.
  Startup, append and summary retry a busy folder lock for about five seconds. Longer
  contention can still stop the operation, including an active recording. A second
  writer for the same log is refused immediately. Only the fixed macOS root links
  `/var`, `/tmp` and `/etc` expand to their `/private` paths. Other links remain refused.
- **Tests:** `Tests/ParityCoreTests/SummaryTests.swift`, on synthetic logs. One test checks
  that a report holds no record-only field. Another checks that malformed lines are never
  echoed. An end-to-end test summarizes a recorder log made from synthetic stores and finds
  no content in the report. A source test checks that `summarize` never opens a store.

## A log from before the move

The default log used to be `~/Library/Logs/OrbitParity/parity.jsonl`. If one is still there and you
don't pass `--log`, both commands say so on stderr and carry on with the new default. They never
open, move or delete the old one. To keep using it, or to summarize it, add
`--log ~/Library/Logs/OrbitParity/parity.jsonl`.

## Facts and inferences

- **Fact:** Maccy's tables and columns (`ZHISTORYITEM`: `Z_PK`, `ZLASTCOPIEDAT`,
  `ZNUMBEROFCOPIES`, `ZPIN`; `ZHISTORYITEMCONTENT`: `ZITEM`, `ZTYPE`, `ZVALUE`) are the ones
  `scripts/maccy-db-structure.sh` and `docs/research/maccy-teardown.md` §2 rely on. The recorder
  checks they exist before its first read and refuses to start otherwise.
- **Inference:** SwiftData stores `ZLASTCOPIEDAT` as Core Data dates (seconds since
  2001-01-01). The recorder checks this against the newest stored value at start: a value of
  10⁹ or more is taken as Unix time instead.
- **Fact:** Orbit's tables and blob layout are in `Packages/ClipCore/Sources/ClipCore/Database.swift`
  and `BlobStore.swift`. The type rules are mirrored from `Representations.swift`.

## Layout

- `Sources/ParityCore/`:
  - `ParityQueries`: every statement.
  - `ReadOnlyDatabase`.
  - `OrbitStore` and `MaccyStore`.
  - `Pairing` and `Recorder`.
  - `Comparator` and the `Deliberate` rules.
  - `DiffRecord`.
  - `ParityLog`.
  - `LogSummary`: the `summarize` grouping and report.
- `Sources/parity-recorder/main.swift`: the command line and the real default paths. It is
  the only place those paths appear.
- `Tests/ParityCoreTests/`: synthetic stores (`Fixtures.swift`), the recorder, records and
  the log, the privacy rules, and the summary (`SummaryTests.swift`, on synthetic logs).

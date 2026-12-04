# Acceptance driver

Runs Orbit's acceptance IDs (`A001`–`A028` in `features.json`) against the installed
`/Applications/Orbit.app` in one owner run, and writes one JSON result per ID. It drives the
app from outside, as SPEC seam 2 describes: the real pasteboard, `CGEvent` input and
Accessibility queries. It imports no app code.

**Only the owner runs it.** It needs Accessibility and takes over the keyboard, pointer and
clipboard while it runs. Agents build it and CI runs the unit tests (`swift test` here and in
`AcceptanceTests/`); no agent ever runs the driver.

## Layout

The driver is split in two (owner decision, 2026-12-04):

- **`AcceptanceTests/` (frozen once on main):** the checks and their verdict rules. What each
  ID does, what counts as pass, fail or skipped, the harness protocol each slice needs, and
  their tests. It has no I/O and drives nothing.
- **`tools/acceptance-driver/` (this folder; protected, not frozen):** the machinery. Events,
  scratch windows, Accessibility, the read-only store probe, options, result files, `main`,
  `run.sh`. It implements each slice's harness protocol (`Slice1Driver.swift` for slice 1),
  so it can be fixed after a run without touching a check.

A later slice adds files only: a folder `AcceptanceTests/Sources/AcceptanceChecks/SliceN/`
with its harness protocol and one `CheckSlice` subclass listing its checks, its tests under
`AcceptanceTests/Tests/AcceptanceChecksTests/`, and here a `SliceNDriver.swift` that conforms
the session to the new protocol. `Registry` finds every `CheckSlice` subclass at run time, so
no list is edited. An ID no check claims reports `skipped` ("not built").

The driver never edits `features.json`. The owner reads the results and decides.

## Owner command

From the repository root:

```sh
tools/acceptance-driver/run.sh
```

It builds the driver (release), runs every built check, prints one line per ID and the
results folder, and exits 0 only if every check that ran passed. Options go after the
command, for example `tools/acceptance-driver/run.sh --only A004,A005`:

| Option | Default | Meaning |
|---|---|---|
| `--only A001,A004` | all | Run only these IDs; the rest report `skipped`. |
| `--trials-per-app N` | 50 | A004 Return pastes per app. Fewer than 50 reports `skipped`, never `pass`. |
| `--click-trials N` | 50 | A005 clicks on rows, and again on tiles. Fewer than 50 reports `skipped`. |
| `--latency-trials N` | 10 | A001 copies timed. |
| `--hotkey ctrl+cmd+v` | ⌃⌘V | Orbit's hotkey, if you changed it in Settings. |
| `--plain-text-default` | off | Say this if Orbit's "paste as plain text by default" is on. |

A full run takes roughly 15 minutes.

## Prerequisites

- Orbit installed and running from `/Applications/Orbit.app`, with **Accessibility** granted
  to Orbit (it posts ⌘V).
- The terminal app you run the command from has **Accessibility** and **Input Monitoring**
  (System Settings → Privacy & Security). The driver posts input and watches Orbit's ⌘V.
- **TextEdit, Safari and Terminal** present. On the first run macOS asks to let your
  terminal control each of them (**Automation**); allow it.
- Orbit's settings as shipped for paste behaviour, or the matching options above.
- Don't touch the keyboard, pointer or clipboard while it runs. Anything you copy during
  the run can fail a check. Ctrl-C stops it and closes the scratch windows.

## What it does to your Mac

- Opens its own scratch windows (a TextEdit document, a Safari page, a Terminal window that
  counts bytes) and closes them by reference at the end, without saving. It never closes or
  types into any other window: a guard blocks any ⌘V Orbit posts unless a scratch window is
  frontmost with its input focused.
- Copies only synthetic text (`orbit-acceptance <run tag>-<label> xxx…`) and small
  single-colour PNGs it makes itself. These stay in Orbit's history (the run prints how many,
  about 30); delete them or let retention evict them. A003's three pins are unpinned at the
  end. Your clipboard ends up holding one of these synthetic items.
- If another clipboard manager is running, it records the synthetic copies too, as with any
  copy. The driver never touches another app's data or settings.

## Privacy

Results record shape only: counts, timings, booleans and fixed phrases written by the driver.
`Measure` can't hold text, so no content can reach a result file.

- **Pasteboard:** reads the type list and the `com.sunnybagal.orbit.item-id` marker (an item
  ID). Never text, images or other data.
- **Target apps:** reads sizes only (TextEdit's character count, the Safari page's length
  counter, the Terminal byte counter).
- **Orbit's store:** opened read-only (`file:…?mode=ro`); runs only the statements in
  `StoreQueries`: IDs, panel, timestamps, copy counts, pin state and plain-text byte sizes.
  Never titles, previews, the search index or representation bytes.
- **Orbit's panels (Accessibility):** reads roles, frames and the selected-row count. The
  only text read is a quick-slot badge: a static text no bigger than a badge, dropped unless
  it is exactly `⌘1`–`⌘9`.

`Tests/DriverCoreTests/PrivacyTests.swift` checks these rules in the driver's source, and
`AcceptanceTests/Tests/AcceptanceChecksTests/CheckSourceRulesTests.swift` checks that the checks
reach the app only through their harness.

## Results

The results folder (printed at the end, owner-only) holds `run.json` (driver revision, Orbit
version, screens, trial counts) and `<ID>.json` per acceptance ID:

```json
{
  "details" : { "attempted" : 150, "passed" : 150, "planned" : 150, "SafariPassed" : 50 },
  "durationMs" : 412345,
  "id" : "A004",
  "reason" : "150/150 Return pastes across TextEdit, Safari and Terminal",
  "status" : "pass"
}
```

`status` is `pass`, `fail` or `skipped`. `skipped` means not built yet, not selected, a
shortened run, or hardware the Mac lacks (a notch, a second screen, a full-screen app). It
never counts as passing.

## What each built check does

| ID | Check |
|---|---|
| A001 | 10 copies, alternating the driver's own pasteboard write and ⌘C in TextEdit. Each must be in Orbit's store within 1 s of the pasteboard change. The store is the clock because opening the panels forces a capture. The pointer is nudged first, so you count as active (B9). |
| A003 | Copies and pins three items (⌘P), copies a fourth, then hotkey → Return must paste the fourth into TextEdit. Unpins the three afterwards (search, ⌘P). |
| A004 | 50 hotkey → Return pastes each into TextEdit, Safari and Terminal. |
| A005 | 50 clicks on the newest text row and 50 on the newest image tile, moving 0–3 px between press and release. Each must paste. |
| A006 | ⇧Return and ⇧-click paste plain text; ⌘Return and ⌘-click copy only (on rows and tiles). Exactly one text row is selected before each, and after each modified click. |
| A007 | Copies nine items, one of them an image. The ⌘1–⌘9 badges must sit on the nine newest unpinned items, and each ⌘N must paste slot N. |
| A008 | Two writes on each path (Return, ⇧Return, ⌘1, ⌘Return). |

Every write is checked the same way:

- the target gained exactly the item's size, or nothing for copy-only;
- Orbit posted exactly one ⌘V, or none;
- the target stayed frontmost and no app activated;
- the panels closed;
- the pasteboard's types match the path, and exactly one item carries the marker, naming
  the expected item;
- Orbit recognised its own write: the item moved to the top, the item count didn't change,
  and the copy count didn't change.

Later slices: A002 and A009–A022 (hotkey, hover, keyboard), then A023–A028 (privacy,
settings, polish).

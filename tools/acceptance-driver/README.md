# Acceptance driver

Runs Orbit's acceptance IDs (`A001`–`A028` in `features.json`) against a **test copy** of Orbit
in one owner run, and writes one JSON result per ID. It can't run on your own Orbit (see
"Only the test copy"). It drives the app from outside, as SPEC seam 2 describes: the real pasteboard, `CGEvent` input and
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
  `run.sh`. It implements each slice's harness protocol (`Slice1Driver.swift`,
  `Slice2Driver.swift`, `Slice3Driver.swift` with `Slice3Settings.swift`),
  so it can be fixed after a run without touching a check.

A later slice adds files only: a folder `AcceptanceTests/Sources/AcceptanceChecks/SliceN/`
with its harness protocol and one `CheckSlice` subclass listing its checks, its tests under
`AcceptanceTests/Tests/AcceptanceChecksTests/`, and here a `SliceNDriver.swift` that conforms
the session to the new protocol. `Registry` finds every `CheckSlice` subclass at run time, so
no list is edited. An ID no check claims reports `skipped` ("not built").

The driver never edits `features.json`. The owner reads the results and decides.

## Only the test copy

`scripts/prepare_test_copy.py` copies the installed app to
`~/Projects/orbit-work/test-copy/Orbit Test Copy.app` and gives it its own bundle ID
(`com.sunnybagal.orbit.testcopy`), its own data folder (`test-copy/home`) and its own settings.
Before the run, and again before every event, menu choice and clipboard write, the driver proves
from the system that its target is that copy: process, bundle path, bundle ID, and the one
`orbit.sqlite` the process has open, which may have no second name on disk. It also refuses while
another Orbit, Maccy or another clipboard manager it knows runs. Otherwise nothing is sent. `com.sunnybagal.orbit` and anything
under `/Applications` are always refused; no option changes that, `--owner-run` included. Before the
driver opens the copy again (A024, A025) it checks the bundle ID of the app on disk.

All of this is in `Sources/DriverCore/Outbox.swift`, the only file that sends keys and clicks, writes to the clipboard or opens an app:

- **Keys** go straight to the copy's process. Two kinds go to whatever app takes keys now: the hotkey, which is the
  one the copy has saved (or Orbit's default), read before each press, and single letters a–z. Right before each press the
  driver looks at two things: a scratch window is the front window of the front app, and macOS names that app, or the copy
  itself, as the one with the keyboard focus. macOS gets 0.3 seconds for that answer, and then the driver looks at the front window
  again. A late answer, or another window in front by then, counts as a no. The hotkey may also go out while the copy's own open panel has the focus.
  Otherwise nothing is sent. The hotkey must have ⌃ and ⌘ or ⌥ and can't be ⌘Q or its like, even if it was saved. No option chooses a key.
- **A hotkey that opens nothing** within 1.5 seconds ends the whole run: another app may have got it. It isn't pressed again, and
  every check that would still have run fails with "the hotkey opened nothing, so another app may have got it; the run ended there".
- **Once the run is over** (that, someone else's copy, or Ctrl-C) this file itself refuses the hotkey, letters, ⌃→, test clips, clicks and
  every key to the copy but Esc and ⌘W. What may still go out is only what cleans up:
  - Esc and ⌘W to the copy's process, which close its panels, menus, boxes and Settings window;
  - presses, cancels and the focus on the copy's own elements, and its status menu: to close them, resume capture and quit the copy (A025);
  - pointer moves, to put the pointer back;
  - ⌃← after ⌃→, and the scratch window out of full screen (A021);
  - the copy's saved settings while it is quit, and opening the copy again (A024, A025);
  - the scripts that close the scratch windows, and emptying the clipboard if it still holds the run's clip.
- **Clicks**: after the proof, right before the mouse goes down, the driver asks macOS which window under the point,
  of any app, would be hit. If it isn't the copy's, nothing is clicked and the check says so.
- **The status menu** is opened through the item's Accessibility element, which names its process, never by a
  click: macOS shows status items in windows of its own, so nothing under the pointer could prove whose item it is.
- **⌃→ and ⌃←** (A021) are sent only from the scratch window, and back only after the way there worked. On the second
  Space the driver opens another TextEdit scratch window for the hotkey there. If it doesn't come to the front, no hotkey is
  sent, the driver goes back and A021 fails with the reason.
- **The copy's settings** (A025) are read and written in `CopyPreferences.swift` only, which knows one app ID, the copy's.
- **Another app's window** is touched in two ways only: full screen, for the TextEdit window that shows the scratch
  file (A021), and the fixed scripts in `ScratchScript.swift` that open, focus and close the scratch windows.
  Those scripts need no proof, so the windows can still be closed when the copy is gone.
- **Your own TextEdit windows**: a new window counts as the driver's only if it shows the scratch file. If TextEdit opens another one at
  the same moment, or the scratch document opens as a tab beside another (or that can't be read from Accessibility), the driver
  types nothing and the check fails with the reason. The end closes the scratch document, or names each one that may still be open.
  "Activate" goes to all of TextEdit, so your windows can still come forward behind the scratch one: close them before a run.

What can't be ruled out: something that changes in the moment between the last look and the event. For a click
the button goes down right after the look and comes up 0.04 to 0.08 seconds later. If the copy doesn't take the hotkey, the
scratch window should get it. If another app has the same hotkey, that app acts on every press, also when the copy's panels
open; the driver can't see that.

An overlay such as Spotlight takes the keys while TextEdit still counts as the front app. The driver notices it by the element
with the keyboard focus (`AXUIElementCreateSystemWide`, documented for "finding the focused accessibility object regardless of
which application is currently active"). If macOS names none, nothing is sent. This has been tested with made-up answers
only, not yet with a real Spotlight, so **keep overlays closed** during a run.

What the unit tests cover, with a fake sender, a private pasteboard and made-up windows (nothing in them reaches an app):

- `OutboxTests.swift`, `HotkeyFrontTests.swift` and `LateAnswerTests.swift`: what is sent and what is refused.
- `RunEndTests.swift`: how a run ends, and what may still go out then.
- `OpeningScratchTests.swift`: two new windows at once, tabs, and what the end closes or names.
- `SystemCallTests.swift` reads the compiled files of both targets in `Package.swift`, subfolders included. Each C function,
  Objective-C class or method and Swift library function that any file but Outbox.swift uses must be on a list; those that
  write a file are allowed in named files only. A new one, or a new target, fails until someone has looked at it. It
  doesn't read the package `AcceptanceTests/`, and it can't tell what a listed function is used for.
- `ScratchWindowTests.swift` holds the text of every AppleScript, and `scripts/test_started_programs.py` the text of
  `run.sh`, word for word.

Not covered by any test: that macOS's real answers (the window under a point, the focus, the status menu, TextEdit's tabs) are what the driver
expects. Only a supervised run shows that.

The clipboard is shared by the whole Mac, so:

- **Your copies stay out of the test copy.** Its settings are "Ignore all apps except those listed",
  with one made-up source in the list. Only the driver's clips name that source.
- **Test clips stay out of your history.** The driver refuses to run while any other Orbit is running.
  The hotkey, clicks and the pointer go to the whole screen, so your Orbit could react to them too.
  At the end the driver empties the clipboard if a test clip is still on it, so your Orbit finds
  nothing to save when you open it.
- **Test clips stay out of other clipboard managers**, but only if you quit them first. A manager records
  every test clip (about 90), and a full history drops a real clip for each. The driver finds Maccy by
  its bundle ID and others (Raycast, Alfred, Paste and more) by their app names, as `scripts/day_guard.py` does, and
  refuses while one runs. It can't know a manager whose name says nothing. macOS's own clipboard features
  can't be quit like an app and may take the test clips too: Universal Clipboard (your other Apple devices) and
  the clipboard history in Spotlight. Turn them off for the run if you don't want that.
- **The copy leaves your agents alone.** Its "running agents" setting starts off, so it doesn't look for them.
- **A copy you make during the run is not overwritten.** Before each write the driver checks that the
  clipboard still holds its own last clip. If not, the run ends and your copy stays. A copy made in the
  moment between that check and the write can still be lost.
- While your Orbit is quit, nothing you copy is saved in your history.

This costs two checks: **A001** (half of it is TextEdit's own ⌘C, which can't name the source) and
**A023** (its frozen rule skips it when the allow-list is on). Both report `skipped`.

## First run (supervised)

1. In your Orbit's Settings, check that "Clear all history when quitting" is **off**. If it's on, turn
   it off first, or quitting erases your history. Then quit Orbit from its menu. **Quit
   Maccy and every other clipboard manager too.** This step is required: each would record the test
   clips and could push your real ones out. Open them again after step 6.
2. From the repository root: `python3 -B scripts/prepare_test_copy.py --owner-run`. If macOS asks to
   use your signing key, click **Allow**. A second Orbit icon appears in the menu bar.
3. The first copy ever made shows a welcome, "Orbit keeps what you copy". Click **Accessibility Settings…**
   in it. Under System Settings → Privacy & Security → **Accessibility**, turn on **Orbit Test Copy** and your
   terminal app. Not in the list? Click **+** and choose it; the copy is
   `~/Projects/orbit-work/test-copy/Orbit Test Copy.app`. Under **Input Monitoring** and **Screen & System
   Audio Recording**, turn on the terminal app; macOS may ask to reopen the terminal.
4. Try one check first: `tools/acceptance-driver/run.sh --owner-run --only A008`. macOS asks whether the
   terminal may control **TextEdit**; click **Allow**. A line that starts "setup: refused" means the
   target wasn't proven and nothing was sent.
5. The full run: `tools/acceptance-driver/run.sh --owner-run`. Allow **Safari** and **Terminal** when
   asked. Hands off the keyboard, pointer and clipboard until it ends.
6. Quit the test copy from its menu. If the run was killed (not Ctrl-C), copy any word first, so no
   test clip is left on the clipboard. Then open your own Orbit.

Each `prepare_test_copy.py` starts with an empty history and moves the last copy to `test-copy/old-…`;
delete those folders when you like. The permissions stay as long as the signing certificate does.

## Owner command

With the test copy open, and your own Orbit and every other clipboard manager quit, from the repository root:

```sh
tools/acceptance-driver/run.sh --owner-run
```

Without `--owner-run` as the first argument it says what the run does and stops before it
builds or touches anything. With it, it builds the driver (release), runs every built check,
prints one line per ID and the results folder, and exits 0 only if every check that ran
passed and the results were written. The wrapper forwards the required start flag to the driver.
It reserves `--out` and `--revision` and rejects overrides before allocating a folder.
Use each option once. Driver options go after `--owner-run`, for example
`tools/acceptance-driver/run.sh --owner-run --only A004,A005`:

| Option | Default | Meaning |
|---|---|---|
| `--only A001,A004` | all | Run only these IDs; the rest report `skipped`. |
| `--trials-per-app N` | 50 | A004 Return pastes per app. Fewer than 50 reports `skipped`, never `pass`. |
| `--click-trials N` | 50 | A005 clicks on rows, and again on tiles. Fewer than 50 reports `skipped`. |
| `--latency-trials N` | 10 | A001 copies timed. |
| `--plain-text-default` | off | Say this if Orbit's "paste as plain text by default" is on. |
| `--accessibility-denied` | off | A020's separate run: see below. |

A full run takes roughly 35 minutes. Twice it quits the test copy through its own menu and launches
it again (A024, A025); it never does that while "Clear all history when quitting" is on.

### A020: Accessibility denied (separate run)

A020 reports `skipped` in a normal run. To run it:

1. Turn Orbit Test Copy off in System Settings → Privacy & Security → Accessibility.
2. Run `tools/acceptance-driver/run.sh --owner-run --only A020 --accessibility-denied`.
3. When the driver asks, turn Orbit Test Copy back on and press Return in the terminal (within
   3 minutes). It then checks that Return pastes without relaunching Orbit.

If Orbit still posts ⌘V, the permission was on, and A020 reports `skipped`.

## Prerequisites

- The test copy open, with **Accessibility** granted to Orbit Test Copy (it posts ⌘V), and no other
  Orbit running. Below, "Orbit" means the test copy.
- **No other clipboard manager running** (First run, step 1). The driver refuses while Maccy or another one it knows runs.
- **No overlay open**: Spotlight, a launcher, an emoji picker. No other app may have Orbit's hotkey (⌃⌘V).
- The terminal app you run the command from has **Accessibility** and **Input Monitoring**
  (System Settings → Privacy & Security). The driver posts input and watches Orbit's ⌘V.
- **TextEdit, Safari and Terminal** present. On the first run macOS asks to let your
  terminal control each of them (**Automation**); allow it.
- Orbit's settings as shipped for paste behaviour, or the matching options above.
- **Hover and screens:** A009 needs a notch screen; A012 needs a notch screen and a screen
  without one; A022 needs a screen without a notch. On a Mac without them those IDs report
  `skipped`. A012 also reports `skipped` if you changed "Open on hover", because the default
  can't be seen then.
- **Spaces:** A021 puts the TextEdit scratch window into full screen and back. Its
  second-Space part needs a second desktop Space (Mission Control) and the "Move left/right a
  space" shortcuts (⌃← / ⌃→) on; without them A021 reports `skipped`.
- **Screen Recording:** A026 measures contrast, and A027 tells a placeholder from a thumbnail,
  from Orbit's rendered pixels. That needs Screen Recording for the terminal app (System
  Settings → Privacy & Security → Screen & System Audio Recording). Without it A026 reports
  `skipped` and A027 fails; the driver never asks for it.
- **Capture running:** A023 and A024 report `skipped` while capture is paused in Orbit's
  menu. A023 also needs Orbit's default ignore lists: if you removed every default ignored
  type or app, that part reports `skipped`; with "Ignore all apps except those listed" on,
  as in the test copy, A023 reports `skipped`.
- **Clear on quit off:** with "Clear all history when quitting" on, A025 and A024's Quit part
  report `skipped`, because quitting would erase your history.
- Don't touch the keyboard, pointer or clipboard while it runs. Anything you copy during
  the run ends it: the driver leaves it on the clipboard, sends nothing more to a clip, fails what is left and says
  "another copy happened, run again". Ctrl-C stops it and closes the scratch windows.

## What it does to your Mac

- Opens its own scratch windows (a TextEdit document and, in A021, a second one, a Safari page, a Terminal window that
  counts bytes) and closes them by reference at the end, without saving; one it can't close is named. It never closes or
  types into any other window: a guard blocks any ⌘V Orbit posts unless a scratch window is
  frontmost with its input focused. `PasteGuardTests.swift` hands that guard made-up events.
- Copies only synthetic text (`orbit-acceptance <run tag>-<label> xxx…`) and small
  single-colour PNGs it makes itself. These stay in Orbit's history (the run prints how many,
  about 90); delete them or let retention evict them. Pins the checks make (A003, A018,
  A019) are unpinned at the end, unless Ctrl-C or another copy ended the run: then the summary
  lists them for you to unpin. Only the driver's own items are pinned, reordered or
  deleted, and only after the selection is confirmed to be on one of them. What was on your clipboard
  is lost, and the clipboard ends up empty.
- Every ⌘P the driver presses to pin or unpin goes through one selection check: → makes the
  text list active, ↑/↓ move to the item, and ⌘P is sent only when the selected row's store
  ID is the driver's own item. If that can't be confirmed, nothing more is pressed, the check
  fails with "cleanup could not confirm selection", and the summary lists each synthetic pin
  left behind with the search key that finds it, so you can unpin it by hand.
- If either panel has more than 500 pins (Orbit's `SearchIndex.pinLimit`), Orbit shows the
  extra pins in history and the driver can't tell which row is its item. It then sends no
  pin, unpin, menu, delete, reorder or row-click action, and reports the checks that needed
  one (A003, A018, A019, and the row and tile clicks in A005 and A006) as skipped with that reason.
- Moves the pointer (hover checks) and types a few letters through the system, only while a
  scratch window is frontmost. Switches to the next desktop Space and back (A021).
- Reads Orbit's saved settings. Only A025 changes any, and only these, through Orbit's
  Settings window: "Paste as plain text by default", both "Open on hover" toggles, the hover
  dwell (by 10 ms), one synthetic ignored pasteboard type and one synthetic regex rule. It
  then quits Orbit, writes back exactly what was saved before, and launches Orbit again. The
  summary prints each of these as restored or NOT restored, with what to set back by hand.
  It never changes the hotkey, launch at login, the history or disk limits, the age limit,
  clear on quit, the Time Machine exclusion or the ignored apps (changing those could lose
  history, leak it to a backup or need you), so A025 reports `skipped` and says so.
- A024 opens Orbit's status menu: it pauses capture (each duration) and resumes it, arms
  Ignore Next Copy, opens Settings, and chooses Quit. It chooses Clear History and Clear All
  only to see the confirmation, then presses Esc (Cancel). It never accepts a Clear.
- A027 copies three large synthetic images (2400×2400 noise PNGs, about 17 MB each), which
  stay in Orbit's history like the other synthetic copies.
- Never touches another app's data or settings. For Maccy it only asks macOS whether an app with that
  bundle ID is running, and for other clipboard managers it reads the names of the running programs.

## Privacy

Results record shape only: counts, timings, booleans and fixed phrases written by the driver.
`Measure` can't hold text, so no content can reach a result file.

- **Pasteboard:** reads the type list and the `com.sunnybagal.orbit.item-id` marker (an item
  ID). Never text, images or other data.
- **Target apps:** reads sizes only (TextEdit's character count, the Safari page's length
  counter, the Terminal byte counter).
- **The test copy's store:** opened read-only (`file:…?mode=ro`); runs only the statements in
  `StoreQueries`: IDs, panel, timestamps, copy counts, pin state and plain-text byte sizes.
  Never selects titles, previews, the search index or representation bytes. A023 counts
  (`COUNT(*)` only) the item rows and search-index rows matching the driver's own synthetic
  marker, and checks whether a blob file named by its own copy's SHA-256 exists; no file is
  opened.
- **Orbit's panels (Accessibility):** reads roles, frames, the selected row and the search
  field's character count. The only text read is a quick-slot badge (a static text no bigger
  than a badge, dropped unless it is exactly `⌘1`–`⌘9`) and the labels of Orbit's own context
  menu, compared at once with its fixed entries (Paste, Pin, …) and dropped. Slice 3 adds the
  labels of Orbit's status menu and of the six Settings controls A025 drives (mapped the same
  way), a check mark on a status-menu item, and the value of those mapped controls only, as a
  bool or a number. List entries in Settings (your ignored apps, types and rules) are never
  read.
- **Orbit's pixels (A026, A027):** the panel windows are captured into memory, turned into
  luminance and average-colour numbers at once and dropped. No image is written, encoded or kept.
- **Orbit's windows:** frames and levels from the window server tell the panels, a Workspace
  section, the preview and A020's hint apart. The search field's role gives the mode: a text
  field in keyboard mode, a static text in hover mode.

## Before every click and key

Everything the driver sends that can open the panels or paste, pin, move or delete a clip goes
through `ClipGuard.act`, the second layer behind the test copy. Right before the event it reads what
Orbit shows, then the store (IDs and order only), then the screen again, then the pasteboard's change
count, and sends the event only if:

- the item it would act on, by its place in the store now, is one this run created;
- the lists on screen show as many rows and tiles as the store has, and the history isn't full;
- the selection didn't move meanwhile;
- nothing else was captured since the run began, and the pasteboard still holds the run's own last
  write (a copy Orbit hasn't stored yet counts: a Return would wait for it and paste it);
- Ctrl-C wasn't pressed.

Another copy ends the whole run with "another copy happened, run again". A copy that lands in the
moment between that last look and Orbit handling the event can't be seen. Esc, pointer moves,
Orbit's status menu and its Settings window don't act on a clip and aren't gated;
`Tests/DriverCoreTests/EventInventoryTests.swift` lists every event of both kinds.

Clicks also have to look right:

`Session.point(for:in:)` finds the item's row or tile from the store's order and the frame
Accessibility gives it (`ClassicLayout.swift` is the fallback). `confirm(_:)` then hit-tests the
point and clicks only if the row or tile there has the item's place in the list **and** its own
⌘1–⌘9 badge. Otherwise the trial fails with "did not click: …" and nothing is sent.

`Tests/DriverCoreTests/PrivacyTests.swift` checks these rules in the driver's source, and
`AcceptanceTests/Tests/AcceptanceChecksTests/CheckSourceRulesTests.swift` checks that the checks
reach the app only through their harness.

## Results

Each run gets a new owner-only folder, `~/Projects/orbit-work/builds/acceptance-<unique>/`. Its
`results` folder (printed at the start and the end) stays after the run; the build and temporary
files beside it are removed on normal exit. Run only one driver at a time. There is no
desktop-session lock. TERM sent to the wrapper alone waits for the driver. Killing the shell
can leave the build folder behind. The results folder holds `build.log`, `run.json` (driver revision, Orbit version,
screens, trial counts) and `<ID>.json` per acceptance ID:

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
| A003 | Copies and pins three items (⌘P), copies a fourth, then hotkey → Return must paste the fourth into TextEdit. Unpins the three afterwards (↑ to each pin, ⌘P once the selection is confirmed). |
| A004 | 50 hotkey → Return pastes each into TextEdit, Safari and Terminal. |
| A005 | 50 clicks on the newest text row and 50 on the newest image tile, moving 0–3 px between press and release. Each must paste. |
| A006 | ⇧Return and ⇧-click paste plain text; ⌘Return and ⌘-click copy only (on rows and tiles). Exactly one text row is selected before each, and after each modified click. |
| A007 | Copies nine items, one of them an image. The ⌘1–⌘9 badges must sit on the nine newest unpinned items, and each ⌘N must paste slot N. |
| A008 | Two writes on each path (Return, ⇧Return, ⌘1, ⌘Return). |
| A002 | 5× hotkey with TextEdit frontmost: keyboard mode, TextEdit stays frontmost, no activation, and a letter typed through the system lands in Orbit's query. |
| A009 | 5 dwells on the notch open hover-mode panels (not before half the dwell); 5 fast passes along the menu bar across the notch don't. |
| A010 | 5× hover-open, then 5 letters typed through the system must reach TextEdit, not Orbit's query. |
| A011 | 3× sweep from the image panel through the gap to the text panel and rest in the gap: stays open; leaving closes it in 150–900 ms. 3× hotkey while hover-open switches to keyboard mode, which doesn't close when the pointer leaves. |
| A012 | Two dwells on a notch screen and two on a screen without one, each as "Open on hover" says (default on for notch screens only). |
| A013 | 5 per app (TextEdit, Safari, Terminal): copy an item, copy a decoy after it, hotkey → type the item's search key → Return must paste the item. |
| A014 | 3×: Space with an empty query opens the preview and ⌘Y closes it; typing "a b" leaves 3 characters and no preview; ⌘Y with a query opens and closes the preview. |
| A015 | 3× Esc clears a query, then closes; 3× Return with a no-match query changes nothing (clipboard, target, no ⌘V) and leaves the panels open. |
| A016 | 3×: three copies, hotkey, hotkey twice more (panels stay in keyboard mode); ⌘Return copies the third-newest. |
| A017 | Six steps, each read with ⌘Return: initial selection (image, then text), →, ↓, ←, ← ↓. |
| A018 | Right-click a row and a tile: Paste · Paste as Plain Text · Pin · Preview · Delete. Preview, Pin and Delete from the menu act on the driver's items. |
| A019 | 2× ⌘P pins and unpins a new item; ⌥⌘↑ then ⌥⌘↓ swap the driver's two pins and back; 2× ⌘⌫ deletes a new item and nothing else. |
| A020 | Separate run (above): 3× Return copies only, shows the hint and the explanation, posts no ⌘V; after you re-grant, Return pastes and Orbit wasn't relaunched. |
| A021 | Full-screen TextEdit: 3 hotkey → Return pastes, 2 hover opens. Second desktop Space: 2 hotkey opens over a scratch window of its own, 1 hover open. |
| A022 | 3× pointer on the screen without a notch, hotkey: both panels on it, flush under the menu bar, centred (2 pt). |
| A023 | Concealed, transient and auto-generated copies, one with a default ignored type and one whose source is a default ignored app (4.6 KB each, so a stored copy would leave a blob): each must leave no item row, search-index entry or blob file. A normal copy after each must be stored once. |
| A024 | Opens a TextEdit scratch window if none is in front. The status menu offers Settings, Pause (until resumed / 15 min / 1 h), Ignore Next Copy, Clear History, Clear All and Quit. Each pause shows the paused mark (clear of open panels), skips a copy, and Resume restores capture. Ignore Next Copy is checked and skips exactly one copy. Both Clears ask for confirmation; Esc cancels and nothing is removed. Settings opens its window. Quit exits Orbit, and a pause survives the relaunch. |
| A025 | Changes the six harmless settings through the Settings window, checks they're saved, relaunches Orbit, checks each held (saved, shown in the window, and the synthetic type and rule still skip copies) and that no other setting moved, then puts everything back. Reports `skipped` for the settings it won't change. |
| A026 | 3× open the panels with two synthetic rows on top: the second row's text (the light end of its title for light text on a dark panel, the dark end otherwise) against the closest part of each panel's background must reach 4.5:1. Needs Screen Recording. |
| A027 | 3× a no-match query empties both lists and shows an empty-state label in each; Esc brings the rows back. 3× a new large image's tile shows the placeholder, then its thumbnail, which stays. If every thumbnail was ready at the first look, that part reports `skipped`. |
| A028 | Reports `skipped`: counting Orbit's live rows and tiles needs an in-process hook, which a Release build doesn't have. The in-process probe `App/Tests/EmptyStatesAndLeaksAppProbe.swift` covers it. |

A check that reads the selection with ⌘Return (A016, A017) moves that item to the top, as any
copy does; each step reads its expectation from the store first.

Every write is checked the same way:

- the target gained exactly the item's size, or nothing for copy-only;
- Orbit posted exactly one ⌘V, or none;
- the target stayed frontmost and no app activated;
- the panels closed;
- the pasteboard's types match the path, and exactly one item carries the marker, naming
  the expected item;
- Orbit recognised its own write: the item moved to the top, the item count didn't change,
  and the copy count didn't change.

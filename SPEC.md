# Orbit v1 specification

- Status: **Approved by the owner** (2026-12-01), with the review fixes applied (see `grill-log.md`, "Spec review").
- Sources: `docs/research/grill-log.md` (decisions Q1–Q14; the record of *why*), `docs/research/maccy-teardown.md` (the oracle), `docs/research/maccy-baseline.md`, `docs/adr/0001-stack.md`, `docs/adr/0002-open-source-distribution.md`.
- When this spec and the grill log disagree, the grill log is the record of the decision. Fix the spec.

**Glossary used throughout:**

| Term | Meaning |
|---|---|
| **Copy** | A pasteboard change seen by the poll |
| **Item** | One history entry |
| **Representation** | One pasteboard type and its data within an item |
| **Blob** | A representation's bytes stored as a content-addressed file |
| **Own write** | A pasteboard write made by Orbit |
| **Image panel / Text panel** | The two panels, side by side under the notch |
| **Hover mode / Keyboard mode** | Panels opened by pointer dwell / by the hotkey |
| **Shadow week** | Cutover phase 1: Orbit and Maccy both capture |

---

## Problem Statement

The owner uses Maccy 2.8.0 as their clipboard manager. It has two problems.

**Memory.** It reached a **1.6 GB** peak footprint over two days (n=1, `maccy-baseline.md`).
- The source shows why: Maccy keeps every image it has shown fully decoded for the life of the item. Its thumbnails keep the original alive. It loads the whole history into memory and stores all blobs inside SQLite (teardown §4).
- The maintainer says the fix needs a storage redesign that is planned only for Maccy 3 (discussion #1577).

**Selecting and pasting is unreliable.** It sometimes takes 2–3 clicks. With default settings, a click only *copies* (`pasteByDefault = false`), and history rows are also draggable window background, so a slightly moving click can become a window drag (teardown §5).

The owner wants a clipboard manager that:
- stays small in memory however big the history gets,
- opens instantly,
- pastes with one keystroke or one click,
- never leaks clipboard content (which includes passwords and tokens) into logs, backups or search indexes,
- can be published as free MIT software.

## Solution

Orbit is a notch-anchored clipboard manager for macOS 15+, with a status item, a menu and a Dock icon that can be switched off (on by default).

- **Two panels** hang side by side, with no gap, centred under the notch (or at the top centre on screens without a notch): images on the left, text on the right, on a background you choose.
- **Opening:** resting the pointer on the notch opens the section you last opened, or Workspace if there is none. The history panels open this way in **hover mode**, which is mouse-only and never takes your keystrokes. The hotkey opens them in **keyboard mode**: arrows, type-to-search, Return.
- **Pasting:** Return or a single click pastes into the app you were using, which stays frontmost the whole time.
- **Storage:** history lives in SQLite with paged queries and full-text search. Images and large representations live on disk as content-addressed blobs with pre-made thumbnails. Only what's on screen is decoded, and decoded images go into a bounded cache that's emptied after the panels have been closed for 60 s.
- **Fidelity:** Orbit keeps the pasteboard types that apps such as Office, Figma and Notion need, within caps, and never reads types that mark a copy as secret.

The architecture follows `ADR-0001`. Maccy 2.8.0 is the **oracle** for capture, dedup and paste behaviour, except for the deliberate differences listed below.

---

## User Stories

### Capture
1. As a user, I want every normal copy recorded within about a second, so that it's there when I open Orbit.
2. As a user, I want copies marked concealed, transient or auto-generated (password managers) never to be read or stored, so that secrets don't end up in my history.
3. As a user, I want copies from Passwords and Keychain Access ignored by default, so that I'm protected even when an app doesn't mark its copies.
4. As a user, I want to add or remove apps from the ignore list with an app picker, so that I control which apps are recorded.
5. As a user, I want an "ignore all apps except listed" mode, so that I can record only from a few apps.
6. As a user, I want the ignore list matched against the app that actually wrote the copy, when the pasteboard says so, so that background copies aren't blamed on the frontmost app.
7. As a user, I want regex ignore rules on plain text, so that patterns like tokens are never stored.
8. As a user, I want a slow regex rule to skip the copy (treated as a match) and be flagged "too slow" in Settings, so that a bad rule can't leak content or stall capture.
9. As a user, I want to pause capture (until resumed, 15 min, 1 h) or ignore the next copy from the menu, so that I can copy sensitive things deliberately.
10. As a user, I want a visible paused indicator at the notch, so that I don't forget capture is off.
11. As a user, I want whitespace-only copies without rich text ignored, so that accidental empty copies don't clutter the history.
12. As a user, I want a copy containing several pasteboard items (BBEdit, Edge) stored as one entry, so that I don't get duplicates.
13. As a user, I want copies from my iPhone (Universal Clipboard) recorded like any other, so that cross-device copies are in my history.
14. As a user of Office, Figma or Notion, I want their private pasteboard types kept (within limits), so that pasting from history gives the same result as the original paste.
15. As a user, I want web archives and other known bloat types never stored, so that one Safari copy doesn't take tens of MB.
16. As a user, I want copying a large screenshot never to freeze the panels or other apps, so that capture is invisible.
17. As a user, I want copied files stored as references, never their contents, so that copying a 4 GB video costs nothing.

### Dedup and ordering
18. As a user, I want re-copying something already in my history to move it to the top rather than duplicate it, so that the list stays clean.
19. As a user, I want a re-copy of the same content that carries extra data to update the stored item, so that I never lose the better version. The same text with and without formatting stays as two items.
20. As a user, I want an item I paste from Orbit to move to the top without being changed, so that pasting as plain text doesn't strip its stored formatting.
21. As a user, I want my history ordered newest first in each panel, so that recent copies are easiest to reach.

### Opening and navigating
22. As a user, I want the panels to open when I rest the pointer on the notch for about 200 ms, so that history is one gesture away.
23. As a user, I want passing quickly over menu bar items near the notch not to open the panels, so that it never gets in my way.
24. As a user, I want hover-opened panels not to take my keystrokes, so that typing in my current app is never interrupted.
25. As a user, I want hover-opened panels to close about 300 ms after my pointer leaves the notch, both panels and the open side preview, so that they get out of the way but don't close while I move between panels.
26. As a user, I want a hotkey (⌃⌘V during the shadow week, ⇧⌘C after cutover, configurable) to open the panels in keyboard mode, or to switch hover-opened panels into keyboard mode, so that I never need the mouse.
27. As a user, I want pressing the hotkey again while open to move the selection down one item, so that I can step to older copies quickly.
28. As a user, I want the initial selection to be my newest copy (never a pin), so that hotkey → Return always pastes the last thing I copied.
29. As a user, I want ←/→ to switch between the image and text panels and the arrow keys to move within a panel, so that I can reach anything by keyboard.
30. As a user, I want ⌘1–9 to paste the nine newest unpinned items across both panels, with badges showing which is which, so that recent items are one chord away.
31. As a user on an external display without a notch, I want the same panels to hang from the top centre of the active screen, so that Orbit works everywhere.
32. As a user, I want images in a grid on the left and everything else in a list on the right, so that I can find things by kind at a glance.
32a. As a user working in a full-screen app or on another Space, I want the panels to appear there too, so that Orbit works wherever I am.
32b. As a user, I want to turn "open on hover" off (it's off by default on screens without a notch), so that I can use the hotkey only.

### Pasting
33. As a user, I want Return or a single click to paste into the app I was using, so that it takes one action.
34. As a user, I want a click to work even if my mouse moves a few pixels during it, so that I never have to click twice.
35. As a user, I want ⇧Return / ⇧click to paste as plain text, so that formatting doesn't follow.
36. As a user, I want plain-text paste to work for items that only have RTF or HTML, so that it always does what it says.
37. As a user, I want an optional "paste as plain text by default" setting where ⇧ does the opposite, so that I can choose my default.
38. As a user, I want ⌘Return / ⌘click to copy without pasting, so that I can paste somewhere later.
39. As a user, I want Esc to close the panels without doing anything, so that I can back out.
40. As a user, I want the panels to close after a paste, so that I'm straight back in my app.
41. As a user, I want multi-file items to paste as multiple files, so that file copies round-trip.
42. As a user with a Dvorak–QWERTY ⌘ layout, I want paste to send the right key, so that auto-paste works on my layout.
43. As a user, I want pasted images to arrive in a format the target app accepts (the original, PNG or TIFF), so that image paste works everywhere.
43a. As a new user, I want Orbit to explain why it needs Accessibility permission and open the right Settings pane, so that auto-paste is easy to enable.
43b. As a user who hasn't granted Accessibility, I want Return/click to still copy and tell me to press ⌘V, so that Orbit never fails silently.

### Search
44. As a user in keyboard mode, I want to just start typing to search both panels, so that search needs no extra click.
45. As a user, I want a search bar at the top of the text panel, so that I know search exists.
46. As a user in hover mode, I want to click the search bar to start searching, so that I can search without the hotkey.
47. As a user, I want search to ignore case and accents, so that "creme" finds "Crème".
48. As a user, I want results newest first, with matching pins in their own section, so that the order is predictable.
49. As a user, I want results within about 50 ms of each keystroke, even with 100,000 items, so that search feels instant.
50. As a user, I want file names and image descriptions (format, size) to be searchable, so that I can find non-text items.
51. As a user, I want the selection to jump to the first unpinned match (or the first pin if only pins match), and back to my newest copy when I clear the query, so that Return does the obvious thing.
52. As a user, I want Esc to clear the query first and close on a second press, so that I don't lose the panels by accident.
53. As a user, I want Return with no matches to do nothing, so that my clipboard never changes unexpectedly.

### Preview and item actions
54. As a user, I want Space (when the query is empty) or ⌘Y (any time) to preview the selected item, so that I can check long text or images before pasting.
55. As a user, I want Space to type a space once I've started a query, so that multi-word searches work.
56. As a user, I want a right-click menu on every tile and row (Paste, Paste as plain text, Pin/Unpin, Preview, Delete, Add to Shelf, Add to Queue), so that hover mode can do everything.
57. As a user, I want ⌘⌫ to delete the selected item, so that I can remove mistakes quickly.

### Pins
58. As a user, I want ⌘P to pin or unpin the selected item, so that things I reuse stay available.
59. As a user, I want pins in a section at the top of each panel, so that they're easy to find.
60. As a user, I want to reorder pins with ⌥⌘↑ / ⌥⌘↓, so that I control their order.
61. As a user, I want pins never removed by any retention limit, so that they're permanent until I unpin them.
62. As a user, I want ⌘1–9 numbering to ignore pins, so that ⌘1 is always my most recent copy.

### Retention and storage
63. As a user, I want my unpinned history capped at 1,000 items by default (adjustable from 100 to 100,000), so that it doesn't grow forever.
64. As a user, I want Orbit's total disk use (database + WAL + blobs) kept under 1 GB by default, oldest unpinned first, so that images can't fill my disk.
65. As a user, I want an optional age limit (1 day, 7 days, 30 days, 1 year), so that old copies expire if I want that.
66. As a user, I want "Clear history" (unpinned) and "Clear all" (including pins), both with confirmation, so that I can wipe history safely.
67. As a user, I want an optional "clear on quit", so that nothing survives a restart if I choose.
68. As a user, I want deleted content overwritten inside the database, so that it isn't trivially recoverable from the file.
69. As a user, I want my clipboard history excluded from Time Machine by default and never indexed by Spotlight, so that it doesn't spread to backups or search.
70. As a user, I want Orbit's data folder readable only by me, so that other accounts can't read my history.

### Memory and performance
71. As a user, I want Orbit's memory to stay roughly flat however large my history or how many images I scroll past, so that it never gets near Maccy's 1.6 GB.
72. As a user, I want the panels to appear within about 50 ms, with thumbnails filling in within about 100 ms, so that opening never feels laggy.
73. As a user on battery, I want Orbit to use almost no CPU and few wakeups while idle, so that it doesn't drain my battery.

### Look
74. As a user, I want panel text that's easy to read (≥ 4.5:1 contrast), the same in light and dark mode, so that Orbit has a distinctive, readable look.

### Cutover (owner)
75. As the owner, I want Orbit to run alongside Maccy during a shadow week with its own hotkey, so that I can compare them on real use.
76. As the owner, I want to switch the ⇧⌘C hotkey to Orbit at cutover phase 2 and back again if needed, so that rollback is a single step.
77. As the owner, I want Maccy's data left untouched until cutover phase 3 has run for a week, so that rollback is always possible.
78. As the owner, I want to re-pin my Maccy pins by hand during the shadow week, so that no importer is needed for v1.

### Drop-to-notch (v1.1, specified now)
79. As a user, I want the notch to highlight subtly while I'm dragging anything, so that I know I can drop there.
80. As a user, I want a drop card under the notch that adapts its text to what I'm dragging, so that I know what will be saved.
81. As a user, I want dropping onto the card to save the item into Orbit without changing my clipboard, so that I can collect things without disrupting my current paste.
82. As a user, I want an over-limit or unsupported drop to show the reason and save nothing, so that failures are clear.

---

## Implementation Decisions

### Modules
- **ClipCore** (SwiftPM package, no AppKit UI): capture policy, representation selection and caps, dedup, storage (GRDB), blob store, thumbnailer, retention and eviction, search. It's tested headless and ships a fixture command-line tool that ingests a described pasteboard snapshot and reports the outcome as JSON. Interface sketch:
  - `ingest(snapshot) → outcome`: stored / merged / own-write touch / skipped(reason). The snapshot exposes the type list first and lazy per-type data second.
  - `page(panel, cursor, query?) → rows`
  - `item(id)` / `representations(id)`
  - `pin` / `unpin` / `reorderPin` / `delete` / `clear`
  - `evict()`
  - `writePlan(id, mode: normal|plainText|copyOnly) → pasteboard plan`
- **App target** (AppKit): status item and menu; notch geometry and hover-tracking window; the two panels (`NSCollectionView` image grid, `NSTableView` text list); search bar; preview; Settings (AppKit: a window of its own, and inside the Library); the pasteboard poller; the pasteboard writer (lazy providers); `CGEvent` paste; hotkey (KeyboardShortcuts); `SMAppService`.
- **Acceptance suite** (separate target or scripts): drives the signed Release build from outside through the real pasteboard, `CGEvent` and Accessibility queries. It doesn't import app internals.
- **Bench** (`scripts/mem-gate.sh`, `bench/workload/`, `bench/budgets.json`): owner-protected; agents may not edit them.

### Capture pipeline (ClipCore)
1. **Poll** `changeCount` adaptively (DD-26), with ~20 % timer tolerance:
   - every **0.5 s while the user is active** (HID idle time < 60 s);
   - every **~2 s after 60 s without input**;
   - **not at all** while the screen is locked or the display is asleep (`NSWorkspace` notifications). On unlock or wake, poll immediately once, then resume.
2. **Own-write check, first, on the type list only:** if `com.sunnybagal.orbit.item-id` is present, or the `changeCount` equals the one recorded after Orbit's last write, touch that item (`lastCopiedAt`, move to top) and return. **No `data(forType:)` call on anything.** If the ID no longer exists, ignore the write.
3. **Skip checks on the type list** (union across items), before reading any data:
   - concealed / transient / auto-generated markers;
   - user-ignored types (default: `Pasteboard generator type`, `com.agilebits.onepassword`, `com.typeit4me.clipping`, `de.petermaurer.TransientPasteboardType`, `net.antelle.keeweb`);
   - paused / ignore-next;
   - ignored app (from `org.nspasteboard.source` if present, else the frontmost app). Default list: `com.apple.Passwords`, `com.apple.keychainaccess`.
4. **Choose representations:**
   - **Allow-list:** `public.utf8-plain-text`, `public.rtf`, `public.html`, `public.file-url` (reference only), plus **one** image representation: PNG > JPEG/HEIC/GIF (original kept) > TIFF (losslessly converted to PNG). **Only the chosen image type is read.**
   - **Unknown types:** kept verbatim.
   - **Deny-list (never read):** `com.apple.webarchive`, `Apple Web Archive pasteboard type`, `dyn.*`, `com.microsoft.ole.source.*`, Maccy's Word-link `pdf` case, and types added from shadow-week timing data.
   - **Multiple pasteboard items** merge into one item (file URLs keep one representation per file).
5. **Caps** (checked as data is read; over the cap, drop that representation, log type and size only, keep the rest):
   - allow-listed: ~50 MB per type, images included;
   - unknown: 1 MB per type and 4 MB per item.
6. **Text checks:**
   - Whitespace-only plain text without rich text → skip.
   - Regex ignore rules run on the first ~64 KB of plain text with a ~50 ms total budget. Timeout = match: skip, log nothing, mark the rule "too slow".
7. **Dedup:**
   - SHA-256 over the allow-listed representations only, in a canonical order. Volatile types (Maccy's `transientTypes` list) never take part. A copy with no allow-listed representation has no hash, so it's always stored as a new item.
   - On a hash match, the **newest copy's full representation set replaces the stored one** (unknown types included), `lastCopiedAt` = now, `firstCopiedAt` and the pin are kept, and `numberOfCopies` goes up by one.
8. **Persist:**
   - Representations over ~4 KB go to the blob store (`<sha256>`, no extension, 0600); smaller ones are stored inline.
   - The item row holds: kind (image / text panel routing), title (text prefix, file names, or image metadata like `Image · 1920×1080 · PNG · 2.3 MB`), folded preview (first ~1 KB, case- and diacritic-folded), FTS text (first ~64 KB), app, timestamps, count, pin and pin order.
9. **Thumbnail:**
   - Enqueued on **one serial background queue** with an autoreleasepool per image.
   - `CGImageSourceCreateThumbnailAtIndex`, longest side 256 px (GIF: frame 0), saved to disk.
   - Never on the main thread.
10. **Retention:**
    - Runs after capture and at launch, in the background.
    - Count limit (default 1,000 unpinned), disk budget (default 1 GB = DB + WAL + blobs), optional age limit. Oldest unpinned first; pins exempt. When pins take more than 90 % of the disk budget, unpinned clips still keep a tenth of it, so a new copy isn't removed at once; the total can then pass the budget by that tenth, or by more if the pins alone pass it.
    - Blobs are reference-counted by hash; orphans are swept at launch.
    - `PRAGMA incremental_vacuum` after each eviction batch.
11. **Never blocks the UI:** slow `data(forType:)` reads happen off the main thread, and the panels stay responsive during capture. The shadow week logs per-type read durations (type and time only).

### Schema and storage
- GRDB migrations. **The first migration sets `PRAGMA auto_vacuum = INCREMENTAL` before creating any table.** `PRAGMA secure_delete = ON` on every connection.
- FTS5 table with `tokenize='trigram remove_diacritics 1'`, verified on this Mac: system `libsqlite3` 3.54.0. If support is missing, fall back to indexing Swift-folded text.
- Queries of 1–2 characters use `LIKE` on the folded preview column, newest first, with `LIMIT`.
- Every history query is paged (keyset on `lastCopiedAt`, id). No query loads all items. One exception to keyset paging: a jump to a position looks up a single key by offset. Enforced by a CI grep and the 100k-row test.
- Data folder `~/Library/Application Support/Orbit`: 0700; contains `.metadata_never_index`; excluded from Time Machine by default (setting).

### Pasteboard writes (own writes)
- Every write path (normal paste, plain-text paste, ⌘1–9, ⌘ copy-only) writes the stored representations plus `com.sunnybagal.orbit.item-id` = the item's random ID, and `org.nspasteboard.source` = the original app.
- After each write, Orbit records the resulting `changeCount`.
- Images: the stored representation, plus **PNG and TIFF provided lazily** through a data provider.
- Plain-text mode: `public.utf8-plain-text` only (+ file URLs). If the item has no plain text, it's converted once from RTF/HTML; if it has neither, a normal paste.
- File URLs are written as separate pasteboard items.

### Paste
- Write the pasteboard, close the panels, post ⌘V via `CGEvent` (combined session state; left-⌘ flag bit; QWERTY keycode when the layout switches under ⌘).
- **No focus-return delay**: the panels never activate Orbit. If testing shows one is needed, stop and revise B8 with the owner.

### Panels and interaction
- **Placement:**
  - Notch geometry comes from the screen's safe-area / auxiliary top areas. Two non-activating `NSPanel` subclasses (~440×473 pt, shorter on small screens) hang side by side, centred under the notch; on screens without a notch they hang from the top centre of the active screen.
  - The size is set once when the panels open; no animated resize.
- **Spaces and full screen:** the panels and the hover window appear over full-screen apps and on every Space. `collectionBehavior` includes `.canJoinAllSpaces` and `.fullScreenAuxiliary`, and the window level sits above full-screen app windows. Maccy had to fix this in 2.0.
- **Hover mode:**
  - A transparent window over the notch with an `NSTrackingArea` and a ~200 ms dwell (tunable). It ignores fast pass-overs.
  - Controlled by the **"Open on hover"** setting, per screen type: **on by default for notch screens, off by default for screens without a notch** (hotkey only there).
  - The panels **don't become key**.
  - They close when the pointer has been outside the **union of the notch, both panels and the open side preview** for ~300 ms, on Esc, or after a paste. The pointer-left close applies to hover mode only.
  - Clicking the search bar switches to keyboard mode. **Pressing the hotkey while hover-opened also switches to keyboard mode.** The panels stay open and the selection is kept.
- **Keyboard mode** (hotkey): the panels become key without activating Orbit. They close on Esc (after clearing any query), a paste, or a click outside. The hotkey pressed again does **not** close them; it moves the selection down.
- **Hotkey:** ⌃⌘V during the shadow week; ⇧⌘C at cutover phase 2; configurable (must include ⌘ or ⌃). Pressing it again while open in keyboard mode moves the selection down one item. Releasing the modifiers does nothing.
- **Accessibility permission (first run and whenever it's missing):**
  - Auto-paste needs Accessibility, because posting ⌘V with `CGEvent` requires it.
  - On first run, and whenever the permission is missing, Orbit shows a short explanation of why it's needed, with a button that opens System Settings → Privacy & Security → Accessibility.
  - **Until it's granted, Return/click copies only** and shows a brief "Copied. Press ⌘V to paste" hint near the notch. It never fails silently.
  - Orbit re-checks the permission whenever the panels open, so pasting resumes as soon as it's granted, with no relaunch.
  - Capture and all other features work without the permission.
- **Routing:** any item with an image representation goes to the image panel; everything else goes to the text panel.
- **Lists:**
  - Image grid (`NSCollectionView`, cell reuse, square tiles from on-disk thumbnails, placeholders until loaded). Text list (`NSTableView`, fixed row height).
  - **Rows and tiles aren't window-drag areas.** Clicks are handled by the views, never by gesture recognisers on window background.
  - **Multi-selection is disabled** on both views (`allowsMultipleSelection = false`), so ⌘-click means copy only and ⇧-click means paste as plain text, never extending a selection.
- **Selection:**
  - The initial selection is the newest unpinned item overall.
  - ⌘1–9 = the nine newest unpinned items across both panels (badges on tiles and rows).
  - ←/→ switch panels; arrows move within a panel.
- **Keys:** Return = paste; ⇧ = plain text; ⌘ = copy only; Space = preview only when the query is empty; ⌘Y = preview always; ⌘⌫ = delete; ⌘P = pin; ⌥⌘↑/↓ = reorder pin.
- **Right-click menu:** Paste · Paste as plain text · Pin/Unpin · Preview · Delete · Add to Shelf · Add to Queue.
- **Search bar** at the top of the text panel, filtering both panels:
  - Each keystroke cancels the previous query, which runs off the main thread.
  - Matching pins appear in their own section; the selection goes to the first unpinned match, or the first pin if only pins match.
  - Empty states: "No images" / "No text matches". Return with no matches does nothing.
- **Preview:** decoded on demand at display size; released on close.
- **Decoded thumbnails:** in an `NSCache` (`totalCostLimit` ≈ 20 MB, cost = w×h×4), **emptied after the panels have been closed for 60 s** and on memory pressure.
- **Look:**
  - Dark panels with light text in the default design, the same in light and dark mode. A background texture is a small tile, never a full-size bitmap.
  - Panel text must reach **≥ 4.5:1** contrast on both panels in the default design.
  - `/design-shotgun` mockups of this layout and of the drop card come **before any UI code** (Phase 6).
- **Menu bar menu:** at least Settings, Pause capture (∞ / 15 min / 1 h), Ignore next copy, Clear history, Clear all, Quit, in this order. Others stand between them: the Library, the Workspace tools, the queue, Open on Hover, Panel Background, Delete Last Hour and About. Launch at login via `SMAppService`.

### Settings (v1)
Hotkey; open on hover (on for notch screens, off for screens without a notch); paste as plain text by default (off); history size (1,000; 100–100,000); disk budget (1 GB); age limit (off); app ignore list (pre-seeded; "all except listed" toggle); ignored types; regex rules (with "too slow" flag); clear on quit (off); Time Machine exclusion (on); launch at login; hover dwell time.

### Drop-to-notch (v1.1, after cutover)
- **During a drag:** a global `leftMouseDragged` monitor, **active only during drags**, watches the drag pasteboard's `changeCount` to highlight the notch subtly. Fallback: highlight when the drag nears the notch.
- **Privacy:** the drag pasteboard's contents are never read before the drop.
- **Card:** ~280×180 pt under the notch.
  - Black outer rounded rectangle (~20 pt radius, soft shadow); near-black inner area with a dotted grid (drawn or tiled from a tiny texture) and a dashed rounded border.
  - A dark rounded-square icon badge, a bold title and a muted subtitle. Text by kind:
    - image: "Drop to save image" · "PNG, JPEG, HEIC, GIF up to 50 MB"
    - text: "Drop to save text"
    - files: "Drop to save file"
  - No "browse" link.
- **States:**
  1. nearing → notch highlight;
  2. reaching → card appears;
  3. hovering the card → solid champagne border for every kind, icon scales up;
  4. dropped → checkmark ~0.6 s, then the card collapses and the item tops its panel;
  5. rejected → the reason in the border and subtitle; nothing saved.
- **A drop never changes the clipboard.** It goes through the same capture pipeline (privacy, caps, dedup, blob store, serial thumbnailer) and never decodes on the main thread.

### Third-party code
- `boring.notch` is **GPL-3.0**: study only, never copy.
- `NotchDrop` is **MIT**: may be adapted, keeping its notice (file header + `THIRD_PARTY_NOTICES`).
- Maccy code: the same MIT notice rule (ADR-0002).

---

## Copy exactly (Maccy 2.8.0 is the oracle)

These are checked against Maccy's behaviour (teardown references in brackets) during the shadow week.

1. Skip a copy whose type list (all items) includes `org.nspasteboard.ConcealedType`, `TransientType` or `AutoGeneratedType`, decided **before reading any data** [§1].
2. Default user-ignorable types: `Pasteboard generator type`, `com.agilebits.onepassword`, `com.typeit4me.clipping`, `de.petermaurer.TransientPasteboardType`, `net.antelle.keeweb` [§1].
3. Skip whitespace-only plain text that has no rich-text content [§1].
4. Never store `com.apple.webarchive`, `Apple Web Archive pasteboard type`, `dyn.*`, `com.microsoft.ole.source.*`; drop Word-link `pdf` [§1].
5. Merge a multi-item pasteboard into one history entry [§1].
6. A re-copy of an existing item moves it to the top, keeps `firstCopiedAt` and its pin, and increments its copy count [§3]. (What happens to its *contents* differs; see DD-8.)
7. Selecting or pasting an item from the panel moves it to the top [§3].
8. Pins are exempt from the history-size limit [§3].
9. Own writes carry `org.nspasteboard.source` and a "from this app" marker, and are recognised as own writes [§6].
10. Paste as plain text = `.string` plus file URLs [§6] (extended in DD-15).
11. File URLs are written as separate pasteboard items so multi-file paste works [§6].
12. Use the QWERTY keycode for V when the layout switches to QWERTY under ⌘ [§6].
13. App ignore list with an "ignore all except listed" mode [§1] (source detection improved in DD-18).
14. ⌘1–9 number only unpinned items, newest first [§3].
15. Poll `changeCount` at 0.5 s **while the user is active** [§1]. The idle backoff is DD-26.
16. Universal Clipboard copies are captured [§1].

## DELIBERATE_DIFFERENCES

| ID | Orbit | Maccy 2.8.0 | Decided in |
|---|---|---|---|
| DD-1 | Blobs > ~4 KB are content-addressed files on disk (no extension, 0600) | Blobs inline in SQLite | ADR-0001 |
| DD-2 | Every query paged; only visible rows in memory | Loads whole history | ADR-0001 |
| DD-3 | Thumbnails made once (256 px) on a serial queue; decoded images only in a 20 MB `NSCache`, emptied 60 s after the panels close | Full decode cached per item, kept forever | Q6, Q10 |
| DD-4 | Never decodes pixels for metadata | Decodes to answer has-image/size | Q6 |
| DD-5 | Allow-list + unknown types (1 MB/type, 4 MB/item) + deny-list; allow-listed types capped ~50 MB; only the chosen image type is read | Stores every type except a short deny-list, no caps | Q4 |
| DD-6 | One image representation (PNG > JPEG/HEIC/GIF original > TIFF→PNG); PNG/TIFF generated on paste | Stores all image types offered | Q4, Q6 |
| DD-7 | FTS5 trigram, case- and diacritic-insensitive, recency order, first 64 KB; no fuzzy/regex | In-memory exact/fuzzy/regex/mixed over titles | Q9 |
| DD-8 | Dedup by SHA-256 of allow-listed types; **newest representation set replaces stored** | Byte comparison against every item; keeps old contents | Q4 |
| DD-9 | Return/click **pastes**; ⇧ plain; ⌘ copy only; ⌥ unused | Default copy only; ⌥ paste | Q1 |
| DD-10 | Clicks handled by `NSTableView`/`NSCollectionView`; no window-drag over rows | SwiftUI tap vs window-background drag | Q1 |
| DD-11 | Notch UI: two fixed-size panels (images left, text right), no animated resize, hover and keyboard modes | Single resizable popup at the cursor, animated resize | Q10, Q11 |
| DD-12 | **No OCR (known regression):** image rows can't be found by their text. OCR is an opt-in v2 candidate | OCR on every image; text becomes the title | Q6 |
| DD-13 | Not sandboxed; data in `~/Library/Application Support/Orbit` | Sandboxed container | ADR-0001 |
| DD-14 | Own writes are recognised by `com.sunnybagal.orbit.item-id` (checked before any data read) or the recorded `changeCount`; only touch the item | Own write is re-captured and deduped | Q5 |
| DD-15 | Plain-text paste converts RTF/HTML-only items to text | Pastes normally if there's no `.string` | Q2 |
| DD-16 | Return with no search matches does nothing | Copies the query as a new item | Q9 |
| DD-17 | Hover-opened panels never take keystrokes; search bar in the text panel; resting on a text row for about 0.6 s opens a side preview; Space previews only with an empty query, ⌘Y always | Search field focused on open | Q11 |
| DD-18 | Ignore list matched against `org.nspasteboard.source` first, frontmost app as fallback; pre-seeded with Passwords and Keychain Access | Frontmost app only; empty list | Q12 |
| DD-19 | Retention: 1,000 items + 1 GB disk (DB + WAL + blobs) + optional age; `auto_vacuum` incremental | 200 items (max 999), count only | Q7 |
| DD-20 | At rest: `secure_delete`, Time Machine exclusion, `.metadata_never_index`, 0700/0600 | None of these | Q7, Q12 |
| DD-21 | Regex rules: plain text only, first 64 KB, 50 ms budget, timeout = skip + "too slow" flag | Unbounded regex over full text | Q12 |
| DD-22 | Pins: ⌘P, keyboard reorder, **no letter keys, no drag** (known regression) | Letter keys, drag reorder | Q8 |
| DD-23 | Hotkey ⌃⌘V during the shadow week, then ⇧⌘C; repeat press moves down; **no release-to-select** | ⇧⌘C; cycle mode selects on release | Q3 |
| DD-24 | **Not in v1 (known regressions):** paste stack / multi-select, inline item editing, footer bar, popup-position options, app icons in rows, import from Maccy | Present | Q10, Q13 |
| DD-25 | No focus-return delay before ⌘V (same as Maccy; recorded because the skill suggested ~60 ms) | No delay | Q14 |
| DD-26 | **Adaptive poll:** 0.5 s while active (HID idle < 60 s), ~2 s after 60 s idle, no polling while the screen is locked or the display sleeps | Fixed 0.5 s, always | Budget freeze (2026-12-01) |

The owner decides whether any newly found diff is a bug or deliberate. Anything not in this table that differs from the copy-exactly list is a bug.

---

## Budgets and measurement method

**Method** (`honest-memory-benchmarking`):
- Measure the **empty-shell baseline** first (status item, notch hover window, both empty panels, no DB), then calibrate and **freeze the budgets in `bench/budgets.json`**. Only the owner may change that file, the workload or the gate.
- **Frozen 2026-12-01** against the shell baseline `bench/results/aa9010b-shell.json` (idle 13.09 MiB). MB means MiB.
- Gate runs **record the power source** and run **on AC power** for comparability. The local Mac is authoritative for the gate; CI is a second opinion.
- Signed Release build in `/Applications`, fresh launches, **n ≥ 5**, report the **median and min–max**, run alternately with Maccy on the same fixture.
- **Pass = median ≤ budget, with no single run more than 10 % over.**
- Primary memory metric: `phys_footprint` (and the peak) from `footprint`. Latency from `os_signpost` intervals, ≥ 100 trials, p50 and p95.
- Reports state scope and exclusions and make no claim beyond the data.

**Fixture:** 1,000 items: 100 images (including ten 5K screenshots), 20 file items, 10 unknown-type items, the rest text and rich text.

| # | Metric | Budget |
|---|---|---|
| B1 | Idle footprint with the fixture, 120 s after launch | ≤ shell + 15 MB |
| B2 | After 50 opens/closes (25 hotkey / 25 hover) + scrolling both panels, measured 90 s after the last close | ≤ B1 + 5 MB |
| B3 | Peak during a burst of 20 × 5K screenshots, 1 s apart | ≤ B1 + 120 MB |
| B4 | Hotkey → panels visible | p95 ≤ 50 ms |
| B5 | Hover dwell finished → panels visible | p95 ≤ 50 ms |
| B6 | Visible thumbnails filled | p95 ≤ 100 ms after appear |
| B7 | Keystroke → results at 100,000 rows | p95 ≤ 50 ms |
| B8 | Return/click → ⌘V posted | p95 ≤ 30 ms, no focus-return delay; 50/50 correct in TextEdit, Safari, Terminal |
| B9 | Copy → visible in Orbit, **while the user is active** | ≤ 1 s |
| B10 | 100,000 vs 1,000 rows | footprint + ≤ 2 MB; B4 and B7 unchanged within noise |
| B11 | CPU over 10 min, pointer still / moving; idle wakeups/sec (`top -stats idlew`) while active and while idle | CPU ≤ 0.3 % / ≤ 1 %; wakeups **≤ 2.5/s active, ≤ 0.6/s idle** (DD-26). Hover uses an `NSTrackingArea` (no global `mouseMoved` monitor); poll timer tolerance ~20 % |
| B12 | `leaks` after the B2 workload | 0 in app code |
| B13 | Seed past the 1 GB budget; eviction | DB + WAL + blobs under budget; oldest unpinned first; pins untouched; no orphan blobs |

**Gaming the verifier is a failed review:** shrinking the fixture, disabling images, capping history below the settings, or making thumbnails useless to meet a budget.

---

## Testing Decisions

**What makes a good test:** it checks behaviour visible from outside the module under test (the pasteboard, the database's observable state through ClipCore's API, what lands in the target app) and never implementation details. Assertions are never weakened to make a change pass. Every bug fix comes with a regression test that fails on the old code. Diff and debug records describe shape, never content.

**Seams.** Fewest possible, highest first. **Owner to confirm at review.**
1. **ClipCore's public API**, driven by **synthetic pasteboard snapshots**: a type list plus lazy per-type data providers that **record whether they were read and when**.
   - Covers capture policy, caps, deny-list, own-write detection, dedup, retention and eviction, search, paging and the write plans.
   - Fast (`swift test`, < 5 s) and also reachable through the fixture CLI.
   - The recording providers prove "never read before deciding" without mocking internals.
2. **The acceptance suite against the installed Release app**, from outside: the real `NSPasteboard`, `CGEvent` input and Accessibility queries of TextEdit, Safari and Terminal.
   - Covers focus, paste, hover vs keyboard mode, the panels, and the privacy end-to-end checks.
   - Doesn't import app code or share its mocks.
3. **The bench gate** (`scripts/mem-gate.sh`) for B1–B13. Owner-protected.

**Required tests:**

| Area | Test |
|---|---|
| Clicks | A click with 0–3 px of movement pastes, 50/50 (Q1, DD-10) |
| Clicks | ⌘-click copies only and ⇧-click pastes plain text; neither selects more than one row or tile (multi-selection disabled) |
| Permission | Accessibility denied → Return/click copies only, the "press ⌘V" hint appears, the explanation offers to open System Settings, and nothing is posted with `CGEvent`. Granting it later → the next Return pastes without a relaunch |
| Spaces | Panels open by hotkey and by hover over a full-screen app (e.g. Safari full screen) and on a second Space, and paste into that app |
| Hover | The pointer moving from the left panel to the right panel doesn't close them; leaving the union for ~300 ms does. Hotkey while hover-opened → keyboard mode, panels stay open |
| Hover | "Open on hover" off → dwelling on the notch doesn't open the panels; default is off on a screen without a notch |
| Own writes | One test **per write path** (normal, plain text, ⌘1–9, ⌘ copy-only): the marker is present, nothing new is created, contents are unchanged, the item moves to the top (Q5) |
| Own writes | Marker stripped by the receiving app → the recorded-`changeCount` guard still treats it as an own write (Q5) |
| Own writes | Capture never calls the lazy TIFF provider of Orbit's own write (Q5) |
| Privacy | Concealed, transient and auto-generated copies: no `data(forType:)` read, nothing in the DB or blob store |
| Privacy | Ignored-app copies, paused copies and regex matches: nothing stored, nothing logged |
| Privacy | Regex timeout → copy skipped, rule flagged "too slow" (Q12) |
| Representations | Caps: unknown type over 1 MB dropped; unknown types over 4 MB per item; allow-listed over 50 MB dropped; image choice order; TIFF→PNG lossless round-trip; GIF kept; file URL = reference only (Q4, Q6) |
| Dedup | Same content re-copied with extra unknown types → stored set replaced, item at top, pin kept (Q4) |
| Selection | With 3 pins, hotkey → Return pastes the newest copy (Q8) |
| Search | Hotkey → type a query → Return pastes into the previous app, which stays frontmost (TextEdit, Safari, Terminal) (Q9) |
| Search | Diacritic and case folding agree between the 1–2 char and 3+ char paths; only-pins-match selects the first pin; clearing returns to the newest unpinned (Q9) |
| Focus | Panels hover-opened → keystrokes typed in TextEdit arrive in TextEdit (Q11) |
| Keys | Hotkey-open → Space with an empty query opens the preview; typing "a b" puts "a b" in the query (Q11) |
| Paging | Seed 100,000 rows → B4, B7 and B10 hold (Q7) |
| Retention | B13 eviction; pins untouched; no orphan blobs; `incremental_vacuum` shrinks the file (Q7) |
| At rest | Data folder 0700, files 0600, `.metadata_never_index` present, Time Machine exclusion set, blob files have no extension (Q12) |
| Leaks | Rows and tiles deallocate; `leaks` 0 in app code after the B2 workload |

**Prior art:** none in this repo yet. Maccy's `MaccyTests` (for example, `HistoryDecoratorTests` deallocation checks from PR #1552) are the pattern for the deallocation tests. We reimplement; we don't copy.

---

## Out of Scope (v1)

- **Code in this phase.** Spec only, until the owner approves.
- **Search:** OCR and OCR search (v2 candidate); fuzzy and regex search; matches beyond the first ~64 KB of a copy.
- **Pins:** letter keys; drag reorder.
- **Panel features:** paste stack / multi-select; inline editing; footer bar; popup-position options; app icons in rows.
- **Migration:** import from Maccy (later opt-in candidate, Full Disk Access only during import).
- **Other:** app-level encryption (FileVault covers it); detecting secrets by pattern; auto-expiry of "sensitive-looking" items; "unlimited" history.
- **Distribution:** Developer ID signing, notarization, Homebrew, Sparkle (ADR-0002, deferred).
- **Drop-to-notch:** specified here, **built in v1.1** after cutover.
- **`secure_delete`:** not an SSD-level guarantee.

## Further Notes

- **Cutover** (`replacement-parity-testing`):
  1. **Phase 1, the shadow week** (≥ 7 days): both apps capture; Maccy owns ⇧⌘C; Orbit uses ⌃⌘V. Watch for ⌃⌘V conflicts and log per-type read times.
  2. **Phase 2:** Orbit takes ⇧⌘C and Maccy's binding is removed in the same step.
  3. **Phase 3:** remove Maccy.
  
  Rollback = swap the hotkey back. Maccy's data stays untouched until phase 3 has run for a week.
- **Parity diff records** (shadow week) hold shape only: `{event_id, stage, uti, ours, theirs, len_ours, len_theirs, first_diff_byte, sha256_prefix}`, in a 0600 log with rotation.
- **Next artifacts after approval:**
  - `features.json` (one end-to-end behaviour per entry, all `"passes": false`; agents may only flip `passes`);
  - the ClipCore package with the recording snapshot harness;
  - `scripts/mem-gate.sh`, `bench/workload/` and the empty-shell baseline;
  - then Phase 6 `/design-shotgun` before any UI code.
- **Facts to recheck at build time:** the `remove_diacritics` support in whatever SQLite GRDB links; notch geometry APIs on the minimum OS (macOS 15).
- **Triage labels** (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`) exist on GitHub. Work items are tracked in `features.json` and GitHub issues.

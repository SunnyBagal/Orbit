# Grill log: Phase 2 decisions

Started 2026-11-30. One question at a time; each entry records the question, the recommendation, the owner's decision, and the reasoning. These decisions feed `SPEC.md`.

## Context given by the owner

- During the shadow week, Maccy keeps ⇧⌘C, so Orbit needs a different temporary hotkey.
- D5 lean: an allow-list of known types, plus keeping unknown pasteboard types verbatim under a ~1 MB cap, so pastes into apps with private types (Office, Figma, Notion) keep working.
- Maccy auto-paste test result: not provided (see Q1).

## Decisions

### Q1: Default action and modifier map (settled)

**Decision:** accepted as recommended.

| Input | Action |
|---|---|
| Return / click | Paste into the previously focused app |
| ⇧ Return / ⇧ click | Paste as plain text (details in Q2) |
| ⌘ Return / ⌘ click | Copy only, no paste |
| ⌘1…⌘9 | Paste the item at that visible position |
| Esc | Close, no action |

- Maccy's ⌥ = paste mapping is dropped.
- D9 is kept regardless of the auto-paste test: `NSTableView` click handling, the panel draggable only by its header, and an acceptance test where a click with 0–3 px of movement pastes 50/50 times.
- **Open fact:** the owner's Maccy auto-paste test result wasn't given. It doesn't change the decision, because D9 is justified by the code (teardown §5).

**Why:** the one-click/one-keystroke goal. Teardown §5 shows two separate causes of missed clicks (copy-only default, drag vs tap), so both get fixed.

### Q2: Paste as plain text (settled)

**Decision:** accepted as recommended.
1. ⇧ Return / ⇧ click writes only `public.utf8-plain-text` (plus file URLs if the item has them), then pastes.
2. No `.string` but RTF or HTML present: convert to plain text once at paste time. Neither (image only): paste normally.
3. Text is used verbatim: no trimming, newlines kept.
4. Orbit's own write carries the Orbit marker type and dedups onto the original item, so there's no new entry; the item moves to the top.
5. Setting "Paste as plain text by default", **off** by default. When on, ⇧ swaps meaning (pastes with formatting).

**Why:** matches Maccy's `clearFormatting` behaviour (teardown §6) and fixes its gap for RTF/HTML-only items.

### Q3: Hotkey and cycle mode (settled)

**Decision:** accepted as recommended.
- **Shadow week:** ⌃⌘V. Rejected alternatives: ⇧⌘V (Paste and Match Style) and ⌥⌘V (Finder Move Item Here). Watch for app conflicts during the shadow week.
- **At cutover phase 2:** Orbit takes ⇧⌘C and Maccy's binding is removed in the same step. Configurable in Settings (KeyboardShortcuts recorder). Must include ⌘ or ⌃.
- **Cycle:** pressing the hotkey again while the panel is open moves the selection down one row. Releasing the modifiers does nothing; Return or a click pastes. Release-to-paste can be an opt-in later, not v1.

**Why:** avoid clashing with Maccy and with standard paste shortcuts; with paste as the default, release-to-select makes accidental pastes too easy.

### Q4: Which pasteboard types to store (D5) (settled, with owner changes)

**Decision:** the owner's lean (allow-list + unknown types kept verbatim), with guardrails and four owner changes.

- **Allow-list:** `public.utf8-plain-text`, `public.rtf`, `public.html`, images (see change 2), `public.file-url`.
  - Each allow-listed type has a sanity cap of **~50 MB** (same as the image limit; confirmed in Q6). Over the cap, that type is dropped and only its type and size are logged. *(Owner change 3.)*
- **Unknown types:** stored verbatim when ≤ 1 MB per type and ≤ 4 MB of unknown types per item. Over the cap, that type is dropped and the rest of the item is kept; type and size are logged.
- **Deny-list (never read):**
  - concealed, transient or auto-generated markers: the whole copy is skipped;
  - `com.apple.webarchive`, `Apple Web Archive pasteboard type`, `dyn.*`, `com.microsoft.ole.source.*`;
  - Maccy's Word-link `pdf` case;
  - any type added from shadow-week timing data.
- **Images:** store **one** representation. *(Owner change 2.)*
  - Prefer PNG.
  - TIFF only: losslessly convert to PNG.
  - On paste, provide PNG and generate TIFF on demand (lazy data provider).
- **`public.file-url`:** store the URL reference only, never file contents. *(Owner change 4.)*
- **Dedup hash:** allow-listed types only. Volatile types (Maccy `transientTypes`) never take part.
- **On a hash match:** the newest copy's **full type set, unknown types included, replaces the stored one**, and the item moves to the top. Never drop richer data because the text matched. *(Owner change 1; differs from Maccy, which keeps the old contents (`History.swift:170-173`), so it is a new deliberate difference.)*
- **Storage:** blobs over ~4 KB go to the content-addressed blob store on disk, unknown types included.
- **Privacy:** unknown types are content.
- **Non-blocking capture (spec requirement):** capture never blocks the panel UI. A slow `data(forType:)` read must not stall opening, scrolling or pasting.
- **Shadow week:** log `data(forType:)` read time per type (type and duration only).

**Consequence to confirm (raised in Q5):** "newest type set replaces stored" must not apply to Orbit's own pasteboard writes. A plain-text paste writes a reduced set and would wipe the item's rich data. Hash dedup (allow-listed types) also wouldn't match a reduced write. Proposed: Orbit's own writes are recognised by the Orbit marker type carrying the item ID. They never create or replace contents; they only move that item to the top.

**Why:** keep Maccy's paste fidelity for apps with private types, without lazy-render cost, dedup breakage or database bloat.

### Q5: Orbit's own pasteboard writes (settled, with owner additions)

**Decision:**
- **Marker.** Every Orbit write includes the private type `com.sunnybagal.orbit.item-id` = the item's internal random ID (not content), plus `org.nspasteboard.source` = the item's original app.
- **Check the marker first.** Capture checks the **type list** for `com.sunnybagal.orbit.item-id` before anything else, and returns **before calling `data(forType:)` on any type**. Reading our own lazily provided TIFF would otherwise call back into Orbit. *(Owner addition 1.)*
- **Own write = touch only.** On our own write: no create, no replace, no hash. Only update `lastCopiedAt` and move the item to the top. If the ID no longer exists, ignore the write.
- **Backup guard.** After every Orbit write, record the resulting `changeCount`. If the next poll sees exactly that `changeCount`, treat it as our own write even if the marker is missing (some apps strip private types). *(Owner addition 2.)*
- **Every write path includes the marker:** normal paste, plain-text paste, ⌘1–9, and ⌘-copy-only. **One test per write path.** *(Owner requirement.)*

**Why:** keeps Q4 change 1 ("never drop richer data") true for Orbit's own reduced writes, and avoids re-entrant lazy-provider reads.

### Q6: Image policy (settled, with owner additions)

**Decision:**
- **(a) Choosing the representation.** Order: PNG > JPEG/HEIC/GIF (kept as the original) > TIFF (converted losslessly to PNG). Only the chosen type is read, so the others are never lazily generated. On paste, provide the stored type plus PNG/TIFF on demand.
- **GIF.** `public.gif` is an image type: keep the original, thumbnail from frame 0, paste the original back. *(Owner addition 3.)*
- **(b) Cap.** 50 MB of encoded bytes per image. Over the cap, the image type is dropped (type and size logged) and the rest of the item is kept.
- **(c) Thumbnails.** One per blob, made once at capture with `CGImageSourceCreateThumbnailAtIndex`, longest side 256 px, saved on disk.
  - Generated on **one serial background queue** with an **autoreleasepool per image**, so a burst of large screenshots never holds more than one full decode at a time. *(Owner addition 1.)*
- **(d) Memory.** Decoded thumbnails only in an `NSCache` with `totalCostLimit` ≈ 20 MB (cost = w×h×4), emptied when the panel closes and on memory pressure.
- **(e) Preview.** Decoded on demand at display size; released when the preview closes.
- **(f) OCR.** None in v1. An image row's title is metadata, e.g. `Image · 1920×1080 · PNG · 2.3 MB`.
  - Recorded in DELIBERATE_DIFFERENCES as a **known regression vs Maccy** (image rows can't be searched by text). OCR is an opt-in v2 candidate. *(Owner addition 4.)*
- **The panel never waits on thumbnails.** Text rows and image placeholders show immediately; thumbnails load asynchronously. *(Owner addition 2.)*
  - **Panel-open latency** is measured hotkey → panel visible: p95 ≤ 50 ms.
  - **Thumbnail fill** for visible rows: ~100 ms target, measured separately.

**Why:** removes Maccy's retention paths (teardown §4) and keeps worst-case peaks bounded during capture bursts.

### Q7: Retention (settled, with owner additions)

**Decision:**
- **Count limit:** unpinned items, default **1,000**, setting range 100–100,000. No "unlimited" in v1.
- **Disk budget:** default **1 GB**, measured as **DB file + WAL + blob files** (not blobs alone). *(Owner addition 2.)* Over budget: evict the oldest unpinned items by `lastCopiedAt` until under.
- **Age limit:** optional, **off** by default (1 d / 7 d / 30 d / 1 y).
- **Pins are exempt** from all limits.
- **Eviction** runs on capture and on launch, in the background, never on the panel path.
- **Blob files** are reference-counted by hash: deleted when nothing references them, with an orphan sweep on launch.
- **SQLite housekeeping:**
  - `PRAGMA auto_vacuum = INCREMENTAL`, set in the **first migration**, before any table exists.
  - `PRAGMA incremental_vacuum` after each eviction batch. *(Owner addition 2.)*
  - `PRAGMA secure_delete = ON`, so deleted content is overwritten inside the DB file. *(Owner addition 3.)*
  - **Documented limit:** this is not an SSD-level guarantee (wear levelling, snapshots, and blob files deleted through the filesystem aren't overwritten).
- **FTS** indexes only the first **~64 KB** of text per item. Matches deeper inside huge copies are **out of scope**. *(Owner addition 1.)*
- **Clear history** = unpinned items plus unreferenced blobs, with confirmation. **Clear all** includes pins.
- **Acceptance:** seed 100,000 rows; panel-open latency and footprint must not grow with row count.

**Why:** paging makes RAM independent of history size, so limits exist for disk and privacy.

### Q8: Pins (settled, with owner changes)

**Decision:**
- **Toggle** with ⌘P on the selected row (in-panel only, not global), or from the right-click menu.
- **Pins section** at the top, ordered by pin time. Reorder with ⌥⌘↑ / ⌥⌘↓. No drag and drop in v1.
- **⌘1–9 number only unpinned rows** (Maccy behaviour): ⌘1 is always the most recent copy, stable when pins change. Pins show no number in v1. *(Owner change 1.)*
- **Initial selection** on panel open is the **most recent unpinned item, never a pin**, so hotkey → Return always pastes the last copy. A repeated hotkey press (Q3) moves down from there. *(Owner change 2.)*
  - **Acceptance test:** with 3 pins present, hotkey → Return pastes the newest copy.
- **No letter keys** in v1 (v2 candidate: ⌘+letter on Maccy's safe set).
- **Pins are exempt** from retention (Q7). A re-copy of a pinned item refreshes its type set under the Q4 rule and keeps the pin.
- **During search,** matching pins appear in their own section above the other results.

**Why:** a stable ⌘1 and a predictable "hotkey → Return = last copy" matter more than numbering pins.

### Q9: Search (settled, with owner additions)

**Decision:**
- **(a) Matching.** Case- and diacritic-insensitive substring match. No fuzzy or regex in v1; this is a deliberate difference (Maccy offers exact, fuzzy, regex and mixed).
  - **Fact checked (owner addition 1), 2026-12-01 on this Mac:** the system `/usr/lib/libsqlite3.dylib` is **3.54.0**. `CREATE VIRTUAL TABLE … USING fts5(x, tokenize='trigram remove_diacritics 1')` succeeds, and `creme`, `BRULEE` and `unic` all match `Crème Brûlée Ünïcode`. Checked with a Swift binary linked against the system lib (`otool -L`). **So FTS uses `remove_diacritics 1`.**
  - **Consistency:** SQLite `LIKE` folds ASCII case only and never folds diacritics. So the 1–2 character path queries a **preview column stored case- and diacritic-folded in Swift**, giving the same results as FTS. If the system SQLite ever loses `remove_diacritics` support, FTS indexes that same folded text instead (the owner's fallback).
- **(b) Order.** Recency (`lastCopiedAt`), not relevance. Matching pins get their own section on top. Results are paged.
- **(c) Searchable:** item text (plain, or extracted once at capture from RTF/HTML), file names and paths, the image metadata title. **Not searchable:** app names, unknown/private types.
- **(d) 1–2 character queries:** `LIKE` on the folded preview column (first ~1 KB), newest first with `LIMIT`. Matches beyond 1 KB need a 3rd character.
- **(e) Typing.**
  - The search field is focused on open. Each keystroke runs a query off the main thread and cancels the previous one.
  - Target: **p95 ≤ 50 ms** keystroke → updated results at 100,000 rows.
  - Selection goes to the first unpinned match. **If only pins match, the first pin is selected; clearing the query returns the selection to the newest unpinned item.** *(Owner addition 2.)* Matched text is bolded.
- **(f) Return with no matches:** does nothing. Deliberate difference: Maccy copies the query as a new item (`AppState.swift:75-78`).
- **Acceptance test (owner addition 3):** hotkey → type a query → Return pastes into the previously frontmost app (TextEdit, Safari, Terminal), **and that app stays frontmost the whole time.** The panel is an `NSPanel` subclass that can become key without activating Orbit.

### Q10: UI direction (settled: owner's design replaces the proposal; OPEN items in Q11)

**Decision:** the owner's notch design, folded into the spec as given. Summary:

**Trigger and placement**
- Orbit lives at the notch.
- Panels open when the pointer rests on the notch area for ~200 ms (tunable), or with the hotkey. Quickly passing over menu bar items next to the notch must not open them.
- Close: the pointer leaves the notch-plus-panels area for ~300 ms, Esc, or after a paste.
- Screens without a notch: same layout, hanging from the top centre of the active screen.
- Earlier rules still apply: non-activating panels, the previous app stays frontmost, Return/click pastes into it.

**Layout**
- Two panels hang from the menu bar either side of the notch: **left = images, right = text.** Both newest first.
- Each is a rounded rectangle (~20 pt radius), starting at ~440×360 pt (tuned in Phase 6).
- Left: image grid (`NSCollectionView` with cell reuse, square tiles from the on-disk thumbnails). Right: text list (`NSTableView`, fixed row height).
- **Routing:** any item with an image type → left. Everything else (text, rich text, HTML, files, unknown) → right.
- **Keyboard:**
  - ←/→ switch panels; arrows move within a panel; Return pastes; Space previews; ⌘⌫ deletes.
  - Initial selection = the newest copy overall, in whichever panel it lives (consistent with Q8: never a pin).
  - ⌘1–9 = the 9 newest unpinned items across both panels; the badge shows on the tile or row.
- **Pins:** a section at the top of each panel.

**Look**
- Left: red with a grainy texture. Right: blue (owner's reference image) with a slightly grainier texture. Black text on both. Same colours in light and dark mode.
- Grain = a small tiled noise texture, never a full-size bitmap; it must not move the memory budget.
- **Contrast:** black text must pass **4.5:1** on both colours. Black on the reference blue is about 3:1, so the blue gets adjusted (or the text becomes larger and semibold). Check the red too. Verified in Phase 6.
- Phase 6 `/design-shotgun` produces mockups of this layout and of the drop card **before any UI code.**

**Memory change (overrides Q6 (d) and skill rule 6)**
- The thumbnail cache is emptied after the panels have been **closed for 60 s**, or under memory pressure. Not on every close, because hover opens the panels often.

**Drop-to-notch (v1.1 milestone, right after cutover; specified now, built later)**
- **During a drag:** while anything is being dragged, the notch highlights subtly without opening.
  - Detection: the drag pasteboard's `changeCount` during `leftMouseDragged`, via a global event monitor.
  - Fallback: highlight when the dragged item nears the notch.
  - **Privacy:** the drag pasteboard's contents are never read before the drop.
- **Drop:** the drop card appears, and dropping saves the item into Orbit (images left, text/files right). **The clipboard does not change.**
- **Same pipeline** as copies: privacy rules, dedup, blob store, serial thumbnail queue. Never decode on the main thread.
- **Card:**
  - ~280×180 pt below the notch: a white outer rounded rectangle (~20 pt radius, soft shadow), an off-white inner area with a subtle dotted grid and a dashed rounded border.
  - Centre: a white rounded-square button with an upload-arrow icon, a bold title and a muted subtitle. No "browse" link.
  - Text by kind:
    - image: "Drop to save image" · "PNG, JPEG, HEIC, GIF up to 50 MB"
    - text: "Drop to save text"
    - files: "Drop to save file"
- **States:**
  1. A drag nears → the notch highlights.
  2. The drag reaches the notch → the card appears.
  3. Hovering the card → the dashed border goes solid (red for images, blue for text) and the icon scales up slightly.
  4. Dropped → checkmark for ~0.6 s, then the card collapses into the notch and the item tops its panel.
  5. Unsupported or over the cap → the border and subtitle show the reason ("Too large: max 50 MB"); nothing is saved.
- The dot pattern is drawn or tiled from a tiny texture, never a full-size bitmap.

**References: licence facts (checked 2026-12-01 with `gh api repos/...`)**
- `TheBoredTeam/boring.notch`: **GPL-3.0**. Study only; **no code may be copied** into MIT Orbit.
- `Lakr233/NotchDrop`: **MIT**. Code may be adapted, keeping its copyright notice in the file header and in `THIRD_PARTY_NOTICES` (ADR-0002).

**Agent interpretations (flagged for the owner)**
- The "pointer leaves for ~300 ms" close applies to **hover-opened** panels. Hotkey-opened panels close on Esc, paste, or a click outside. *(Corrected at spec review: the hotkey again moves the selection down, it doesn't close.)* Otherwise a hotkey open with the pointer elsewhere would close at once.
- Search filters **both** panels.
- Initial selection follows Q8 (never a pin).

### Q11: Search placement (Q10 OPEN item) and focus on hover-open (settled, with owner additions)

**Decision:**
- **(a) Two modes.**
  - **Hover-open = mouse-only mode.** The panels do **not** become key, so keystrokes stay in the frontmost app. Click pastes; scrolling works.
  - **Hotkey-open = keyboard mode.** The panels become key without activating Orbit. Arrows, Return, ⌘1–9 and type-to-search all work.
  - Clicking the search pill or magnifier in hover mode switches to keyboard mode.
  - This **overrides Q9 (e)** "search field focused on open" for hover-opens.
- **Mouse access in hover mode.** A right-click menu on every tile and row: **Paste · Paste as plain text · Pin/Unpin · Preview · Delete.** *(Owner addition 2.)*
- **(b) Search pill** hangs under the notch, centred between the panels, about the notch's width, and filters both panels.
  - **Keyboard mode:** the pill shows faintly with a "Type to search" placeholder. *(Owner addition 3.)*
  - **Hover mode:** only a small magnifier shows; clicking it enters keyboard mode.
  - Esc clears the query first; a second Esc closes the panels.
  - Empty states per panel: "No images" / "No text matches".
  - Rejected: search at the top of the right panel (suggests text-only search, uneven panels).
- **Preview keys.** **Space previews only when the query is empty**; once there's a query, Space is a character. **⌘Y toggles preview in any state.** *(Owner addition 1; amends Q10 "Space previews".)*
- **Acceptance tests:**
  - (i) With the panels hover-opened, keystrokes typed in TextEdit arrive in TextEdit.
  - (ii) Hotkey-open → Space with an empty query opens the preview; typing "a b" puts "a b" in the query.

**Why:** hover-to-open must never steal keystrokes, and search should belong to neither panel.

### Q12: Privacy features (settled, with owner additions)

**Decision:**
- **(a) App ignore list.**
  - **Pre-seeded** (visible and removable) with Apple Passwords and Keychain Access. *(Owner addition 1.)*
    - **Fact (2026-12-01, `defaults read <app>/Contents/Info CFBundleIdentifier`):** `com.apple.Passwords` at `/System/Applications/Passwords.app`; `com.apple.keychainaccess` at `/System/Library/CoreServices/Applications/Keychain Access.app`.
  - Apps are added with an app picker. "Ignore all except listed" is a toggle.
  - The source app is taken from `org.nspasteboard.source` when present, falling back to the frontmost app. This fixes Maccy's frontmost-only check (teardown §1).
- **(b) Regex ignore.** Empty by default. Evaluated in memory against the plain-text type only, and a match logs nothing.
  - Runs on the **first ~64 KB** of plain text only, with a **~50 ms total budget per copy**. *(Owner addition 2.)*
  - **On timeout:** treat it as a match (skip the copy, log nothing about content) and mark the rule **"too slow"** in Settings.
  - *Implementation note:* `NSRegularExpression` can't be cancelled from outside. Use `enumerateMatches` with `.reportProgress` and stop the block once the budget is spent.
- **(c) Pause** (menu bar menu): Pause capture (until resumed / 15 min / 1 h) and Ignore next copy. A subtle paused indicator shows at the notch.
- **(d) Clear on quit:** a setting, off by default.
- **(e) Storage at rest.**
  - `~/Library/Application Support/Orbit`: folder 0700, files 0600.
  - Excluded from Time Machine by default (`isExcludedFromBackup`); this can be turned off.
  - **Blob files have no file extensions** (the UTI lives in the database). *(Owner addition 3.)*
  - The data folder contains a **`.metadata_never_index`** file, so Spotlight never indexes clipboard content. *(Owner addition 3.)*
  - **Non-goal:** app-level encryption in v1; FileVault covers data at rest.
- **(f) Universal Clipboard** (`com.apple.is-remote-clipboard`): captured like any copy.
- **(g) Not in v1:** auto-expiry of "sensitive-looking" items, and secret detection by pattern.

### Q13: Migration from Maccy (settled)

**Decision:**
- **Not in v1** (not a permanent non-goal): Orbit starts empty and fills during the shadow week.
- **Pins:** re-pinned by hand during the shadow week (copy again, then ⌘P).
- **Rollback:** Maccy's data stays untouched until cutover phase 3 has run for one week. Rollback = swap the hotkey back.
- **Later candidate:** an opt-in importer for open-source users with large Maccy histories, needing Full Disk Access only for the duration of the import.

**Why:** Maccy's store is TCC-protected, the owner's history was cleared, and the shadow week builds Orbit's own history.

### Q14: Budgets and measurement method (settled, with owner changes)

**Method:**
- Calibrate once against the **empty-shell baseline** (status item, notch hover window, both empty panels, no DB), then freeze in `bench/budgets.json` (owner-only).
- Signed Release build in `/Applications`, fresh launches, **n ≥ 5, median and min–max**, run alternately with Maccy on the same fixture.
- **Pass = median ≤ budget, with no single run more than 10% over.**

**Fixture** (`bench/workload/`): 1,000 items, of which 100 are images (including ten 5K screenshots), 20 file items and 10 unknown-type items.

| # | Metric | Budget |
|---|---|---|
| B1 | Idle `phys_footprint` with the fixture, 120 s after launch | ≤ shell + 15 MB |
| B2 | 50 opens/closes (25 hotkey / 25 hover) + scrolling both panels; measured 90 s after the last close | ≤ B1 + 5 MB |
| B3 | Peak during a burst of 20 × 5K screenshots, 1 s apart | ≤ B1 + 120 MB |
| B4 | Hotkey → panels visible | p95 ≤ 50 ms, ≥ 100 trials |
| B5 | Hover dwell finished → panels visible | p95 ≤ 50 ms |
| B6 | Visible thumbnails filled | p95 ≤ 100 ms after panels appear |
| B7 | Keystroke → results at 100,000 rows | p95 ≤ 50 ms |
| B8 | Return/click → ⌘V posted | p95 ≤ 30 ms; 50/50 correct pastes in TextEdit, Safari, Terminal |
| B9 | Copy → visible in Orbit | ≤ 1 s |
| B10 | 100,000 vs 1,000 rows | footprint + ≤ 2 MB; B4/B7 unchanged within noise |
| B11 | Idle CPU over 10 min (pointer still / moving) **and idle wakeups/sec** | ≤ 0.3 % / ≤ 1 %; wakeups budget calibrated from the empty shell |
| B12 | `leaks` after the B2 workload | 0 in app code |
| B13 | Disk: seed past the 1 GB budget, let eviction run | DB + WAL + blobs back under budget; oldest unpinned evicted first; pins untouched; no orphan blob files |

**Owner changes:**
1. **B8: no focus-return delay** in the paste path. The panels never activate Orbit, so the previous app keeps focus. **If testing shows a delay is needed, stop and tell the owner, so B8 is revised openly.** (This supersedes the skill's "~60 ms" note.)
2. **B11 mechanisms:**
   - Hover detection uses an **`NSTrackingArea` on a transparent window over the notch**, not a global `mouseMoved` monitor.
   - The global `leftMouseDragged` monitor is **v1.1 only** (drop-to-notch) and **active only during drags**.
   - The `changeCount` poll timer gets **~20% tolerance** so wakeups coalesce.
   - Idle wakeups/sec are measured with `top -stats wakeups` or `powermetrics`.
3. **B13 added** (disk eviction).

## Spec review (2026-12-01): approved with fixes

- **Seams:** all three approved (ClipCore API with recording snapshots; outside-in acceptance suite; bench gate).
- **DD-1–DD-25:** match the owner's intent, including the marked regressions (DD-12, DD-22, DD-24).
- **Q10 interpretations confirmed:** the ~300 ms pointer-left close applies to hover mode only; the search pill filters both panels.

**Fixes applied to `SPEC.md`:**
1. Hotkey pressed again in keyboard mode **moves the selection down**; it was removed from the close list. Hotkey pressed while hover-opened → switch to keyboard mode.
2. **Accessibility:**
   - On first run, or when the permission is missing, explain why it's needed and open System Settings → Accessibility.
   - Until it's granted, Return/click copies only and shows a "press ⌘V" hint; never fail silently.
   - Test with the permission denied.
3. **Spaces and full screen:** panels appear over full-screen apps and on every Space (`.canJoinAllSpaces`, `.fullScreenAuxiliary`). Requirement plus test.
4. **"Open on hover" setting:** default on for notch screens, off on screens without a notch.
5. **Hover pointer-left region** = the union of the notch, both panels and the gap between them.
6. **Multi-selection disabled** on `NSCollectionView`/`NSTableView`, so ⌘-click = copy only and ⇧-click = plain text. Test added.
7. Solution wording: "menu-bar-less" → "Dock-less" (it has a status item and a menu).

## Budget freeze and infra decisions (2026-12-01, owner)

1. **Budgets frozen** with the proposed values (B1 ≤ 28.0 MiB; B2 ≤ B1 median + 5 and ≤ 33.0; B3 ≤ B1 median + 120 and ≤ 148; B10 + 2.0; B11 CPU 0.3 % / 1 %; B4–B9, B12, B13 unchanged; MB = MiB). One change to B11 wakeups:
   - **Adaptive poll (DD-26):** 0.5 s while the user is active (HID idle < 60 s); ~2 s after 60 s idle; no polling while the screen is locked or the display sleeps.
   - **Budgets:** ≤ 2.5 wakeups/s while active, ≤ 0.6/s idle. B9 (≤ 1 s) applies while active.
   - Copy-exactly #15 holds during activity.
   - Gate runs record the power source and run on AC power.
2. **`bench/results/` stays protected but is append-only:** adding new files needs no approval; modifying, deleting or renaming existing ones does.
3. **Ratchet by set:** CI fails if any feature ID passing on main stops passing. The count is still reported.
4. **CI toolchain pinned** and reported in the job summary; `--silent` on the `gh api` call. The local Mac is authoritative for the gate; CI is a second opinion.
   - Agent finding: GitHub does offer Xcode 27 (27.2, 27B52, the local build) on the **preview** image `xcode-27`. That image was pinned over the GA `macos-26` (Xcode 26.6); the GA fallback is noted in the workflow.
5. **GRDB approved:** exact version pinned, `Package.resolved` committed.
6. **Workflow:** all feature work goes on branches and PRs into main. No direct pushes to main except owner-approved bench/infra commits. One `features.json` slice per PR; the PR description lists the feature IDs it flips and the test output.

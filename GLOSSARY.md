# Orbit Domain Glossary

Canonical vocabulary for the Orbit codebase, tests, issues, and documentation (see `docs/agents/domain.md` and `SPEC.md`). When naming domain concepts in code, tests, or issues, use these terms rather than ad-hoc synonyms.

## Core v1 Terms (from `SPEC.md`)

| Term | Meaning |
|---|---|
| **Copy** | A pasteboard change observed by the capture poller (`changeCount` advance). |
| **Item** | One history entry stored in SQLite (`item` table). |
| **Representation** | One pasteboard UTI/type and its payload bytes belonging to an item (`representation` table). |
| **Blob** | A representation's bytes over ~4 KB stored on disk as a content-addressed SHA-256 file (no extension, mode `0600`), shared across identical payloads. |
| **Own write** | A pasteboard write made by Orbit itself, marked with `com.sunnybagal.orbit.item-id` (and tracked by `changeCount`) so capture promotes the item without re-reading or duplicating it. |
| **Image panel / Text panel** | The two floating panels hanging either side of the notch (or top-centre on non-notch displays): images on the left, everything else on the right. |
| **Hover mode / Keyboard mode** | Panels opened by pointer dwell on the notch (mouse-only, never takes keystrokes) vs. opened or promoted by the global hotkey (arrow navigation, type-to-search, `Return` paste). |
| **Shadow week** | Cutover phase 1 in `docs/cutover.md`, where Orbit and Maccy both capture side by side for shape-only parity checks. |

---

## Capture, Deletion, Search & Memory Terms

### Sealed poll snapshot
- **Code:** `Packages/ClipCore/Sources/ClipCore/SealedCapture.swift`, `App/Sources/CaptureService.swift` (PR #321).
- **Definition:** Eligible non-image representations read from `NSPasteboard` off the main thread at the moment a poll observes a new `changeCount`, before the serial capture queue drains. `SealedCapture.mayRead` enforces the same pre-read privacy gates as `ClipStore.ingest` (skipping own writes, concealed/transient/auto-generated copies, ignored types, paused state, and Ignore Next Copy) and respects per-type and queue byte caps; images stay live reads at capture time. Sealing at poll time ensures rapid back-to-back copies made while the capture queue is held (for example, during a slow copy or FTS merge) are saved in order rather than overwritten by a later pasteboard change.
- **Avoid:** Calling it a "clipboard cache" or "prefetched image snapshot" (images are never sealed ahead of capture).

### Staged delete / undo window
- **Code:** `Packages/ClipCore/Sources/ClipCore/ClipStore.swift` (`pending_delete`, `PRAGMA user_version` bit 2), `App/Sources/LibraryWindow.swift` (`deleteUndoWindow`, PRs #320, #325).
- **Definition:** Crash-safe two-phase deletion for Orbit Library. Requesting a delete in Library marks target rows in `pending_delete` and sets `PRAGMA user_version` bit 2 inside SQLite *before* presenting the 5-second `"Deleted"` (or `"Deleted N clips"`) toast with an **Undo** action. Staged rows are immediately excluded from all queries, counts, search results, and exports. Pressing `⌘Z` or clicking **Undo** within the 5-second undo window atomically clears `pending_delete` and bit 2 to restore the rows; timer expiry, a second Library delete, a panel delete, Clear History / Clear All, or quitting Orbit mid-window flushes and permanently deletes the staged rows (and crashes recover on next launch via bit 2).
- **Avoid:** Calling it "soft delete" or "trash" (staged rows are never browseable again once the 5 s window ends or another mutating action runs).

### Deleted-terms window
- **Code:** `Packages/ClipCore/Sources/ClipCore/SearchIndex.swift`, `Packages/ClipCore/Sources/ClipCore/ClipStore.swift` (`PRAGMA user_version` bit 0, `SearchIndexRebuilder`, PR #306).
- **Definition:** The bounded interval after a single delete or chunked Delete Last Hour during which deleted tokens may still reside in SQLite FTS5 index segments before incremental merge removes them. Single deletes set `PRAGMA user_version` bit 0 and schedule yielding chunked FTS5 merges after ~2 seconds without another single delete; under steady continuous copying where incremental chunks would otherwise never converge, exceeding the **10-second deadline** forces one complete merge step so deleted terms are purged within a bounded window (and drained on quit or retried on launch).
- **Related header bits (`PRAGMA user_version`):** Bit 0 = FTS rebuild pending (`SearchIndex.isRebuildPending`); Bit 1 = chunked Delete Last Hour crash-resume (`pending_delete_hour`, PR #306); Bit 2 = staged Library undo delete (`pending_delete`, PR #320). All three bits are independent and commit/roll back atomically with SQLite transactions.
- **Avoid:** Calling it "stale search cache" (search queries always filter against live non-deleted `item` rows; only internal FTS5 segment cleanup is deferred within the bounded window).

### Compact row buffer
- **Code:** `Packages/ClipCore/Sources/ClipCore/CompactRowBuffer.swift`, `Packages/ClipCore/Sources/ClipCore/PanelDisplayWindow.swift` (PR #316).
- **Definition:** A contiguous packed `[UInt8]` UTF-8 byte slab paired with a fixed-width offset/length entry array backing a loaded `PanelDisplayWindow` in the notch panels. Replaces hundreds of individual heap-allocated Swift `String` and `PanelDisplayRow` instances during panel scrolling and reload churn, curbing macOS `xzone_malloc` `Malloc Small` slab fragmentation and B02 after-use memory.
- **Avoid:** Calling it a "virtual list cache" or "full history buffer" (it holds only the active paged display window, never the whole history).

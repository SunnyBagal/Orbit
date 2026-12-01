# Competitor Study (Pre-Feature-Slice Research)

- **Scope:** Open-source clipboard managers requested in issue 33 of Orbit: ClipBar, Stash, Ropy, RLDYour Clipboard, Buffer, EcoPaste, Clipy, Flycut.
- **Method:** Repositories verified via GitHub API and shallow read-only clones in a temporary directory (none built, installed, or executed). Licences verified directly from each repository's `LICENSE` file (not README badges).
- **Convention:** Every section separates **Facts (F)** (cited by commit permalink, `file:line`, or GitHub issue URL) from **Inferences (I)**. All external issue references use full URLs or `"issue N of <Project>"` to avoid cross-linking.

---

## 1. Repository verification & licence summary

### Confirmed repositories (5)

| Project | Repository | Licence (`LICENSE` file) | Primary language | Last commit (UTC) | Head SHA studied |
|---|---|---|---|---|---|
| **Ropy** | https://github.com/StudentWeis/ropy | MIT ([LICENSE](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/LICENSE)) | Rust (GPUI) | 2026-12-01 | `9921197400ca` |
| **Buffer** | https://github.com/samirpatil2000/Buffer | MIT ([LICENSE](https://github.com/samirpatil2000/Buffer/blob/a49a3a90a1130dbabf2778cd1530cb1db4a0012d/LICENSE)) | Swift (SwiftUI + AppKit) | 2026-11-22 | `a49a3a90a113` |
| **EcoPaste** | https://github.com/EcoPasteHub/EcoPaste | Apache-2.0 ([LICENSE](https://github.com/EcoPasteHub/EcoPaste/blob/5139d30b0f4c1309356a9b308c05092f1038bc9b/LICENSE)) | Rust + TypeScript (Tauri) | 2026-08-12 | `5139d30b0f4c` |
| **Clipy** | https://github.com/Clipy/Clipy | MIT ([LICENSE](https://github.com/Clipy/Clipy/blob/6ae0e1ec194760bca166925bbf2933a8242c847e/LICENSE)) | Swift | 2026-12-01 | `6ae0e1ec1947` |
| **Flycut** | https://github.com/TermiT/Flycut | MIT ([license.txt](https://github.com/TermiT/Flycut/blob/8a2401470eda37de3e5774a5aa8bb2d249c8bbf6/license.txt)) | Objective-C | 2026-08-07 | `8a2401470eda` |

### Ambiguous or not found (3) — noted and skipped without guessing

- **ClipBar (ambiguous — multiple distinct repositories):**
  - https://github.com/this-fifo/clipbar — Swift, 16★, last commit `2020-02-21` (`bb45b7f4aeba`), **no `LICENSE` file** (HTTP 404 on GitHub license endpoint).
  - https://github.com/turhe123/clipbar — Swift, 0★, last commit `2026-10-18` (`bc9854bad114`), MIT (`LICENSE`).
  - https://github.com/SajjadMohabati/clipbar — Python, 4★, last commit `2026-12-01` (`598ac009881e`), MIT (`LICENSE`).
  - *(Also similarly named: https://github.com/mobrava/Clipbara, Swift, 268★.)*
- **Stash (ambiguous — multiple distinct repositories):**
  - https://github.com/hex/Stash — Swift, 2★, last commit `2026-09-04` (`a3afc027b31b`), MIT (`LICENSE`).
  - https://github.com/nandakumar131/stash — JavaScript/Electron, 1★, last commit `2026-07-29` (`b7e5a5b96296`), Apache-2.0 (`LICENSE`).
- **RLDYour Clipboard (not found):**
  - No GitHub repository or web project exists under `"RLDYour Clipboard"` (verified via GitHub repository search, full repository listing of `rldyourmnd`, and web search). Note that `Slackadays/Clipboard` uses the tagline `"Your new, ridonkuliciously smart clipboard manager"`, which does not match `"RLDYour Clipboard"`; skipped without guessing.

---

## 2. Project-by-project analysis

### 2.1 Ropy (`StudentWeis/ropy`)

**Facts (F)**
- **Capture:** Uses an OS clipboard listener (`clipboard-rs`) forwarding events over bounded `async_channel` queues, including a single-slot newest-wins image channel that drops stale queued images when the consumer is busy ([src/app.rs:51-59](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/src/app.rs#L51-L59), [src/clipboard/listener.rs:58-66](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/src/clipboard/listener.rs#L58-L66)). Deduplicates via `seahash` prefixed by a content-type byte tag ([crates/ropy-core/src/repository/hash.rs:12-17](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/crates/ropy-core/src/repository/hash.rs#L12-L17)).
- **Storage:** Embedded `redb` key-value store with an explicit 8 MiB page-cache limit and Unix `0700` directory / `0600` file permissions ([crates/ropy-core/src/repository/backend/redb.rs:21-65](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/crates/ropy-core/src/repository/backend/redb.rs#L21-L65)). Uses atomic writes (`atomic_write.rs`) and separate sidecar/asset files on disk.
- **Image handling:** Original PNGs saved on disk keyed by 64-bit content hash (`{hash}.png`); sibling thumbnails (`{stem}_thumb.{ext}`) generated at max dimension 180 px using `image::DynamicImage::thumbnail` ([crates/ropy-core/src/repository/assets.rs:13-39](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/crates/ropy-core/src/repository/assets.rs#L13-L39)).
- **Search:** In-memory literal substring search over loaded records using `memchr::memmem::Finder`, supporting case-sensitive and whole-word toggles ([crates/ropy-core/src/search.rs:5-70](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/crates/ropy-core/src/search.rs#L5-L70)).
- **Paste:** Cross-platform UI via Zed GPUI; writes selected entry back to clipboard and tracks last copy via `CopyTracker` to prevent self-capture loops.
- **Memory claims & evidence:** `README.md:14` describes Ropy as `"lightweight"` and `README.md:96` cites `"small footprint"` ([README.md](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/README.md)). Criterion microbenchmarks exist in `crates/ropy-core/benches/repository.rs` and `crates/ropy-core/benches/search.rs`, **but there is no published RSS / `phys_footprint` measurement, methodology, or reproducible memory number** — **no memory evidence**.
- **Relevant GitHub issues (8 found across target categories):**
  1. [issue 19 of Ropy](https://github.com/StudentWeis/ropy/issues/19) (closed): `"Clear All"` failed to reset cached dedup state (`last_text`/`last_image_hash`), silently blocking immediate re-copy of the same text or image.
  2. [issue 8 of Ropy](https://github.com/StudentWeis/ropy/issues/8) (closed): Screenshot capture produced duplicate image entries from a single screenshot event.
  3. [issue 391 of Ropy](https://github.com/StudentWeis/ropy/issues/391) (closed): Pressing Enter in search needed to focus/navigate the history list cleanly.
  4. [issue 14 of Ropy](https://github.com/StudentWeis/ropy/issues/14) (closed): Adding RTF/HTML rich-text preservation alongside plain text.
  5. [issue 59 of Ropy](https://github.com/StudentWeis/ropy/issues/59) (closed): Image preview interaction and sizing improvements.
  6. [issue 360 of Ropy](https://github.com/StudentWeis/ropy/issues/360) (open): Filtering which clipboard content kinds to capture.
  7. [issue 29 of Ropy](https://github.com/StudentWeis/ropy/issues/29) (closed): Keyboard navigation ergonomics.
  8. [issue 325 of Ropy](https://github.com/StudentWeis/ropy/issues/325) (closed): Restoring shortcut/focus activation after visiting settings.

**Inferences (I)**
- Ropy's 64-bit `seahash` has much higher collision risk than SHA-256 and its in-memory linear search (`memmem`) scales linearly with loaded history size, whereas Orbit's paged SQLite + FTS5 + SHA-256 avoids both. However, Ropy's explicit `0700`/`0600` creation modes, atomic file writes, and issue 19 (clearing dedup state on Clear All) are directly relevant to Orbit.

---

### 2.2 Buffer (`samirpatil2000/Buffer`)

**Facts (F)**
- **Capture:** Polls `NSPasteboard.general.changeCount` on `RunLoop.main` every 0.5 s ([Services/ClipboardWatcher.swift:16,62-95](https://github.com/samirpatil2000/Buffer/blob/a49a3a90a1130dbabf2778cd1530cb1db4a0012d/Services/ClipboardWatcher.swift#L16-L95)). Uses a boolean `ignoreNextChange` notification flag for own writes (`lines 58-60, 97-100`). Enforces inline vs disk thresholds: 50 KB inline text, 500 KB rich text cap, 500-char inline preview (`lines 19-21`). Checks frontmost app via `NSWorkspace.shared.frontmostApplication?.localizedName` (`line 103`). Does **not** check `org.nspasteboard.ConcealedType` / `TransientType` (confirmed by grep across `Services/` and open issue 74).
- **Storage:** Raw C `SQLite3` in WAL mode (`synchronous = NORMAL`, `busy_timeout = 3000`) with an `items` table and an `items_fts` FTS5 virtual table ([Services/DatabaseManager.swift:26-90](https://github.com/samirpatil2000/Buffer/blob/a49a3a90a1130dbabf2778cd1530cb1db4a0012d/Services/DatabaseManager.swift#L26-L90)). Stores RTF/HTML/RTFD blobs inline in SQLite columns (`rtf_data`, `html_data`, `rtfd_data`, `lines 80-82`), and writes images and large texts (> 50 KB) to files on disk (`text_filename`, `image_filename`). Loads lightweight item summaries into memory on startup (`Services/ClipboardStore.swift:514-521`).
- **Image handling:** Disk-backed image files + a shared `NSCache<NSUUID, NSImage>` bounded to `countLimit = 60` and `totalCostLimit = 10 MB` ([Services/ThumbnailCache.swift:8-13](https://github.com/samirpatil2000/Buffer/blob/a49a3a90a1130dbabf2778cd1530cb1db4a0012d/Services/ThumbnailCache.swift#L8-L13)). Runs Vision OCR separately (`OCRService.swift`).
- **Search:** SQLite FTS5 (`items_fts`) searching preview/content/OCR text; dedup checks inline text items in memory (`Services/ClipboardStore.swift:96-114`).
- **Paste:** Writes `.rtfd`, `.rtf`, `.html`, `.string` in richest-first order (`Services/PasteController.swift:33-42`). For image paste, saves the image as a PNG to a temp directory and writes a **file URL** to the pasteboard, falling back to `.tiff` only if temp file save fails (`Services/PasteController.swift:102-110`).
- **Memory claims & evidence:** `README.md:61` claims `"Ultra-lightweight — Only ~2 MB download/install, minimal RAM/CPU usage"` ([README.md](https://github.com/samirpatil2000/Buffer/blob/a49a3a90a1130dbabf2778cd1530cb1db4a0012d/README.md#L61)). No benchmark script, `footprint` output, or measured RAM numbers exist in the repository — **no evidence**.
- **Relevant GitHub issues (10):**
  1. [issue 74 of Buffer](https://github.com/samirpatil2000/Buffer/issues/74) (open): Requests app exclusion and automatic `ConcealedType` / `TransientType` skipping for password managers.
  2. [issue 7 of Buffer](https://github.com/samirpatil2000/Buffer/issues/7) (closed): Paste on Enter failed with system beep because opening the window called `NSApp.activate(ignoringOtherApps: true)` and stole focus from the target app.
  3. [issue 93 of Buffer](https://github.com/samirpatil2000/Buffer/issues/93) (open): Focus loss still breaks pasting in Photoshop, Illustrator, and Finder inline rename.
  4. [issue 42 of Buffer](https://github.com/samirpatil2000/Buffer/issues/42) (open): Pasting screenshots into web apps (Google Sheets, Outlook Web) fails.
  5. [issue 4 of Buffer](https://github.com/samirpatil2000/Buffer/issues/4) (closed): History deduplication and minimum length filtering.
  6. [issue 24 of Buffer](https://github.com/samirpatil2000/Buffer/issues/24) (open): Image search by text content not returning expected matches.
  7. [issue 73 of Buffer](https://github.com/samirpatil2000/Buffer/issues/73) (open): Spacebar Quick Look preview for image and text items while preserving typing.
  8. [issue 85 of Buffer](https://github.com/samirpatil2000/Buffer/issues/85) (open): Single-click paste option (default click didn't paste).
  9. [issue 2 of Buffer](https://github.com/samirpatil2000/Buffer/issues/2) (closed): Auto-focusing and resetting/selecting search query on panel open.
  10. [issue 77 of Buffer](https://github.com/samirpatil2000/Buffer/issues/77) (open): Plain-text paste and password/sensitive-data handling.

**Inferences (I)**
- Buffer issue 42 is a direct consequence of `PasteController.swift:104-106` writing a temp file URL instead of actual PNG/TIFF image pasteboard representations — web apps such as Google Sheets expect image pasteboard data (`public.png` / `public.tiff`), validating Orbit's `DD-6` / `F021` design (stored image + lazy PNG/TIFF data providers).
- Buffer issues 7 and 93 reinforce why Orbit's non-activating `NSPanel` (`canBecomeMain = false`, zero `NSApp.activate`) is essential.
- Buffer's `ignoreNextChange` boolean flag is racy if another app copies before the next 0.5 s poll; Orbit's `com.sunnybagal.orbit.item-id` marker + `changeCount` backup (`DD-14`) is strictly safer.

---

### 2.3 EcoPaste (`EcoPasteHub/EcoPaste`)

**Facts (F)**
- **Capture:** Tauri (Rust backend + WebView UI) using `clipboard-rs` listener (`src-tauri/src/clipboard/watcher.rs`). Uses a **TTL-bounded (2 s) multi-fingerprint `WritebackGuard`** storing pending `content_hash` values to suppress own-write feedback loops even when OS events are delayed or coalesced ([src-tauri/src/clipboard/guard.rs:1-40](https://github.com/EcoPasteHub/EcoPaste/blob/5139d30b0f4c1309356a9b308c05092f1038bc9b/src-tauri/src/clipboard/guard.rs#L1-L40)). Includes built-in high-confidence regex secret filtering (PEM keys, GitHub/OpenAI/Slack tokens, AWS access keys, JWTs) in `src-tauri/src/clipboard/secrets.rs:10-70`.
- **Storage:** SQLite via `sqlx` in WAL mode (`synchronous = NORMAL`, `foreign_keys = true`) with migrations and an external-content FTS5 table `clipboard_items_fts` ([src-tauri/src/db/init.rs:13-29](https://github.com/EcoPasteHub/EcoPaste/blob/5139d30b0f4c1309356a9b308c05092f1038bc9b/src-tauri/src/db/init.rs#L13-L29), `src-tauri/migrations/`).
- **Image handling:** Stores original PNGs on disk sharded into 256 two-hex-char subdirectories by BLAKE3 hash (`origin/<hash[..2]>/<hash>.png`) with idempotent writes, and stores thumbnails (`thumbnails/<hash[..2]>/<hash>.png`, max edge 300 px) lazily off the capture hot path ([src-tauri/src/clipboard/storage.rs:1-85](https://github.com/EcoPasteHub/EcoPaste/blob/5139d30b0f4c1309356a9b308c05092f1038bc9b/src-tauri/src/clipboard/storage.rs#L1-L85)).
- **Search:** SQLite FTS5 (`clipboard_items_fts`) indexing `search_text` and `note`, with paged database queries (`db::items::query_items_page`).
- **Paste:** Writes stored flavor back via `clipboard-rs` (`write.rs:28-70`), registering the `content_hash` in `WritebackGuard` before writing; HTML/RTF writes always include a plain-text fallback (`write.rs:70`); plain-text mode writes `Text` only (`write.rs:53-69`).
- **Memory claims & evidence:** `README.md:23` states `"designed to be fast, lightweight, and maintainable"` ([README.md](https://github.com/EcoPasteHub/EcoPaste/blob/5139d30b0f4c1309356a9b308c05092f1038bc9b/README.md#L23)). No memory benchmark numbers or methodology are published — **no evidence** (and issue 465 reported rapid RAM growth up to ~3 GB in earlier WebView builds).
- **Relevant GitHub issues (8):**
  1. [issue 1009 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/1009) (closed): Copied/pasted screenshots showed distorted colors after round-tripping through image capture/conversion.
  2. [issue 465 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/465) (closed): Rapid RAM growth when opening the clipboard panel.
  3. [issue 311 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/311) (closed): Copied content not appearing / invisible after capture.
  4. [issue 917 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/917) (closed): Switching tabs after copying text caused copied items to disappear from view.
  5. [issue 955 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/955) (closed): Pinned/favorited items displaying incorrectly.
  6. [issue 869 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/869) (open): Quick-paste shortcut failing when window is hidden.
  7. [issue 795 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/795) (closed): Popup window geometry/sizing anomalies across displays.
  8. [issue 375 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/375) (closed): Duplicate app instance and status-bar icons on launch.

**Inferences (I)**
- EcoPaste's two-hex-prefix blob directory sharding (`<sha[..2]>/<sha>`) avoids large single-directory inode scans at tens of thousands of blobs while keeping content-addressed deduplication idempotent.
- EcoPaste issue 1009 highlights a real macOS pitfall: screenshots on Retina Macs carry Display P3 ICC color profiles, so TIFF → PNG conversion (`F015`) must preserve color-space metadata rather than re-encoding naive sRGB buffers.

---

### 2.4 Clipy (`Clipy/Clipy`)

**Facts (F)**
- **Capture:** Polls `pasteboard.changeCount` (`Clipy/Sources/Services/ClipService.swift:152-170`). Filters types before reading via `PasteboardAvailableType.availableTypes(...)`, checking `org.nspasteboard.TransientType` and `org.nspasteboard.ConcealedType` ([Clipy/Sources/Models/PasteboardAvailableType.swift:27-40,159-160](https://github.com/Clipy/Clipy/blob/6ae0e1ec194760bca166925bbf2933a8242c847e/Clipy/Sources/Models/PasteboardAvailableType.swift#L27-L40)). Specifically guards against **Universal Clipboard (`com.apple.is-remote-clipboard`) file URLs** pointing to Apple-managed temporary storage (`Group Containers/group.com.apple.coreservices.useractivityd`), dropping those ephemeral file references while keeping sibling image/text representations (`lines 41-55`).
- **Storage:** Migrated from Realm to SQLite via `SQLiteData` (GRDB-backed, `Clipy/Sources/Database/SQLiteDataSchema.swift:37-70`, `SQLiteDataMigrator+V1..V5.swift`). Stores representations (`data: Data`) and thumbnail assets (`PasteboardHistoryThumbnailAsset.data: Data`) **as inline SQLite `BLOB`s** (`SQLiteDataSchema.swift:41,49`).
- **Image handling:** Resizes thumbnails (`NSImage+Resize.swift`), persists thumbnail bytes inline in SQLite, and left-joins thumbnail assets on menu queries (`PasteboardHistoryRepository.swift:78-80`). Runs optional Vision OCR (`TextRecognizer.swift`) indexed into FTS5.
- **Search:** SQLite FTS5 (`PasteboardHistorySearch`, `SQLiteDataMigrator+V2.swift:22`, `V4.swift:57`, `V5.swift:137`) indexing `title` and `ocrText`, queried via `searchHistoryDetails(query:sortsByCreatedAt:includesThumbnailAsset:limit:)`.
- **Paste:** `PasteService.swift` uses `Sauce` for keyboard-layout-aware virtual keycodes and posts `CGEvent` ⌘V after checking Accessibility (`Accessibility.swift:17`), with configurable plain-text modifier (`PasteService.swift:79-90`).
- **Memory claims & evidence:** No memory footprint claims or memory benchmarks in README or repository — **no evidence**.
- **Relevant GitHub issues (10):**
  1. [issue 319 of Clipy](https://github.com/Clipy/Clipy/issues/319) (closed, 98 comments): Images (screenshots, Preview copies) failing to be captured on macOS 10.14+.
  2. [issue 562 of Clipy](https://github.com/Clipy/Clipy/issues/562) (closed): macOS 15.1 Accessibility TCC repeatedly prompting even when already enabled in System Settings.
  3. [issue 237 of Clipy](https://github.com/Clipy/Clipy/issues/237) (closed): Focus loss preventing paste on first attempt.
  4. [issue 195 of Clipy](https://github.com/Clipy/Clipy/issues/195) (closed): Pasting an image from Skitch pasted stale/wrong clipboard content instead of the selected history item.
  5. [issue 555 of Clipy](https://github.com/Clipy/Clipy/issues/555) (closed): Request/issues around multi-element clipboard pasting.
  6. [issue 38 of Clipy](https://github.com/Clipy/Clipy/issues/38) (open) & [issue 336 of Clipy](https://github.com/Clipy/Clipy/issues/336) (open): Security and at-rest protection of stored clipboard history.
  7. [issue 184 of Clipy](https://github.com/Clipy/Clipy/issues/184) (closed): Own-write handling when pasting items back to clipboard.
  8. [issue 88 of Clipy](https://github.com/Clipy/Clipy/issues/88) (closed, 30 comments) & [issue 205 of Clipy](https://github.com/Clipy/Clipy/issues/205) (closed) & [issue 371 of Clipy](https://github.com/Clipy/Clipy/issues/371) (closed): Type-to-search history requests that drove Clipy's FTS5 search menu.

**Inferences (I)**
- Clipy's `PasteboardAvailableType.swift:41-55` uncovers a subtle macOS Universal Clipboard pitfall that Orbit's current `F017` test does not exercise: Universal Clipboard can attach ephemeral `useractivityd` file URLs that fail sandbox-extension checks when pasted later.
- Clipy's inline SQLite `BLOB` storage for representations and thumbnails contrasts with Orbit's `DD-1` (disk-backed content-addressed blobs > 4 KB) which keeps `orbit.sqlite` small for fast paging (`B10`).

---

### 2.5 Flycut (`TermiT/Flycut`)

**Facts (F)**
- **Capture:** Polls `NSPasteboard.general.changeCount` on an `NSTimer` (`AppController.m:200`). Text-only: ignores non-text pasteboard items. Includes optional password-length heuristics (`skipPasswordLengths`, `FlycutOperator.m:67-68`).
- **Storage:** In-memory `NSMutableArray` (`jcList` in [FlycutEngine/FlycutStore.m:34](https://github.com/TermiT/Flycut/blob/8a2401470eda37de3e5774a5aa8bb2d249c8bbf6/FlycutEngine/FlycutStore.m#L34)), persisted to `NSUserDefaults` / plist (`AppController.m:41-184`). Linear `indexOfObject:` scan for deduplication (`FlycutStore.m:68-75`).
- **Image handling:** None (text-only clipboard manager).
- **Search:** In-memory linear filter over the array inside the menu/bezel UI.
- **Paste:** Writes string to `NSPasteboard` and posts `CGEvent` ⌘V (`AppController.m`), checking Accessibility on launch (`AppController.m:130-137`).
- **Memory claims & evidence:** No memory claims or benchmarks — **no evidence**.
- **Relevant GitHub issues (10):**
  1. [issue 189 of Flycut](https://github.com/TermiT/Flycut/issues/189) (open): Always-active search field in v1.9.4 stole focus and broke pasting.
  2. [issue 176 of Flycut](https://github.com/TermiT/Flycut/issues/176) (open, 23 comments): Mac App Store / sandboxed build failed to auto-paste due to Accessibility limitations.
  3. [issue 224 of Flycut](https://github.com/TermiT/Flycut/issues/224) (open) & [issue 159 of Flycut](https://github.com/TermiT/Flycut/issues/159) (closed): Accessibility permission breaking across macOS updates.
  4. [issue 22 of Flycut](https://github.com/TermiT/Flycut/issues/22) (open) & [issue 252 of Flycut](https://github.com/TermiT/Flycut/issues/252) (open): 1Password copies leaking into clipboard history.
  5. [issue 127 of Flycut](https://github.com/TermiT/Flycut/issues/127) (closed): KeePassX copies slipping past password filtering.
  6. [issue 172 of Flycut](https://github.com/TermiT/Flycut/issues/172) (closed): Need to exclude copies by source application.
  7. [issue 45 of Flycut](https://github.com/TermiT/Flycut/issues/45) (closed, 56 comments) & [issue 134 of Flycut](https://github.com/TermiT/Flycut/issues/134) (closed): Multi-monitor popup positioning and focus bugs when invoking ⇧⌘V on secondary displays.

**Inferences (I)**
- Flycut's long-running issues validate four core Orbit architectural decisions: non-sandboxed Apple Development signing from `/Applications` (`ADR-0001`), active-screen geometry on external displays (`A022`), hover mode never focusing the search field (`DD-17`), and type-list concealed/ignored-type checks before reading any data (`F001`, `F002`).

---

## 3. Ideas worth adopting (mapped to `features.json` / `SPEC.md`)

| Area | Idea from competitors | Source | Mapping to Orbit |
|---|---|---|---|
| **Images** | Preserve ICC / Display P3 color profile metadata during ImageIO TIFF → PNG conversion and thumbnail creation; never paste images via temp file URLs alone (provide stored image + lazy PNG/TIFF). | EcoPaste issue 1009; Buffer issue 42 | `F015`, `F021`, `F041`, `SPEC.md` § Capture pipeline 4 & Pasteboard writes |
| **Images** | Two-hex-character prefix sharding (`blobs/<sha[..2]>/<sha>`) or flat `0600` blob dir with idempotent atomic write (`temp` + `rename`) so partial writes on crash never corrupt a content-addressed blob. | EcoPaste `storage.rs:1-14`; Ropy `atomic_write.rs` | `F026`, `SPEC.md` § Capture pipeline 8 (`DD-1`; check `StorageAndRetentionTests.swift:16-20` — `filesUnder` walks recursively, so atomic write + 64-hex filename with no extension passes!) |
| **Images** | Single-slot / bounded serial queue for thumbnail generation with per-image `autoreleasepool` so bursts never pile up full decoded bitmaps. | Ropy `listener.rs:58-66` (newest-wins backpressure); Orbit's serial queue | `F041`, `B03`, `SPEC.md` § Capture pipeline 9 |
| **Dedup** | Reset any in-memory dedup / own-write suppression cache on `clearHistory()`, `clearAll()`, and `delete(id)` so immediately re-copying the cleared item is never swallowed. | Ropy issue 19 | `F024`, `F025`, `F033`, `F019`, `F020` |
| **Dedup** | Encode a canonical type/item-index framing prefix in the SHA-256 hash input (not raw concatenated bytes) so two distinct type sets cannot collide (`["a","bc"]` vs `["ab","c"]`). | Ropy `hash.rs:12-17` (type-tag prefixing) | `F024`, `SPEC.md` § Capture pipeline 7 (`DD-8`) |
| **Search** | External-content SQLite FTS5 synced transactionally on insert/dedup-update/delete so deleted text is purged from FTS segments too (pairs with `PRAGMA secure_delete = ON`). | EcoPaste `migrations/`, Clipy `SQLiteDataMigrator+V2.swift` | `F034`, `F035`, `F028`, `SPEC.md` § Schema and storage |
| **Pins** | Explicit SQLite ordering index on `(panel, pinOrder)` and partial index on `(lastCopiedAt DESC, id DESC) WHERE pinOrder IS NULL` to keep panel open and quick slots O(log N) at 100k rows. | Buffer `DatabaseManager.swift:86` (composite ordering index) | `F038`, `F039`, `B04`, `B10` |
| **Hover / Focus** | Never call `NSApp.activate` on panel open; ensure search input never grabs key focus in hover mode and that closing panels restores target-app typing seamlessly on every display/Space. | Buffer issues 7 & 93; Flycut issues 45, 134, 189 | `A002`, `A010`, `A013`, `A021`, `A022`, `DD-17` |
| **Retention** | Explicitly set `0700` directory and `0600` file permissions at creation time (not only `chmod` after writing) so no race window exposes newly created blobs or DB files. | Ropy `redb.rs:44-47` | `F026`, `F027`, `SPEC.md` § Schema and storage (`DD-20`) |

---

## 4. Known-bug scenarios Orbit should test (filed as `needs-triage` issues)

Each scenario below was checked against Orbit's existing frozen tests (`Packages/ClipCore/Tests/ClipCoreTests/`), deduplicated across competitors (one issue per scenario), and filed as a `needs-triage` GitHub issue:

1. **Re-copying the same item immediately after `clearHistory()` / `clearAll()` / `delete(id)`** (`F033`, `F024`, `F025`, `F019`; filed as issue 42 of Orbit) — from Ropy issue 19. Today's `StorageAndRetentionTests.clearing` never re-copies after clearing.
2. **Display P3 / ICC color profile preservation in TIFF → PNG conversion** (`F015`; filed as issue 43 of Orbit) — from EcoPaste issue 1009. Today's `CaptureTests.tiffToPNG` uses plain sRGB synthetic images only.
3. **Normal write plan for JPEG/HEIC/GIF images provides original + lazy PNG and TIFF (never file-URL-only)** (`F021`, `F014`, `F016`; filed as issue 44 of Orbit) — merged from Buffer issue 42 and Clipy issue 319. Today's tests only inspect `T.tiff` on a PNG write plan, never JPEG/HEIC/GIF write plans.
4. **Universal Clipboard copies carrying ephemeral `useractivityd` file URLs alongside image/text** (`F017`, `F011`; filed as issue 45 of Orbit) — from Clipy `PasteboardAvailableType.swift:41-55`. Today's `CaptureTests.universalClipboard` tests plain text only.
5. **Image deduplication after canonical representation selection/conversion** (`F024`, `F025`, `F014`, `F015`; filed as issue 46 of Orbit) — from Ropy issue 8. Today's `OwnWriteAndDedupTests` tests plain-text dedup only, with zero image dedup tests.
6. **Search-then-paste focus preservation in non-activating panels (including inline editors)** (`A013`, `A002`, `A004`; filed as issue 47 of Orbit) — merged from Buffer issues 7 & 93, Clipy issue 237, and Flycut issue 189. Today's paste trials do not test typing a search query before Return.
7. **Concealed/transient markers skip before reading `org.nspasteboard.source` (password manager privacy ordering)** (`F001`, `F003`; filed as issue 48 of Orbit) — merged from Buffer issue 74 and Flycut issues 22, 127, 252. Today's `F001` test has no `org.nspasteboard.source` entry on the snapshot to prove `sourceMarker` is never read on concealed copies.
8. **Accessibility-denied fallback (`F044`) has no headless unit test yet** (`F044`, `A020`; filed as issue 49 of Orbit) — merged from Clipy issue 562 and Flycut issues 176 & 224. Today's `ClipCoreTests` has zero tests naming `F044`.

---

## 5. Licence compatibility & copyability

| Project | Licence | Language | Copyable into Orbit (MIT, Swift 6)? | Rule |
|---|---|---|---|---|
| **Ropy** | MIT | Rust | **Ideas only — never copy code** | Rust forbidden (`ADR-0001`). |
| **EcoPaste** | Apache-2.0 | Rust / TS | **Ideas only — never copy code** | Rust/Tauri forbidden (`ADR-0001`); Apache-2.0 NOTICE obligations unnecessary when taking ideas only. |
| **Buffer** | MIT | Swift | Code adaptable with MIT notice in file header + `THIRD_PARTY_NOTICES` (`ADR-0002`); **ideas only preferred** | Clean-room implementation against Orbit's `ClipCore` seam is cleaner (Buffer uses raw `SQLite3` + SwiftUI list, unlike Orbit's GRDB + AppKit `NSTableView`). |
| **Clipy** | MIT | Swift | Code adaptable with MIT notice in file header + `THIRD_PARTY_NOTICES` (`ADR-0002`); **ideas only preferred** | Clean-room reimplementation preferred; note Clipy uses `Sauce` (MIT) for layout-aware keycodes (worth studying for Copy-exactly #12). |
| **Flycut** | MIT | Objective-C | Code adaptable with MIT notice (`ADR-0002`); **ideas only** | Legacy Obj-C / `NSUserDefaults` architecture does not fit Orbit's Swift 6 / GRDB stack. |
| **this-fifo/clipbar** | **No LICENSE** | Swift | **Do not copy code** | All rights reserved by default without a licence. |

# Competitor Study (Pre-Feature-Slice Research)

- **Scope:** Clipboard managers requested in issue 33 of Orbit (including the 2026-12-02 owner addition on closed-source ClipBar/Stash and memory-claim comparison): ClipBar, Stash, Ropy, RLDYour Clipboard, Buffer, EcoPaste, Clipy, Flycut.
- **Method:** Repositories verified via GitHub API and shallow read-only clones in a temporary directory (none built, installed, downloaded as binaries, or executed). Licences verified directly from each repository's `LICENSE` file (not README badges). Memory reporting follows `honest-memory-benchmarking` (primary metric: macOS `phys_footprint` in MiB; never convert RSS or an unstated metric into `phys_footprint`).
- **Convention:** Every section separates **Facts (F)** (cited by commit permalink, `file:line`, or GitHub issue URL) from **Inferences (I)**. All external issue references use full URLs or `"issue N of <Project>"` to avoid cross-linking.

---

## 1. Repository & product verification

### Confirmed open-source repositories (5)

| Project | Repository | Licence (`LICENSE` file) | Primary language | Last commit (UTC) | Head SHA studied |
|---|---|---|---|---|---|
| **Ropy** | https://github.com/StudentWeis/ropy | MIT ([LICENSE](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/LICENSE)) | Rust (GPUI) | 2026-12-01 | `9921197400ca` |
| **Buffer** | https://github.com/samirpatil2000/Buffer | MIT ([LICENSE](https://github.com/samirpatil2000/Buffer/blob/a49a3a90a1130dbabf2778cd1530cb1db4a0012d/LICENSE)) | Swift (SwiftUI + AppKit) | 2026-11-22 | `a49a3a90a113` |
| **EcoPaste** | https://github.com/EcoPasteHub/EcoPaste | Apache-2.0 ([LICENSE](https://github.com/EcoPasteHub/EcoPaste/blob/5139d30b0f4c1309356a9b308c05092f1038bc9b/LICENSE)) | Rust + TypeScript (Tauri) | 2026-08-12 | `5139d30b0f4c` |
| **Clipy** | https://github.com/Clipy/Clipy | MIT ([LICENSE](https://github.com/Clipy/Clipy/blob/6ae0e1ec194760bca166925bbf2933a8242c847e/LICENSE)) | Swift | 2026-12-01 | `6ae0e1ec1947` |
| **Flycut** | https://github.com/TermiT/Flycut | MIT ([license.txt](https://github.com/TermiT/Flycut/blob/8a2401470eda37de3e5774a5aa8bb2d249c8bbf6/license.txt)) | Objective-C | 2026-08-07 | `8a2401470eda` |

### Closed-source products, ambiguous names & not found (3)

- **ClipBar (closed-source product confirmed + multiple small GitHub repos):**
  - **Closed-source free build:** **ClipBar** by Sarthak Labs (`https://clipbar.sarthaksharma.com.np/`, binary-only DMG repository `https://github.com/ssarthaks/clipbar-dmg`, no `LICENSE` file, no source code). Distributed free as an unsigned DMG via Homebrew cask `ssarthaks/tap/clipbar` (`ClipBar-1.1.3.dmg`). No reproducible memory benchmark published (**unverified**). Filed `ready-for-human` benchmark request in issue 56 of Orbit.
  - **Closed-source paid build:** *ClipBar: Pasteboard Viewer* (`cdf1982.com`, Mac App Store, paid one-time purchase; no free build).
  - **Open-source GitHub repos sharing the name (ambiguous, not guessed):**
    - https://github.com/turhe123/clipbar — Swift, 0★, MIT (`LICENSE`), last commit `2026-10-18` (`bc9854bad114`); README lines 9 and 48 claim `"<30 MB RAM"` and `"~28 MB physical footprint idle, ~0.1 % CPU"` with **no benchmark script, fixture, `n`, or reproducible method** (**unverified**).
    - https://github.com/this-fifo/clipbar — Swift, 16★, last commit `2020-02-21` (`bb45b7f4aeba`), **no `LICENSE` file** (HTTP 404).
    - https://github.com/SajjadMohabati/clipbar — Python, 4★, MIT (`LICENSE`), last commit `2026-12-01` (`598ac009881e`).
- **Stash (closed-source free build confirmed + multiple distinct GitHub repos):**
  - **Closed-source free build:** **Stash Memory** (`https://stashmemory.com/`, proprietary `"as is"` terms at `https://stashmemory.com/terms/` by Yonatan Michelson / Stash Team). Distributed free as an unsigned `Stash.dmg` (requires macOS 14 Sonoma or later; `https://stashmemory.com/story.js` states `"The optional writing AI needs Apple silicon, 8 GB of memory and a 2.9 GB download."`). No memory footprint benchmark published (**unverified**). Filed `ready-for-human` benchmark request in issue 57 of Orbit.
  - **Other closed-source Stash apps:** Mac App Store *Stash* shelf/clipboard apps (freemium/paid) and `yourstash.ai` (proprietary beta, AI screenshot/MCP tool).
  - **Open-source GitHub repos sharing the name (ambiguous, not guessed):**
    - https://github.com/hex/Stash — Swift, 2★, MIT (`LICENSE`), last commit `2026-09-04` (`a3afc027b31b`).
    - https://github.com/nandakumar131/stash — JavaScript/Electron, 1★, Apache-2.0 (`LICENSE`), last commit `2026-07-29` (`b7e5a5b96296`).
- **RLDYour Clipboard (not found):**
  - No GitHub repository or web project exists under `"RLDYour Clipboard"` (verified via GitHub repository search, full repository listing of `rldyourmnd`, and web search). Note that `Slackadays/Clipboard` has the GitHub description `"😎🏖️🐬 Your new, 𝙧𝙞𝙙𝙤𝙣𝙠𝙪𝙡𝙞𝙘𝙞𝙤𝙪𝙨𝙡𝙮 smart clipboard manager"`, which does not match `"RLDYour Clipboard"`; skipped without guessing.

---

## 2. Memory claims vs Orbit baseline (honest-memory-benchmarking)

**Facts (F)**
- Orbit's measured numbers come from `docs/research/orbit-shell-baseline.md` (`aa9010b`, Release, Apple Development–signed, `/Applications/Orbit.app`, `footprint --format bytes`, n = 5 fresh launches, on battery): **empty shell only** (status item, notch hover window, two empty 440×360 panels — **no history, images, DB, or search**). They are **not** v1 loaded numbers.
- Orbit's v1 memory limits come from `bench/budgets.json` (frozen 2026-12-01) and are **targets**, not yet measured on a loaded v1 build.
- Every competitor memory claim below lacks a reproducible measurement protocol (scripted fixture, `n ≥ 5`, `phys_footprint` from `footprint`), so every one is recorded as **unverified**. Where a competitor states RSS or an unstated metric, it is marked **not comparable** to macOS `phys_footprint`.

| Project | Original memory claim (quoted) | Original unit & metric | Verified / Comparable to `phys_footprint` (MiB)? | Orbit empty shell (`phys_footprint`, MiB, n=5 — *no history/images/search*) | Orbit v1 budget (*targets*, `phys_footprint`, MiB) |
|---|---|---|---|---|---|
| **ClipBar (Sarthak Labs, closed-source)** | No memory claim found on the pages checked (`https://clipbar.sarthaksharma.com.np/`, `https://github.com/ssarthaks/clipbar-dmg` README) | None / unstated | **Unverified** — no claim or numbers (**not comparable**); owner benchmark filed in issue 56 | Idle **13.09** (13.03–13.31)<br>After use **14.47** (14.36–14.70)<br>Peak **15.64** (15.27–15.74) | **B1 (idle, 1k fixture):** ≤ 28.0<br>**B2 (after 50 cycles + 90 s):** ≤ B1 + 5.0 (≤ 33.0)<br>**B3 (20×5K burst peak):** ≤ B1 + 120.0 (≤ 148.0)<br>**B10 (100k vs 1k delta):** + ≤ 2.0 |
| **ClipBar (`turhe123/clipbar`, OSS)** | `"<30 MB RAM"` (`README.md:9`), `"~28 MB physical footprint idle"` (`README.md:48`) | MB (decimal vs MiB unstated); line 9 unstated RAM, line 48 `"physical footprint"` | **Unverified** — unit (decimal MB vs MiB) unstated and no fixture, `n`, tool output, or reproducible method (**not comparable**) | *(same empty shell baseline)* | *(same v1 targets)* |
| **Stash Memory (closed-source)** | No clipboard-only RAM footprint claim published; `https://stashmemory.com/story.js` (loaded by `https://stashmemory.com/`) states: `"The optional writing AI needs Apple silicon, 8 GB of memory and a 2.9 GB download."` | System RAM / download size for optional AI only; no app footprint metric | **Unverified** — no app footprint measurement (**not comparable**); owner benchmark filed in issue 57 | *(same empty shell baseline)* | *(same v1 targets)* |
| **Ropy (`StudentWeis/ropy`)** | `"lightweight"` (`README.md:14`), `"small footprint"` (`README.md:96`) | None / unstated | **Unverified** — no RSS or `phys_footprint` measurement (**not comparable**); repo only has CPU microbenchmarks | *(same empty shell baseline)* | *(same v1 targets)* |
| **Buffer (`samirpatil2000/Buffer`)** | `"Only ~2 MB download/install, minimal RAM/CPU usage"` (`README.md:61`) | None / unstated (2 MB is binary size) | **Unverified** — no memory measurement (**not comparable**) | *(same empty shell baseline)* | *(same v1 targets)* |
| **EcoPaste (`EcoPasteHub/EcoPaste`)** | `"fast, lightweight"` (`README.md:23`); user report in [issue 465 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/465) (`"most 3Ghz"` [sic] / `"almost 7G"` in [comment](https://github.com/EcoPasteHub/EcoPaste/issues/465#issuecomment-2319658294)) | Unstated (README); Windows Task Manager, unstated metric on Windows (issue 465) | **Unverified** — no macOS measurement (**not comparable**) | *(same empty shell baseline)* | *(same v1 targets)* |
| **Clipy (`Clipy/Clipy`)** | No memory claim in README | None | No claim (**not comparable**) | *(same empty shell baseline)* | *(same v1 targets)* |
| **Flycut (`TermiT/Flycut`)** | No memory claim in README | None | No claim (**not comparable**) | *(same empty shell baseline)* | *(same v1 targets)* |

---

## 3. Project-by-project architecture & issues

### 3.1 Ropy (`StudentWeis/ropy`)

**Facts (F)**
- **Capture:** Uses an OS clipboard listener (`clipboard-rs`) forwarding events over bounded `async_channel` queues, including a single-slot newest-wins image channel that drops older queued images when the consumer is busy ([src/app.rs:51-59](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/src/app.rs#L51-L59), [src/clipboard/listener.rs:58-66](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/src/clipboard/listener.rs#L58-L66)). Deduplicates via `seahash` prefixed by a content-type byte tag ([crates/ropy-core/src/repository/hash.rs:12-17](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/crates/ropy-core/src/repository/hash.rs#L12-L17)).
- **Storage:** Embedded `redb` key-value store with an explicit 8 MiB page-cache limit and Unix `0700` directory / `0600` file permissions ([crates/ropy-core/src/repository/backend/redb.rs:21-65](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/crates/ropy-core/src/repository/backend/redb.rs#L21-L65)). Uses atomic writes (`atomic_write.rs`) and separate sidecar/asset files on disk.
- **Image handling:** Original PNGs saved on disk keyed by 64-bit content hash (`{hash}.png`); sibling thumbnails (`{stem}_thumb.{ext}`) generated at max dimension 180 px using `image::DynamicImage::thumbnail` ([crates/ropy-core/src/repository/assets.rs:13-39](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/crates/ropy-core/src/repository/assets.rs#L13-L39)).
- **Search:** In-memory literal substring search over loaded records using `memchr::memmem::Finder`, supporting case-sensitive and whole-word toggles ([crates/ropy-core/src/search.rs:5-70](https://github.com/StudentWeis/ropy/blob/9921197400ca082225571697af22c06af2abb0c6/crates/ropy-core/src/search.rs#L5-L70)).
- **Paste:** Cross-platform UI via Zed GPUI; writes selected entry back to clipboard and tracks last copy via `CopyTracker` to prevent self-capture loops.
- **Memory claims & evidence:** `README.md:14` ("lightweight") and `README.md:96` ("small footprint") have **no memory evidence** (**unverified**; only CPU microbenchmarks exist in `crates/ropy-core/benches/`).
- **Relevant GitHub issues (8):**
  1. [issue 19 of Ropy](https://github.com/StudentWeis/ropy/issues/19) (closed): `"Clear All"` failed to reset cached dedup state (`last_text`/`last_image_hash`), silently blocking immediate re-copy of the same text or image.
  2. [issue 8 of Ropy](https://github.com/StudentWeis/ropy/issues/8) (closed): Screenshot capture via **ShareX on Windows 11** produced duplicate image entries from a single screenshot event.
  3. [issue 391 of Ropy](https://github.com/StudentWeis/ropy/issues/391) (closed): Pressing Enter in search needed to focus/navigate the history list cleanly.
  4. [issue 14 of Ropy](https://github.com/StudentWeis/ropy/issues/14) (closed): Adding RTF/HTML rich-text preservation alongside plain text.
  5. [issue 59 of Ropy](https://github.com/StudentWeis/ropy/issues/59) (closed): Image preview interaction and sizing improvements.
  6. [issue 360 of Ropy](https://github.com/StudentWeis/ropy/issues/360) (open): Filtering which clipboard content kinds to capture.
  7. [issue 29 of Ropy](https://github.com/StudentWeis/ropy/issues/29) (closed): Keyboard navigation ergonomics.
  8. [issue 325 of Ropy](https://github.com/StudentWeis/ropy/issues/325) (closed): Restoring shortcut/focus activation after visiting settings.

**Inferences (I)**
- Ropy's 64-bit `seahash` has much higher collision risk than SHA-256 and its in-memory linear search (`memmem`) scales linearly with loaded history size, whereas Orbit's paged SQLite + FTS5 + SHA-256 avoids both. Ropy's single-slot newest-wins image channel drops copies under burst load and **must not** be adopted by Orbit (Orbit keeps every copy and bounds peak memory via its serial thumbnail queue + per-image `autoreleasepool`). Ropy's `0700`/`0600` creation modes, atomic writes, and issue 19 (clearing dedup state on Clear All) are directly relevant to Orbit. Even though issue 8 of Ropy occurred with ShareX on Windows 11, macOS apps can similarly emit multiple representations (`public.png` + `public.tiff`) or consecutive writes for one image copy, so image dedup after canonical selection/conversion is still worth testing in Orbit.

---

### 3.2 Buffer (`samirpatil2000/Buffer`)

**Facts (F)**
- **Capture:** Polls `NSPasteboard.general.changeCount` on `RunLoop.main` every 0.5 s ([Services/ClipboardWatcher.swift:16,62-95](https://github.com/samirpatil2000/Buffer/blob/a49a3a90a1130dbabf2778cd1530cb1db4a0012d/Services/ClipboardWatcher.swift#L16-L95)). Uses a boolean `ignoreNextChange` notification flag for own writes (`lines 58-60, 97-100`). Enforces inline vs disk thresholds: 50 KB inline text, 500 KB rich text cap, 500-char inline preview (`lines 19-21`). Checks frontmost app via `NSWorkspace.shared.frontmostApplication?.localizedName` (`line 103`). Does **not** check `org.nspasteboard.ConcealedType` / `TransientType` (confirmed by grep across `Services/` and open issue 74).
- **Storage:** Raw C `SQLite3` in WAL mode (`synchronous = NORMAL`, `busy_timeout = 3000`) with an `items` table and an `items_fts` FTS5 virtual table ([Services/DatabaseManager.swift:26-90](https://github.com/samirpatil2000/Buffer/blob/a49a3a90a1130dbabf2778cd1530cb1db4a0012d/Services/DatabaseManager.swift#L26-L90)). Stores RTF/HTML/RTFD blobs inline in SQLite columns (`rtf_data`, `html_data`, `rtfd_data`, `lines 80-82`), and writes images and large texts (> 50 KB) to files on disk (`text_filename`, `image_filename`). Loads lightweight item summaries into memory on startup (`Services/ClipboardStore.swift:514-521`).
- **Image handling:** Disk-backed image files + a shared `NSCache<NSUUID, NSImage>` bounded to `countLimit = 60` and `totalCostLimit = 10 MB` ([Services/ThumbnailCache.swift:8-13](https://github.com/samirpatil2000/Buffer/blob/a49a3a90a1130dbabf2778cd1530cb1db4a0012d/Services/ThumbnailCache.swift#L8-L13)). Runs Vision OCR separately (`OCRService.swift`).
- **Search:** SQLite FTS5 (`items_fts`) searching preview/content/OCR text; dedup checks inline text items in memory (`Services/ClipboardStore.swift:96-114`).
- **Paste:** Writes `.rtfd`, `.rtf`, `.html`, `.string` in richest-first order (`Services/PasteController.swift:33-42`). For image paste, saves the image as a PNG to a temp directory and writes a **file URL** to the pasteboard, falling back to `.tiff` only if temp file save fails (`Services/PasteController.swift:102-110`).
- **Memory claims & evidence:** `README.md:61` claims `"Only ~2 MB download/install, minimal RAM/CPU usage"` with **no memory evidence** (**unverified**).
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
- Buffer issue 42 is consistent with `PasteController.swift:104-106` writing a temp file URL instead of actual PNG/TIFF image pasteboard representations — web apps such as Google Sheets expect image pasteboard data (`public.png` / `public.tiff`), validating Orbit's `DD-6` / `F021` design.
- Buffer issues 7 and 93 reinforce why Orbit's non-activating `NSPanel` (`canBecomeMain = false`, zero `NSApp.activate`) is essential.
- Buffer's `ignoreNextChange` boolean flag is racy if another app copies before the next 0.5 s poll; Orbit's `com.sunnybagal.orbit.item-id` marker + `changeCount` backup (`DD-14`) is strictly safer.

---

### 3.3 EcoPaste (`EcoPasteHub/EcoPaste`)

**Facts (F)**
- **Capture:** Tauri (Rust backend + WebView UI) using `clipboard-rs` listener (`src-tauri/src/clipboard/watcher.rs`). Uses a **TTL-bounded (2 s) multi-fingerprint `WritebackGuard`** storing pending `content_hash` values to suppress own-write feedback loops even when OS events are delayed or coalesced ([src-tauri/src/clipboard/guard.rs:1-40](https://github.com/EcoPasteHub/EcoPaste/blob/5139d30b0f4c1309356a9b308c05092f1038bc9b/src-tauri/src/clipboard/guard.rs#L1-L40)). Includes built-in high-confidence regex secret filtering (PEM keys, GitHub/OpenAI/Slack tokens, AWS access keys, JWTs) in `src-tauri/src/clipboard/secrets.rs:10-70`.
- **Storage:** SQLite via `sqlx` in WAL mode (`synchronous = NORMAL`, `foreign_keys = true`) with migrations and an external-content FTS5 table `clipboard_items_fts` ([src-tauri/src/db/init.rs:13-29](https://github.com/EcoPasteHub/EcoPaste/blob/5139d30b0f4c1309356a9b308c05092f1038bc9b/src-tauri/src/db/init.rs#L13-L29), `src-tauri/migrations/`).
- **Image handling:** Stores original PNGs on disk sharded into 256 two-hex-char subdirectories by BLAKE3 hash (`origin/<hash[..2]>/<hash>.png`) with idempotent writes, and stores thumbnails (`thumbnails/<hash[..2]>/<hash>.png`, max edge 300 px) lazily off the capture hot path ([src-tauri/src/clipboard/storage.rs:1-85](https://github.com/EcoPasteHub/EcoPaste/blob/5139d30b0f4c1309356a9b308c05092f1038bc9b/src-tauri/src/clipboard/storage.rs#L1-L85)).
- **Search:** SQLite FTS5 (`clipboard_items_fts`) indexing `search_text` and `note`, with paged database queries (`db::items::query_items_page`).
- **Paste:** Writes stored flavor back via `clipboard-rs` (`write.rs:28-70`), registering the `content_hash` in `WritebackGuard` before writing; HTML/RTF writes always include a plain-text fallback (`write.rs:70`); plain-text mode writes `Text` only (`write.rs:53-69`).
- **Memory claims & evidence:** `README.md:23` states `"fast, lightweight"` with **no memory evidence** (**unverified**). Separately, in [issue 465 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/465) (on **Windows**, EcoPaste `0.0.6`, Tauri `1.7.1`, Windows Task Manager — unstated metric, not comparable to macOS `phys_footprint`), the reporter wrote `"the ram usage  increased fast! most 3Ghz"` [sic] and later `"and the ram almost 7G"` ([comment 2319658294](https://github.com/EcoPasteHub/EcoPaste/issues/465#issuecomment-2319658294)); the maintainer attributed it to full-batch DB loading in [comment 2320151596](https://github.com/EcoPasteHub/EcoPaste/issues/465#issuecomment-2320151596).
- **Relevant GitHub issues (8):**
  1. [issue 1009 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/1009) (closed): Copying/pasting a Pixpin screenshot produced distorted image colors. Maintainer linked upstream [issue 35 of clipboard-rs](https://github.com/ChurchTao/clipboard-rs/issues/35) ("设置剪切板时图片失真，像素偏移" — image distortion/pixel shift when writing images back to clipboard, [comment 2738843094](https://github.com/EcoPasteHub/EcoPaste/issues/1009#issuecomment-2738843094)) and fixed it by upgrading `clipboard-rs` to 0.2.4 ([comment 2738886002](https://github.com/EcoPasteHub/EcoPaste/issues/1009#issuecomment-2738886002)).
  2. [issue 465 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/465) (closed): Rapid RAM growth on **Windows** (Task Manager, unstated metric: ~3 GB / ~7 GB in [comment 2319658294](https://github.com/EcoPasteHub/EcoPaste/issues/465#issuecomment-2319658294)) due to full-batch database loading ([comment 2320151596](https://github.com/EcoPasteHub/EcoPaste/issues/465#issuecomment-2320151596)).
  3. [issue 311 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/311) (closed): Copied content not appearing / invisible after capture.
  4. [issue 917 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/917) (closed): Switching tabs after copying text caused copied items to disappear from view.
  5. [issue 955 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/955) (closed): Pinned/favorited items displaying incorrectly.
  6. [issue 869 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/869) (open): Quick-paste shortcut failing when window is hidden.
  7. [issue 795 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/795) (closed): Popup window geometry/sizing anomalies across displays.
  8. [issue 375 of EcoPaste](https://github.com/EcoPasteHub/EcoPaste/issues/375) (closed): Duplicate app instance and status-bar icons on launch.

**Inferences (I)**
- While EcoPaste issue 1009 itself was caused by a `clipboard-rs` pixel/channel write-back bug on Windows (not an ICC profile bug), it suggests a related macOS risk for Orbit: Retina screenshots carry Display P3 ICC color profiles, so Orbit's ImageIO TIFF → PNG conversion (`F015`) should be tested to ensure both pixel values and color-profile metadata survive lossless conversion without distortion.
- EcoPaste's two-hex-prefix sharding (`<hash[..2]>/<hash>.png`) is **not adopted** for Orbit because `SPEC.md` specifies flat `<sha256>` (no extension, 0600) in the blob store.

---

### 3.4 Clipy (`Clipy/Clipy`)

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

### 3.5 Flycut (`TermiT/Flycut`)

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

## 4. Ideas worth adopting (and explicitly NOT adopting), mapped to `features.json` / `SPEC.md`

| Area | Idea from competitors | Status | Source | Mapping to Orbit |
|---|---|---|---|---|
| **Images** | Never paste images via temp file URLs alone: provide stored image representation + lazy PNG/TIFF data providers; test pixel & Display P3 ICC color-profile fidelity across TIFF → PNG conversion. | **Adopt** | Buffer issue 42; EcoPaste issue 1009 / `clipboard-rs` issue 35 (inference for macOS ICC) | `F015`, `F021`, `F041`, `SPEC.md` § Capture pipeline 4 & Pasteboard writes |
| **Images** | Atomic blob writes (`temp` + `rename`) into flat `<sha256>` (no extension, `0600`) so partial writes on crash never corrupt content-addressed blobs. | **Adopt** | Ropy `atomic_write.rs` | `F026`, `SPEC.md` § Capture pipeline 8 (`DD-1`) |
| **Images** | Serial background thumbnail queue with per-image `autoreleasepool` (no copy drops). *(Note: Ropy's single-slot newest-wins queue drops copies under burst load — **not adopted**.)* | **Serial + autoreleasepool: Adopt; single-slot drop: Not adopted** | Ropy `listener.rs:58-66` (drop pattern rejected); `SPEC.md` § Capture pipeline 9 | `F041`, `B03` |
| **Images / Storage** | Two-hex-prefix subdirectory sharding (`<sha[..2]>/<sha>.png`). | **Not adopted** | EcoPaste `storage.rs:1-14` | `SPEC.md` § Capture pipeline 8 specifies flat `<sha256>` (no extension, `0600`). |
| **Dedup** | Reset any in-memory dedup / own-write suppression state on `clearHistory()`, `clearAll()`, and `delete(id)` so immediately re-copying the cleared item is never swallowed. | **Adopt** | Ropy issue 19 | `F024`, `F025`, `F033`, `F019`, `F020` |
| **Dedup** | Encode canonical type/item-index framing in the SHA-256 hash input (not raw concatenated bytes) so distinct type sets cannot collide (`["a","bc"]` vs `["ab","c"]`). | **Adopt** | Ropy `hash.rs:12-17` (type-tag prefixing) | `F024`, `SPEC.md` § Capture pipeline 7 (`DD-8`) |
| **Search** | External-content SQLite FTS5 synced transactionally on insert/dedup-update/delete so deleted text is purged from FTS segments too (pairs with `PRAGMA secure_delete = ON`). | **Adopt** | EcoPaste `migrations/`, Clipy `SQLiteDataMigrator+V2.swift` | `F034`, `F035`, `F028`, `SPEC.md` § Schema and storage |
| **Pins** | Explicit SQLite ordering index on `(panel, pinOrder)` and partial index on `(lastCopiedAt DESC, id DESC) WHERE pinOrder IS NULL` to keep panel open and quick slots O(log N) at 100k rows. | **Adopt** | Buffer `DatabaseManager.swift:86` (composite ordering index) | `F038`, `F039`, `B04`, `B10` |
| **Hover / Focus** | Never call `NSApp.activate` on panel open; ensure search input never grabs key focus in hover mode and that closing panels restores target-app typing seamlessly on every display/Space. | **Adopt** | Buffer issues 7 & 93; Flycut issues 45, 134, 189 | `A002`, `A010`, `A013`, `A021`, `A022`, `DD-17` |
| **Retention** | Explicitly set `0700` directory and `0600` file permissions at creation time (not only `chmod` after writing) so no race window exposes newly created blobs or DB files. | **Adopt** | Ropy `redb.rs:44-47` | `F026`, `F027`, `SPEC.md` § Schema and storage (`DD-20`) |

---

## 5. Known-bug scenarios Orbit should test (filed as `needs-triage` issues)

Each scenario below was checked against Orbit's existing frozen tests (`Packages/ClipCore/Tests/ClipCoreTests/`), deduplicated across competitors (one issue per scenario), and filed as a `needs-triage` GitHub issue (already triaged by Artu into the slices):

1. **Re-copying the same item immediately after `clearHistory()` / `clearAll()` / `delete(id)`** (`F033`, `F024`, `F025`, `F019`; issue 42 of Orbit) — from Ropy issue 19. Today's `StorageAndRetentionTests.clearing` never re-copies after clearing.
2. **Display P3 / ICC color profile preservation in TIFF → PNG conversion** (`F015`; issue 43 of Orbit) — inferred from EcoPaste issue 1009 / `clipboard-rs` issue 35 (which itself was a Windows pixel/channel write-back bug; macOS ICC preservation is the analogous risk). Today's `CaptureTests.tiffToPNG` uses plain sRGB synthetic images only.
3. **Normal write plan for JPEG/HEIC/GIF images provides original + lazy PNG and TIFF (never file-URL-only)** (`F021`, `F014`, `F016`; issue 44 of Orbit) — merged from Buffer issue 42 and Clipy issue 319. Today's tests only inspect `T.tiff` on a PNG write plan, never JPEG/HEIC/GIF write plans.
4. **Universal Clipboard copies carrying ephemeral `useractivityd` file URLs alongside image/text** (`F017`, `F011`; issue 45 of Orbit) — from Clipy `PasteboardAvailableType.swift:41-55`. Today's `CaptureTests.universalClipboard` tests plain text only.
5. **Image deduplication after canonical representation selection/conversion** (`F024`, `F025`, `F014`, `F015`; issue 46 of Orbit) — motivated by Ropy issue 8 (ShareX duplicate image on **Windows 11**; analogous macOS multi-representation screenshot dedup risk). Today's `OwnWriteAndDedupTests` tests plain-text dedup only, with zero image dedup tests.
6. **Search-then-paste focus preservation in non-activating panels (including inline editors)** (`A013`, `A002`, `A004`; issue 47 of Orbit) — merged from Buffer issues 7 & 93, Clipy issue 237, and Flycut issue 189. Today's paste trials do not test typing a search query before Return.
7. **Concealed/transient markers skip before reading `org.nspasteboard.source` (password manager privacy ordering)** (`F001`, `F003`; issue 48 of Orbit) — merged from Buffer issue 74 and Flycut issues 22, 127, 252. Today's `F001` test has no `org.nspasteboard.source` entry on the snapshot to prove `sourceMarker` is never read on concealed copies.
8. **Accessibility-denied fallback (`F044`) has no headless unit test yet** (`F044`, `A020`; issue 49 of Orbit) — merged from Clipy issue 562 and Flycut issues 176 & 224. Today's `ClipCoreTests` has zero tests naming `F044`.

---

## 6. Licence compatibility & copyability

| Project | Licence | Language | Copyable into Orbit (MIT, Swift 6)? | Rule |
|---|---|---|---|---|
| **Ropy** | MIT | Rust | **Ideas only — never copy code** | Rust forbidden (`ADR-0001`). |
| **EcoPaste** | Apache-2.0 | Rust / TS | **Ideas only — never copy code** | Rust/Tauri forbidden (`ADR-0001`); Apache-2.0 NOTICE obligations unnecessary when taking ideas only. |
| **Buffer** | MIT | Swift | Code adaptable with MIT notice in file header + `THIRD_PARTY_NOTICES` (`ADR-0002`); **ideas only preferred** | Clean-room implementation against Orbit's `ClipCore` seam is cleaner (Buffer uses raw `SQLite3` + SwiftUI list, unlike Orbit's GRDB + AppKit `NSTableView`). |
| **Clipy** | MIT | Swift | Code adaptable with MIT notice in file header + `THIRD_PARTY_NOTICES` (`ADR-0002`); **ideas only preferred** | Clean-room reimplementation preferred; note Clipy uses `Sauce` (MIT) for layout-aware keycodes (worth studying for Copy-exactly #12). |
| **Flycut** | MIT | Objective-C | Code adaptable with MIT notice (`ADR-0002`); **ideas only** | Legacy Obj-C / `NSUserDefaults` architecture does not fit Orbit's Swift 6 / GRDB stack. |
| **ClipBar (Sarthak Labs) & Stash Memory** | Closed source / proprietary | Swift | **Do not copy or reverse-engineer** | Proprietary closed-source apps; benchmarked by owner only (`ready-for-human` issues 56 and 57). |
| **this-fifo/clipbar** | **No LICENSE** | Swift | **Do not copy code** | All rights reserved by default without a licence. |

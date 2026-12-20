# STATE

_Last updated: 2026-12-17, through PR #328 (`1297587`). v1, the redesigned Library (including Frosted Light/Dark, Settings toolbar and section bar, and 5 s Undo delete), notch panels (compact row buffer, idle view-pool purge, 100k search fast-path), drop-to-notch, chunked deletes with a bounded 10 s deleted-terms window, and sealed poll snapshots are built. Still to do: the owner's installed-app runs (guided by `scripts/owner-session.sh` and `docs/owner-runbook.md`; no A, B or D check has a recorded pass), the frozen-path edits in issues 124 and 228, the open SPEC questions, and the Maccy cutover._

## Mode

- **Autonomous since 2026-12-02 (owner decision).** The owner is out of the loop. Builders and the verifier work as `sinister2099`. Rules: `CLAUDE.md` (Roles and approval, Frozen paths, Closing keywords). Anything that physically needs the owner becomes one `ready-for-human` issue per item.
- **Low-burn daily cadence:** sessions start on the owner's "go"; each builder takes one item, avoids watch/poll/sleep loops, and stops after handoff.
- **Lanes:** Bunny takes heavy cross-cutting work; Codex takes capture, storage, bench, and infra; Gemini takes UI, settings, polish, and docs; Grok verifies risky PRs (`VERIFIER: PASS` on the current head SHA); Artu reviews and merges as SunnyBagal.
- **Daily handoff:** the daily "Next session" note lives in pinned issue 136.
- **Done since autonomous mode:**
  - Fix-forward & early slices (issue → PR): 12 → 13, 14 → 28, 3 → 35, 9 → 16, 6 → 36, 7 → 31, 39 → 40, 8 → 41, 4 → 58, 48 → 63, 10 → 55, 19 (dedup core) → 76, 32 (CI speed) → 37, 33 (competitor study) → 50.
  - Core & app feature slices through PR #99: PR #88 (own-write item-id marker recognised without reading), PR #82 (images & file references core), PR #89 (image grid & lazy image paste), PR #90 (search core), PR #91 (notch hover panels), PR #93 (pins core), PR #95 (search & preview in both panels), PR #98 (`F037` temporarily set false while WAL landed), PR #99 (pinned sections, quick slots, item actions).
  - Remaining v1 slices and benchmark seeding (PR #101–#130):
    - PR #101: ClipCore regex ignore rules (`F006`) with 50 ms budget and too-slow status (`F007`).
    - PR #104: WAL for ingest and truncate removed history.
    - PR #105: RegexFilter fails closed when ICU symbols are unavailable.
    - PR #107: Restore the `F037` passing flag after WAL.
    - PR #110: Adaptive poll scheduler (`F043`) and `CaptureService` wiring.
    - PR #112: Paste decision and fallback without Accessibility (`F044`).
    - PR #114: Verify `F009`/`F010`/`F042` per issue 3 and flip to passing.
    - PR #115: Storage clearing and retention (`ClipStore.clearHistory`, `clearAll`, `evict`).
    - PR #118: Background retention at launch and after live capture.
    - PR #120: Confirmed Clear History and Clear All menu actions.
    - PR #126: Persistent Settings and configurable global shortcut.
    - PR #128: Pause Capture, Ignore Next Copy, and visible paused indicator.
    - PR #129: WCAG contrast checks (`PanelPalette`), SPEC empty states, and AppKit leak probe.
    - PR #130: Seed isolated synthetic stores for the benchmark gate (`scripts/bench-seed.sh`).
  - Docs, CI infra, signposts, acceptance driver & cutover tooling (PR #132–#167):
    - PR #132 & PR #142: Refresh `STATE.md` through PR #130 and PR #137.
    - PR #137 (issue 92): Run the CI verifier-integrity guard on `ubuntu-latest` (ClipCore stays on `xcode-27`).
    - PR #135 (issue 133): B04 (`HotkeyPanelsVisible`) and B08 (`PastePosted`) `os_signpost` instrumentation.
    - PR #141 (issue 139): Test re-copying identical content after clearing history.
    - PR #143 (issue 138): Acceptance driver, slice 1 — framework plus `A001` and `A003`–`A008`.
    - PR #146 (issue 144): `scripts/signpost-report.sh` summarizing B04 and B08 latency from `xctrace`.
    - PR #147 (issue 145): Phase 6 v1.1 drop card and notch highlight mockups (`docs/design/drop-card/`).
    - PR #149 (issue 148): Acceptance driver, slice 2 — `A002` and `A009`–`A022`.
    - PR #152 (issue 150): B05 (`HoverPanelsVisible`) and B07 (`SearchResultsShown`) signposts and report budgets.
    - PR #153 (issue 151): Owner installed-app runbook (`docs/owner-runbook.md`).
    - PR #155 (issue 154): A020 `"Copied. Press ⌘V to paste"` hint panel and Accessibility Settings link when Accessibility is missing.
    - PR #157 (issue 156): Owner-run B03 image burst footprint script (`scripts/burst-footprint.sh`) and B06 (`VisibleThumbnails`) reporting.
    - PR #159 (issue 158): Acceptance driver, slice 3 — `A023`–`A028` (acceptance driver complete across slices 1–3, `A001`–`A028`).
    - PR #164 (issue 160): Owner-run B02 panel churn and B12 leak reporting (`scripts/churn-leaks.sh`) and `docs/owner-runbook.md` Step 3C.
    - PR #165 (issue 162): Shadow-week parity recorder (`tools/parity-recorder/`, shape-only diff records; added to `.github/CODEOWNERS` and `scripts/guard.sh` protected paths).
    - PR #166 (issue 161): Owner cutover guide (`docs/cutover.md`) for phased Maccy-to-Orbit cutover.
    - PR #167 (issue 163): Refresh `STATE.md` through PR #159 and update `docs/owner-runbook.md` for Slice 3 and `SearchResultsShown` (B05–B07).
  - Remaining owner-run budget scripts, v1 polish, audit fixes & CI tightening (PR #171–#210, #179):
    - PR #171 (issue 168): Parity recorder `summarize` subcommand for paste-safe grouped counts.
    - PR #172 (issue 170): Add parity recorder section to `docs/cutover.md` and refresh `STATE.md` through PR #167.
    - PR #173 (issue 169): Owner-run B13 storage retention check (`scripts/retention-check.sh`) and runbook Step 3D.
    - PR #175 (issue 174): Owner-run B11 pointer-moving CPU and active vs idle wakeups script (`scripts/cpu-wakeups.sh`) and runbook Step 3E.
    - PR #177 (issue 176): Owner-run B09 copy-to-visible latency script (`scripts/copy-latency.sh`) and runbook Step 3F.
    - PR #181 (issue 180): Owner-run B10 scale footprint comparison script (`scripts/scale-footprint.sh`) and runbook Step 3G.
    - PR #183 (issue 182): Layout-aware ⌘V virtual keycode for non-QWERTY and QWERTY-under-⌘ layouts (SPEC story 42, Copy exactly #12).
    - PR #185 (issue 184): Settings app picker for ignore list (story 4) and `⌘`/`⌃` hotkey modifier validation (`SPEC.md:250`).
    - PR #187 (issue 186): Privacy-safe shadow-week per-type pasteboard read duration logging (UTI + ms only for `.stored`/`.merged`).
    - PR #189 (issue 188): Update `README.md` with v1 overview, build/test steps, and doc links.
    - PR #192 (issue 190): Paste-safe shadow-week per-type read-timing report script (`scripts/read-timings-report.sh`).
    - PR #193 (issue 191): Standalone AppKit probe runner (`scripts/run-app-probes.sh`).
    - PR #196 (issue 194): Read-only owner preflight checklist (`scripts/preflight-check.sh`).
    - PR #197 (issue 195): Standalone `App/Tests/AccessibilityHintAppProbe.swift` (A020 hint panel + read-only `PasteKeyCode` lookup).
    - PR #199 (issue 198): Stop holding `DatabaseQueue` for full blob/thumbnail scans during retention (audit H1).
    - PR #201 (issue 200): Linear-time HTML extraction on unmatched `<` and readable RTF/HTML preview text (audit L4, L1).
    - PR #203 (issue 202): Shift search pill below the `68×18` Paused notch indicator and collapse CR/CRLF row titles (audit L3, L5).
    - PR #206 (issue 204): Avoid thumbnail burst decode stalls and cache failed-thumbnail hashes (audit M1, M2).
    - PR #208 (issue 207): Record `DroppedRepresentation(.conversionFailed)` when image preparation fails (audit L2).
    - PR #210 (issue 209): Owner-run script bug fixes across `burst-footprint`, `copy-latency`, `cpu-wakeups`, `signpost-report`, and `paste-trials`.
    - PR #179 (issue 178): Run `tools/parity-recorder` tests (35 tests) and `scripts/test_*.py` unit tests (63 tests) in `.github/workflows/ci.yml`.
  - Post-v1 UI polish, preview performance, Orbit Library & brand icons (PR #213–#242):
    - PR #213 & PR #214 (issues 211, 212): Refresh `STATE.md`, `docs/owner-runbook.md`, and `docs/cutover.md` for landed v1 scripts.
    - PR #218 (issue 215): Flush panels under the notch with the search bar integrated atop the text panel.
    - PR #219 (issue 216): Maccy-style hover side preview panel with dwell, live retarget, and metadata footer.
    - PR #221 (issue 220): Contiguous TextKit 1 layout and non-auto-hiding scroller to eliminate the preview layout loop.
    - PR #223 (issue 222): Non-overlapping frame-based preview footer table and 720 pt panel height.
    - PR #225 (issue 224): Recover stuck sleep/lock pause state and gate startup clipboard capture on saved `changeCount`.
    - PR #229 (issue 227): Match panels in the acceptance driver by 440 pt width and position across 240–720 pt heights.
    - PR #231 (issue 230): Cut preview main-thread retarget cost (16 KB cap, 80 ms retarget debounce, off-main 28 px app icon rasterization, early-stop RTF/HTML extraction).
    - PR #233 & PR #235 (issues 232, 234): Orbit Library core & UI with category/app keyset browsing, stats, and one-click `0600` secure `.txt` (inside an Orbit-owned subfolder) and image exports.
    - PR #238 & PR #240 (issues 237, 239): 50/50 split Library layout, atomic hover-to-preview using bounded `TextExtraction.previewText`, embedded Settings section, and Spotlight/Dock reopen.
    - PR #242: Orbit menu-bar template glyph and app icon (`App/Resources/Assets.xcassets`, `App/Sources/BrandIcons.swift`).
  - Memory, drop-to-notch, redesign & reliability (PR #244–#267, then round 9):
    - PR #244 (issue 243): Cut the memory left after using the panels, side preview and Library (B02, not yet measured on the installed app).
    - PR #245 (issue 236): `BenchStoreLease` unlocks its lock explicitly when released.
    - PR #247 (issue 246): Library visual pass, sidebar overhaul, and compact window sizes.
    - PR #250 (issue 248): `STATE.md`, `README.md` and `docs/owner-runbook.md` through PR #242.
    - PR #251 (issue 249): Layout-aware paste trials and preview width updates.
    - PR #253 & PR #255 (issues 252, 254): Drop-to-notch: core states and safe ingestion, then the AppKit UI, drag monitor and probe.
    - PR #256: Panels stuck on one Space, capture stopping silently, and Library and export hardening.
    - PR #257–#261: UI rounds 1–7. Switchable Library designs and panel backgrounds, zoomable image preview, hover previews, new buttons, keyboard and accessibility work, and Orbit's place in ⌘-Tab.
    - PR #263 (issue 262): Harbor design; Slate and Graphite refreshed.
    - PR #265 (issue 264): The ignored-app notice no longer logs a bundle ID.
    - PR #266: Harbor's layout in every theme, and one hover highlight in the Library sidebar.
    - PR #267: App icon uses the menu bar's ringed planet.
    - Round 9: a visible state and Try Again when history won't open; the cause shown when a copy or drop can't be saved; no dead links when a clip's file is gone; exported images `0600`.
  - Preview, capture controls, probe tooling & deletion reliability (PR #271–#277):
    - PR #271 (issue 270): Preview follows the current selection; the drop hover icon keeps its scale after layout; preserve the intended paste destination, explain optional Accessibility access, reject mixed-source batches consistently, and consume Ignore Next Copy once across an overlapping copy and drop.
    - PR #272: Settings privacy dashboard with live capture status, pause/resume and Ignore Next Copy controls, updated by notifications.
    - PR #273: Reuse one AppKit probe build cache, guarded by a kernel lock, with a private build when the cache is busy.
    - PR #275 (issue 274): Confirmed Delete Last Hour keeps pins and older items; serialize history writes, batch single-delete search-index rewrites with a persisted rebuild marker, wait for requested panel/chord/Library deletes at quit, and defer termination failures to a category-only next-launch notice.
    - PR #277 (issue 276): Suppress that notice when Clear on Quit's only failure was a search-index rewrite repaired by the final quit drain; retain notices for other failures.
  - UI polish, Frosted theme, memory/deletion scale, undo toast & sealed polls (PR #279–#328):
    - PR #279 (issue 278): Refresh `STATE.md` and `docs/owner-runbook.md` Step 5 deletion/quit checklist through PR #277.
    - PR #281 (issue 280): Remove deleted rows immediately after single-delete commits.
    - PR #283 (issue 282): Five UI fixes (VoiceOver hint, error copy, About info, reduced-motion guard, Settings focus).
    - PR #285 (issue 284): Standard macOS toolbar for sections in the standalone Settings window.
    - PR #289 (issue 288): Clearer Library category icons, colours, and collapsible sidebar sections.
    - PR #293 (issue 292): Dec 16 bug sweep (search trim, prose/code category fix, off-main `.txt` export pagination, HTML `<` preservation, wake/lock pause preservation, Settings number validation, Library Down-arrow pagination, launch-at-login refresh, quick-slot beep).
    - PR #296 (issue 294): Library motion polish (copy check-flash without toast, interruptible animations, 150 ms delayed spinners, click-through toast, feed row stagger).
    - PR #298 (issue 297): Place `About Orbit` directly above `Quit` in the status menu.
    - PR #299 (issue 286): Add the Frosted Library design following system Light and Dark appearances, with denser header and Settings toolbar plates.
    - PR #301 (issue 300): B01–B13 budget audit, frame-laid-out panel cells with `CALayer.contents` thumbnails, 60 s idle panel view-pool and SQLite cache purge, and 100k-row `B07` search fast-path.
    - PR #304 (issue 303): Panel and drop-card motion polish (keep search rows while loading, dim late results, fade drop card).
    - PR #306 (issue 305): Chunked incremental FTS5 merge with a bounded 10 s deleted-terms window under steady capture, plus yielding crash-resumable Delete Last Hour (`PRAGMA user_version` bit 1).
    - PR #309 (issue 290): Embedded Library Settings section bar with `⌘1`–`⌘5` shortcuts, VoiceOver tab-group semantics, and an `Open in Window` button.
    - PR #311 (issue 310): Stabilize flaky hover-intent and missing-file offscreen probes.
    - PR #313 (issue 312): Add a legible plate behind the embedded Settings title and subtitle over Frosted glass.
    - PR #316 (issue 307): Pack `PanelDisplayWindow` rows into a contiguous `CompactRowBuffer` with lazy `PinSlotBadge`s and shared row shadows to reduce B02 slab fragmentation.
    - PR #320 (issue 314): Library delete with a 5 s Undo toast (`⌘Z` / Undo) and crash-safe `pending_delete` staging (`PRAGMA user_version` bit 2), flushed on quit, clear, second delete, or panel delete.
    - PR #321 (issue 317): Read each polled pasteboard at poll time off the main thread (`SealedCapture`) so rapid copies made while the capture queue is held are saved in order.
    - PR #325 (issue 315): Contrast and keyboard fixes (denser Frosted-dark plates and secondary text, single keyboard-reachable RTL-mirrored Hover Preview control, clip-kind accessibility names on Library row Copy/More buttons, drop dangling `·` in delete undo toast).
    - PR #328 (issue 326): Make the embedded Settings section bar one keyboard focus group with arrow-key navigation and RTL mirroring.
- **Test rule (issue 71):** a test that needs an own write gets it the way the app does (`writePlan` or `recordOwnWrite` first), never by putting an item ID in the marker's data.
- **Test rule (issue 81):** a new test never asserts that something isn't built yet (e.g. "images aren't stored"): once merged it's frozen and blocks the slice that builds it. Say such limits in the PR text instead.

## Phase

- **Phase 0 (setup check): done.** Toolchain verified: Xcode 27.2, XcodeGen 2.49.0, one Apple Development identity, gh authenticated, origin = `SunnyBagal/orbit`.
- **Phase 1 (Maccy research): done**, with the database and settings parts skipped (see below).
- **Grill-me: done.** Q1–Q14 are settled; see `docs/research/grill-log.md`.
- **`SPEC.md`: approved** (2026-12-01), with the review fixes applied.
- **Phase 3 (verifiers before features): built and merged.**
  - Guard (pre-commit hook via `init.sh`) and CI (verifier-integrity guard on `ubuntu-latest` since PR #137 + `touches-protected` reporting + ClipCore feature ratchet on `xcode-27`).
  - Empty-shell baseline: idle **13.09 MiB**, after use 14.47, peak 15.64, CPU 0.020 %, 0 wakeups/s (n=5). See `docs/research/orbit-shell-baseline.md`.
- **v1 core & app implementation, and v1.1 drop-to-notch: built, through `1297587`** (`44/89` entries passing in `features.json`: `44/44` `F`, `0/28` `A`, `0/13` `B`, `0/4` `D`).

## Done

- Repo skeleton: `CLAUDE.md`, `GLOSSARY.md`, `LICENSE` (MIT), `README.md`, `.gitignore`, `docs/agents/` (skills setup), `docs/adr/`, `docs/research/`.
- `docs/adr/0001-stack.md`: stack decisions. `docs/adr/0002-open-source-distribution.md`: MIT now; Developer ID, notarization, Homebrew and Sparkle deferred.
- `docs/research/maccy-teardown.md`: Maccy 2.8.0 from source, with file:line references.
- `docs/research/maccy-baseline.md`: single snapshot (n=1), `phys_footprint` 185 MB after clearing history, peak 1.6 GB before clearing, 2 days uptime.
- `docs/research/competitors.md` (PR #50): competitor study.
- `docs/design/notch-ui/`: notch panel design options (`option-a`, `option-b`, `option-c`).
- `docs/design/drop-card/`: v1.1 drop card and notch highlight mockups (`D001–D004`, Phase 6; built in PRs #253 and #255).
- `docs/owner-runbook.md` (PR #153, updated through Dec 17): one-sitting installed-app verification runbook (Steps 0–5, including Steps 3A–3H and manual deletion/quit checks), paired with guided `scripts/owner-session.sh`.
- `docs/cutover.md` (PR #166, updated PR #172): owner phased Maccy-to-Orbit cutover guide.
- `AcceptanceTests/` + `tools/acceptance-driver/` (PRs #143, #149, #159): complete acceptance driver covering slices 1–3 (`A001`–`A028`).
- Owner-run budget & diagnostic scripts: `scripts/owner-session.sh` (guided one-sitting runner with `--dry-run`), `scripts/signpost-report.sh` (B04–B08), `scripts/burst-footprint.sh` (B03), `scripts/churn-leaks.sh` (B02/B12), `scripts/retention-check.sh` (B13, PR #173), `scripts/cpu-wakeups.sh` (B11, PR #175), `scripts/copy-latency.sh` (B09, PR #177), `scripts/scale-footprint.sh` (B10, PR #181), `scripts/read-timings-report.sh` (shadow week, PR #192), `scripts/preflight-check.sh` (PR #196), and `scripts/run-app-probes.sh --task local-probes` (every standalone AppKit probe in `App/Tests/`, PRs #193, #197, #273).
- The probe runner keeps its logs under `~/Projects/orbit-work/builds/<task>/logs/`. For installed-app checks, start with `scripts/owner-session.sh --dry-run`. The interactive session saves results under `~/Projects/orbit-work/builds/owner-session-<unique>/`. The standalone paste trial and the measurements in Steps 3C through 3H require `--owner-run`. Follow [Step 3 of the runbook](docs/owner-runbook.md#step-3--owner-only-scripts) for flags and fresh store paths.
- `tools/parity-recorder/` (PRs #165, #171): shadow-week shape-only parity recorder + `summarize` subcommand (`CODEOWNERS` and `scripts/guard.sh` protected).
- `scripts/maccy-db-structure.sh`: read-only, structure-only database query for later use.

## Skipped or blocked

- **Maccy database:** TCC-protected container; the owner declined Full Disk Access for the terminal. Still off limits: no agent asks for or works around it.
- **Maccy settings (`defaults`):** blocked for the same reason, and still off limits. The owner's actual values are unknown.

## Status

- **`features.json` on `main` (`1297587`):** **44/89 passing** — all **44/44** ClipCore `F` IDs pass (`F001–F044`); acceptance (`A001–A028`, `0/28`), budgets (`B01–B13`, `0/13`), and v1.1 drop-to-notch (`D001–D004`, `0/4`) remain `false`. The code for them is built; they wait for owner installed-app runs and the gate wiring in issue 124.
- **App slices:** Capture (with pause/sleep recovery, saved-`changeCount` startup gating, and off-main sealed poll snapshots), dedup, images + lazy paste, flush 720 pt panels (`CompactRowBuffer`, lazy `PinSlotBadge`, 60 s idle view-pool purge, 100k `B07` search fast-path) with in-panel search + Maccy-style hover side preview (bounded RTF/HTML extraction), pins + quick slots, hover mode, Orbit Library window (five designs including Frosted Light/Dark with one layout, collapsible category/app sidebar, hover-to-preview, zoomable images, `0600` `.txt` and image exports, 5 s Undo delete toast, embedded Settings section bar with `⌘1`–`⌘5` / arrow-key navigation / `Open in Window`, Dock and Spotlight reopen), standalone Settings toolbar window with live privacy dashboard, switchable panel backgrounds, drop-to-notch, brand icons, `About Orbit` status menu item, background retention (non-blocking blob scans), confirmed Delete Last Hour / Clear History / Clear All, Clear on Quit, Pause Capture / Ignore Next Copy, layout-aware ⌘V paste, contrast/empty-state/leak checks, isolated benchmark-store seeding, B04–B08 signposts, shadow-week per-type read timings, and the A020 missing-Accessibility hint panel are all on `main`.
- **Deletion and quit:** Delete Last Hour uses the hour ending when confirmed, based on last-copy time (both bounds included); pins stay, an older item copied again in that hour is deleted entirely, and execution yields in chunks with crash-resume (`PRAGMA user_version` bit 1, PR #306). Single deletes remove rows immediately (PR #281) and schedule yielding chunked FTS5 merges after ~2 s idle (`user_version` bit 0) with a bounded **10 s deleted-terms window** under steady capture (PR #306). Library deletes stage crash-safe `pending_delete` rows (`user_version` bit 2) behind a 5 s `"Deleted"` / `Undo` toast (`⌘Z` or click restores; expiry, second delete, clear, panel delete, or quit commits immediately; PRs #320, #325). Normal quit waits for requested panel, keyboard-chord, and Library deletes (including mid-window undo deletes and requests accepted while quitting). Failures during termination show no error UI then; a category-only notice is persisted before the quit reply and shown once at next launch (PR #277 omits only a Clear on Quit rewrite failure repaired by the final drain). These paths still need installed-app checks (runbook Step 5 / `scripts/owner-session.sh`).
- **Acceptance driver:** complete on `main` across slices 1–3 (`A001`–`A028`; PRs #143, #149, #159). Only the owner runs `tools/acceptance-driver/run.sh`.
- **Paste trials:** issue 9 merged (PR #16, updated PR #210). Agents never run `scripts/paste-trials.sh` (needs Accessibility); tracked for the owner in issue 30.
- **Infra & approval:** Review-based approval via `.github/CODEOWNERS` (PR #11); verifier-integrity guard runs on `ubuntu-latest` (PR #137) and is taken from the base commit in CI, while ClipCore (plus acceptance-driver, `tools/parity-recorder`, and `scripts/test_*.py` unit tests since PR #179) runs on `xcode-27`; `SPEC.md`, `ClipCoreTestSupport/`, `HarnessTests/`, `bench/budgets.json`, `bench/workload/`, `scripts/mem-gate.sh`, `tools/acceptance-driver`, and `tools/parity-recorder` protected, other ClipCore tests append-only.

## What's left

1. **Agent-buildable v1 and v1.1 work:** built through PR #328 (Library at 105k scale is in open PR #329 for issue 319); deletion/quit and budget checks used offscreen synthetic probes, not installed-app acceptance. See pinned issue 136 for the latest handoff.
2. **Owner's frozen-path edits:**
   - Issue 124: wire `scripts/bench-seed.sh` into frozen `scripts/mem-gate.sh --mode full`.
   - Issue 228: adjust frozen `HoverPlan.away` in `AcceptanceTests` so the away point sits outside the 720 pt panels.
3. **Owner installed-app runs (`ready-for-human`, flips `A` / `B` / `D` IDs; guided via `scripts/owner-session.sh` and `docs/owner-runbook.md`):**
   - Issue 30: paste-trials script on installed app (plus live Dvorak / Dvorak–QWERTY ⌘ spot check from PR #183).
   - Issue 84: B03 image capture footprint (`scripts/burst-footprint.sh`) and B06 thumbnail latency.
   - Issue 85: hover activation, focus, Spaces, and latency.
   - Issue 94: installed search, preview, focus, and memory budgets (including B10 `scripts/scale-footprint.sh`).
   - Issue 96: installed pin sections, quick slots, and item shortcuts.
   - Issue 116: B13 storage retention (`scripts/retention-check.sh`) on installed app.
   - Issue 127: Settings (including app picker & `⌘`/`⌃` hotkey rule) and login preferences on installed app.
   - Issue 134: menu bar, contrast, empty states, and leaks (`scripts/churn-leaks.sh`) on installed app (A024, A026, A027, A028).
   - Deletion and quit: runbook Step 5 on test-only history in a normal launch, including Delete Last Hour, all three single-delete routes, both clears, Clear on Quit and next-launch notices.
   - Plus B09 (`scripts/copy-latency.sh`, Step 3F) and B11 (`scripts/cpu-wakeups.sh`, Step 3E), and phased cutover (`docs/cutover.md`).
4. **SPEC open questions (`ready-for-human`):** Issues 51 (Universal Clipboard temp file URLs), 53 (single-key OFFSET lookup for scrollbar jumps), 77 (formatted text merge vs plain text), 83 (dedup for unknown-types-only copies), 205 (age-limit eviction when idle for days), 217 (SPEC update for flush 720 pt panels, in-panel search bar, and hover side preview), and 226 (reading fallback image type when preferred type is empty/unusable). Also parked frozen-test/owner items (issues 15, 38, 52, 54, 56, 57, 71, 81).
5. **v1.1 drop-to-notch:** built ahead of the cutover (PRs #253, #255). `D001–D004` are still unverified on the installed app.
6. **Maccy cutover:** not started; phases in `docs/cutover.md`.

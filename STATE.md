# STATE

_Last updated: 2026-12-05, through PRs #164–#167 (`70f88cd`); v1 core/app slices, B02–B08/B12 tooling, the full acceptance driver (slices 1–3, A001–A028), the shadow-week parity recorder, and the owner cutover guide are on `main`, awaiting owner installed-app runs and gate edit._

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
- **v1 core & app implementation: built and merged through PR #130** (`44/89` entries passing in `features.json`: `44/44` `F`, `0/28` `A`, `0/13` `B`, `0/4` `D`).

## Done

- Repo skeleton: `CLAUDE.md`, `LICENSE` (MIT), `README.md`, `.gitignore`, `docs/agents/` (skills setup), `docs/adr/`, `docs/research/`.
- `docs/adr/0001-stack.md`: stack decisions. `docs/adr/0002-open-source-distribution.md`: MIT now; Developer ID, notarization, Homebrew and Sparkle deferred.
- `docs/research/maccy-teardown.md`: Maccy 2.8.0 from source, with file:line references.
- `docs/research/maccy-baseline.md`: single snapshot (n=1), `phys_footprint` 185 MB after clearing history, peak 1.6 GB before clearing, 2 days uptime.
- `docs/research/competitors.md` (PR #50): competitor study.
- `docs/design/notch-ui/`: notch panel design options (`option-a`, `option-b`, `option-c`).
- `docs/design/drop-card/`: v1.1 drop card and notch highlight mockups (`D001–D004`, Phase 6).
- `docs/owner-runbook.md` (PR #153, updated PRs #164, #167): one-sitting installed-app verification runbook.
- `docs/cutover.md` (PR #166): owner phased Maccy-to-Orbit cutover guide.
- `AcceptanceTests/` + `tools/acceptance-driver/` (PRs #143, #149, #159): complete acceptance driver covering slices 1–3 (`A001`–`A028`).
- `scripts/signpost-report.sh` (B04–B08, PRs #146, #152, #157), `scripts/burst-footprint.sh` (B03, PR #157), and `scripts/churn-leaks.sh` (B02/B12, PR #164).
- `tools/parity-recorder/` (PR #165): shadow-week shape-only parity recorder (`CODEOWNERS` and `scripts/guard.sh` protected).
- `scripts/maccy-db-structure.sh`: read-only, structure-only database query for later use.

## Skipped or blocked

- **Maccy database:** TCC-protected container; the owner declined Full Disk Access for the terminal. Still off limits: no agent asks for or works around it.
- **Maccy settings (`defaults`):** blocked for the same reason, and still off limits. The owner's actual values are unknown.

## Status

- **`features.json` on `main` (`70f88cd`):** **44/89 passing** — all **44/44** ClipCore `F` IDs pass (`F001–F044`); acceptance (`A001–A028`, `0/28`), budgets (`B01–B13`, `0/13`), and v1.1 drop-to-notch (`D001–D004`, `0/4`) remain `false` pending owner installed-app runs, gate wiring, and v1.1 work.
- **App slices:** Capture, dedup, images + lazy paste, search + preview, pins + quick slots, hover mode, background retention, confirmed Clear History / Clear All, persistent Settings + configurable shortcut, Pause Capture / Ignore Next Copy + paused indicator, contrast/empty-state/leak checks, isolated benchmark-store seeding, B04–B08 signposts, and the A020 missing-Accessibility hint panel are all on `main` (PRs #82–#159).
- **Acceptance driver:** complete on `main` across slices 1–3 (`A001`–`A028`; PRs #143, #149, #159). Only the owner runs `tools/acceptance-driver/run.sh`.
- **Paste trials:** issue 9 merged (PR #16). Agents never run `scripts/paste-trials.sh` (needs Accessibility); tracked for the owner in issue 30.
- **Infra & approval:** Review-based approval via `.github/CODEOWNERS` (PR #11); verifier-integrity guard runs on `ubuntu-latest` (PR #137) and is taken from the base commit in CI, while ClipCore stays on `xcode-27`; `SPEC.md`, `ClipCoreTestSupport/`, `HarnessTests/`, `bench/budgets.json`, `bench/workload/`, `scripts/mem-gate.sh`, and `tools/parity-recorder` (PR #165) protected, other ClipCore tests append-only.

## What's left

1. **Active agent items (see pinned issue 136 for daily handoff):** issue 168 (parity recorder `summarize` subcommand for paste-safe grouped counts), issue 169 (owner-run B13 retention script `scripts/retention-check.sh`).
2. **Owner's frozen-gate edit:** Issue 124 (`scripts/mem-gate.sh --mode full` calling `scripts/bench-seed.sh` from PR #130).
3. **Owner installed-app runs (`ready-for-human`, flips `A` / `B` IDs):**
   - Issue 30: paste-trials script on installed app.
   - Issue 84: B03 image capture footprint and B06 thumbnail latency.
   - Issue 85: hover activation, focus, Spaces, and latency.
   - Issue 94: installed search, preview, focus, and memory budgets.
   - Issue 96: installed pin sections, quick slots, and item shortcuts.
   - Issue 116: B13 storage retention on installed app.
   - Issue 127: Settings and login preferences on installed app.
   - Issue 134: menu bar, contrast, empty states, and leaks on installed app (A024, A026, A027, A028).
4. **SPEC open questions (`ready-for-human`):** Issues 51 (Universal Clipboard temp file URLs), 53 (single-key OFFSET lookup for scrollbar jumps), 77 (formatted text merge vs plain text), 83 (dedup for unknown-types-only copies). Also parked frozen-test/owner items (issues 38, 54, 56, 57, 71, 81).
5. **v1.1 drop-to-notch:** `D001–D004` (after v1 cutover; Phase 6 drop card and notch highlight mockups in `docs/design/drop-card/`).

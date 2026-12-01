# STATE

_Last updated: 2026-12-02, review-based approval merged (PR #11); fix-forward issues in progress._

## Phase

- **Phase 0 (setup check): done.** Toolchain verified: Xcode 27.2, XcodeGen 2.49.0, one Apple Development identity, gh authenticated, origin = `SunnyBagal/orbit`.
- **Phase 1 (Maccy research): done**, with the database and settings parts skipped (see below).
- **Grill-me: done.** Q1–Q14 are settled; see `docs/research/grill-log.md`.
- **`SPEC.md`: approved** (2026-12-01), with the review fixes applied.
- **Phase 3 (verifiers before features): built, awaiting owner review.**
  - `features.json`: 87 entries, all `"passes": false`.
  - ClipCore seam and harness: harness green; behaviour tests red by design.
  - Gate script, workload fixtures and draft budgets.
  - The empty-shell baseline: idle **13.09 MiB**, after use 14.47, peak 15.64, CPU 0.020 %, 0 wakeups/s (n=5). See `docs/research/orbit-shell-baseline.md`.
  - Guard (pre-commit hook via `init.sh`) and CI (guard + `touches-protected` reporting + ClipCore feature ratchet).
  - **No feature code or UI until the owner says go.**

## Done

- Repo skeleton: `CLAUDE.md`, `LICENSE` (MIT), `README.md`, `.gitignore`, `docs/agents/` (skills setup), `docs/adr/`, `docs/research/`.
- `docs/adr/0001-stack.md`: the stack decisions. `docs/adr/0002-open-source-distribution.md`: MIT now; Developer ID, notarization, Homebrew and Sparkle deferred.
- `docs/research/maccy-teardown.md`: Maccy 2.8.0 from source, with file:line references. Covers capture, data model, dedup, loading and image retention, the popup and click handling, the paste flow, settings, the upstream PRs and #1577, behaviours to copy, and proposed deliberate differences.
- `docs/research/maccy-baseline.md`: single snapshot (n=1). `phys_footprint` 185 MB after the history was cleared; peak 1.6 GB before it was cleared; 2 days of uptime.
- `scripts/maccy-db-structure.sh`: read-only, structure-only database query for later use.

## Skipped or blocked

- **Maccy database:** TCC-protected container; the owner declined Full Disk Access for the terminal. Revisit in the Phase 3 loaded baseline with temporary access.
- **Maccy settings (`defaults`):** blocked for the same reason. The owner's actual values are unknown.

## Awaiting owner

- **Walking skeleton: merged (PR #1).** 14 core IDs pass: F001–F005, F008–F010, F017, F019, F020, F023, F027, F042.
- **Paste trials:** not yet. Don't run `scripts/paste-trials.sh` until #9 merges.
- **Infra hardening (owner-approved, on main):** guard taken from the base commit in CI; `core.quotePath=false` and `--no-renames` for path matching; skipped/cancelled tests count as not passing; `SPEC.md`, `ClipCoreTestSupport/` and `HarnessTests/` protected, other ClipCore tests append-only; features.json F043 (DD-26 adaptive poll), F044 (Accessibility-missing hint), B09 "while active".
- **Fix-forward (one PR per issue: #12, #3, #9, #5, #6, #7, #10, #4, #8):** #12 closed (CI switch-over fallback removed).
- **KeyboardShortcuts:** deferred until Settings; the native Carbon hotkey stays for now.
- **Review-based approval (merged, PR #11, by the bot `sinister2099`):** `[owner-approved]` markers removed; approval = @SunnyBagal's GitHub review via `.github/CODEOWNERS`; guard = tripwire + structural rules (PR #2 reviewer finding 4, finding 6, finding 7, finding 8 and finding 9 addressed). PR #2 (title-marker approval) closed in favour of it.

## Next phase plan (after owner review)

1. Add GRDB (approval needed), then implement ClipCore feature by feature against the red tests, one `features.json` entry at a time.
2. Integrate ClipCore into the app; implement `mem-gate.sh --mode full` fixture seeding (owner approval needed for gate edits).
3. Acceptance suite (outside-in) and `os_signpost` latency instrumentation for B4–B8.
4. Phase 6: `/design-shotgun` mockups (notch panels + drop card) before any UI code.

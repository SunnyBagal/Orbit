# STATE

_Last updated: 2026-12-02, process text (issue 34); fix-forward nearly done._

## Mode

- **Autonomous since 2026-12-02 (owner decision).** The owner is out of the loop. Artu reviews and merges, as SunnyBagal, only after the verifier (Cursor/Grok) posts `VERIFIER: PASS` on the current head SHA. Builders and the verifier work as `sinister2099`. Rules: `CLAUDE.md` (Roles and approval, Frozen paths, Closing keywords). Anything that physically needs the owner becomes one `ready-for-human` issue per item.
- **Lanes and order.** The fix issues are done or parked (below). Feature slices run in two streams, one issue at a time each: **core** (`ClipStore.swift`, `Database.swift`, new ClipCore files): 19 dedup, 20 images core, 21 search core, 22 pins core; **app** (Codex: `Panels.swift`, `OrbitApp.swift`, `Paster.swift`, new App files): images app, search app, pins app, then 23 hover mode. A core part merges before the app part that uses it. Artu assigns lanes.
- **Done since autonomous mode** (issue → PR): 12 → 13, 14 → 28, 3 → 35, 9 → 16, 6 → 36, 7 → 31, 39 → 40, 8 → 41, 4 → 58, 48 → 63, 10 → 55, 19 (dedup core) → 76, 32 (CI speed) → 37, 33 (competitor study) → 50. Open: 20 (images core) → 82, waiting on issue 81; 21 (search core) in progress. Parked for the owner: issue 5 (frozen panel tests read the item-id marker; options in issue 71).
- **Test rule (issue 71):** a test that needs an own write gets it the way the app does (`writePlan` or `recordOwnWrite` first), never by putting an item ID in the marker's data.
- **Test rule (issue 81):** a new test never asserts that something isn't built yet (e.g. "images aren't stored"): once merged it's frozen and blocks the slice that builds it. Say such limits in the PR text instead.
- **After the fix issues, feature slices in this order:** dedup, images, search, pins, hover mode, then the notch UI (drop-to-notch is v1.1).

## Phase

- **Phase 0 (setup check): done.** Toolchain verified: Xcode 27.2, XcodeGen 2.49.0, one Apple Development identity, gh authenticated, origin = `SunnyBagal/orbit`.
- **Phase 1 (Maccy research): done**, with the database and settings parts skipped (see below).
- **Grill-me: done.** Q1–Q14 are settled; see `docs/research/grill-log.md`.
- **`SPEC.md`: approved** (2026-12-01), with the review fixes applied.
- **Phase 3 (verifiers before features): built and merged.**
  - `features.json`: 89 entries, 14 `passes: true` on main (the ratchet itself reads the test log).
  - ClipCore seam and harness: harness green; behaviour tests red by design.
  - Gate script, workload fixtures and draft budgets.
  - The empty-shell baseline: idle **13.09 MiB**, after use 14.47, peak 15.64, CPU 0.020 %, 0 wakeups/s (n=5). See `docs/research/orbit-shell-baseline.md`.
  - Guard (pre-commit hook via `init.sh`) and CI (guard + `touches-protected` reporting + ClipCore feature ratchet).
  - Feature code follows the fix issues, in the slice order under Mode.

## Done

- Repo skeleton: `CLAUDE.md`, `LICENSE` (MIT), `README.md`, `.gitignore`, `docs/agents/` (skills setup), `docs/adr/`, `docs/research/`.
- `docs/adr/0001-stack.md`: the stack decisions. `docs/adr/0002-open-source-distribution.md`: MIT now; Developer ID, notarization, Homebrew and Sparkle deferred.
- `docs/research/maccy-teardown.md`: Maccy 2.8.0 from source, with file:line references. Covers capture, data model, dedup, loading and image retention, the popup and click handling, the paste flow, settings, the upstream PRs and #1577, behaviours to copy, and proposed deliberate differences.
- `docs/research/maccy-baseline.md`: single snapshot (n=1). `phys_footprint` 185 MB after the history was cleared; peak 1.6 GB before it was cleared; 2 days of uptime.
- `scripts/maccy-db-structure.sh`: read-only, structure-only database query for later use.

## Skipped or blocked

- **Maccy database:** TCC-protected container; the owner declined Full Disk Access for the terminal. Still off limits: no agent asks for or works around it.
- **Maccy settings (`defaults`):** blocked for the same reason, and still off limits. The owner's actual values are unknown.

## Status

- **Walking skeleton: merged (PR #1).** 14 core IDs pass: F001–F005, F008–F010, F017, F019, F020, F023, F027, F042.
- **Paste trials:** issue 9 is merged (PR 16). Agents never run `scripts/paste-trials.sh`: it needs the Accessibility grant, which is the owner's, so a paste trial is a `ready-for-human` item.
- **Infra hardening (owner-approved, on main):** guard taken from the base commit in CI; `core.quotePath=false` and `--no-renames` for path matching; skipped/cancelled tests count as not passing; `SPEC.md`, `ClipCoreTestSupport/` and `HarnessTests/` protected, other ClipCore tests append-only; features.json F043 (DD-26 adaptive poll), F044 (Accessibility-missing hint), B09 "while active".
- **Fix-forward (one PR per issue):** see "Done since autonomous mode" under Mode.
- **KeyboardShortcuts:** deferred until Settings; the native Carbon hotkey stays for now.
- **Review-based approval (merged, PR #11, by the bot `sinister2099`):** `[owner-approved]` markers removed; approval = the code owner's GitHub review via `.github/CODEOWNERS` (now Artu's, see Mode); guard = tripwire + structural rules (PR #2 reviewer finding 4, finding 6, finding 7, finding 8 and finding 9 addressed). PR #2 (title-marker approval) closed in favour of it.

## Next phase plan

1. GRDB is in (PR 1). Implement ClipCore feature by feature against the red tests, one `features.json` slice per PR, in the slice order under Mode.
2. Integrate ClipCore into the app. `mem-gate.sh --mode full` fixture seeding needs a gate edit, and the gate is frozen: a `ready-for-human` issue.
3. Acceptance suite (outside-in) and `os_signpost` latency instrumentation for B4–B8.
4. Phase 6: `/design-shotgun` mockups (notch panels + drop card) before any UI code.

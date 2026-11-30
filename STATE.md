# STATE

_Last updated: 2026-11-30, end of Phase 0 and Phase 1._

## Phase

- **Phase 0 (setup check): done.** Toolchain verified: Xcode 27.2, XcodeGen 2.49.0, one Apple Development identity, gh authenticated, origin = `SunnyBagal/orbit`.
- **Phase 1 (Maccy research): done**, with the database and settings parts skipped (see below).
- **Next: grill-me session with the owner.** It resolves the open decisions below and produces `SPEC.md` and `features.json`. **No app code until the owner says go.**

## Done

- Repo skeleton: `CLAUDE.md`, `LICENSE` (MIT), `README.md`, `.gitignore`, `docs/agents/` (skills setup), `docs/adr/`, `docs/research/`.
- `docs/adr/0001-stack.md`: the stack decisions. `docs/adr/0002-open-source-distribution.md`: MIT now; Developer ID, notarization, Homebrew and Sparkle deferred.
- `docs/research/maccy-teardown.md`: Maccy 2.8.0 from source, with file:line references. Covers capture, data model, dedup, loading and image retention, the popup and click handling, the paste flow, settings, the upstream PRs and #1577, behaviours to copy, and proposed deliberate differences.
- `docs/research/maccy-baseline.md`: single snapshot (n=1). `phys_footprint` 185 MB after the history was cleared; peak 1.6 GB before it was cleared; 2 days of uptime.
- `scripts/maccy-db-structure.sh`: read-only, structure-only database query for later use.

## Skipped or blocked

- **Maccy database:** TCC-protected container; the owner declined Full Disk Access for the terminal. Revisit in the Phase 3 loaded baseline with temporary access.
- **Maccy settings (`defaults`):** blocked for the same reason. The owner's actual values are unknown.

## Open decisions (for grill-me)

See the hand-off list in the Phase 1 summary. In short: hotkey; default action (paste vs copy) and the modifier map; paste-as-plain-text; retention (history size and/or age); which pasteboard types to store; image policy (store?, size caps, thumbnails, OCR); pins; search mode; panel position and UI direction; the ignore-app / ignore-regex feature set; import from Maccy; which DELIBERATE_DIFFERENCES to accept; numeric budgets.

## Next phase plan (after grill-me)

1. `SPEC.md` (acceptance criteria, DELIBERATE_DIFFERENCES, non-goals) and `features.json` (all `"passes": false`).
2. Verifiers before features: `ClipCore` package with `swift test`, `scripts/mem-gate.sh`, `bench/workload/`, and outside-in acceptance tests (privacy, paging, leaks, paste).
3. Empty-shell memory baseline, to calibrate the budgets.

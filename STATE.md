# STATE

_Last updated: 2026-12-01, grill-me done; SPEC.md drafted for owner review._

## Phase

- **Phase 0 (setup check): done.** Toolchain verified: Xcode 27.2, XcodeGen 2.49.0, one Apple Development identity, gh authenticated, origin = `SunnyBagal/orbit`.
- **Phase 1 (Maccy research): done**, with the database and settings parts skipped (see below).
- **Grill-me: done.** Q1–Q14 are settled; see `docs/research/grill-log.md`.
- **`SPEC.md`: drafted, awaiting owner review.** The owner still needs to confirm the test seams and the DELIBERATE_DIFFERENCES table. **No app code until the owner approves.**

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

- Review `SPEC.md`: test seams (Testing Decisions), DD-1…DD-25, and the copy-exactly list.
- Then: create the triage labels, publish the spec as an issue if wanted, and write `features.json`.

## Next phase plan (after grill-me)

1. `features.json` (all `"passes": false`), from the approved `SPEC.md`.
2. Verifiers before features: `ClipCore` package with `swift test`, `scripts/mem-gate.sh`, `bench/workload/`, and outside-in acceptance tests (privacy, paging, leaks, paste).
3. Empty-shell memory baseline, to calibrate and freeze `bench/budgets.json`.
4. Phase 6: `/design-shotgun` mockups (notch panels + drop card) before any UI code.

---
name: replacement-parity-testing
description: Use when replacing an existing tool or app — shadow/differential testing against the old one, stage checkpoints, privacy-safe diff fingerprints, a deliberate-difference list, and phased cutover.
---

# Replacement parity testing (shadow + fingerprints)

Adapted from Anthropic's Messages API migration for replacing a local tool, e.g. Maccy → a custom clipboard manager.

## 1. Scope the oracle
- List the behaviours where the old tool is the oracle: which copies get recorded, dedup, ordering, skipped types.
- List `DELIBERATE_DIFFERENCES`, where you mean to differ: memory, UI, keystrokes to paste.
- A human decides whether each diff is a bug or deliberate.

## 2. Shadow safely
- Run old and new side by side on the same live inputs, but **only for read-only behaviour** (clipboard capture). Both apps can poll the same `changeCount`.
- **Never shadow side-effecting actions** (paste, hotkeys). Exactly one tool owns them at any time.
- If you can't see the old tool's internal decisions, compare what it persisted (its DB rows vs yours) for the same time window, matched by timestamp and content hash.

## 3. Checkpoints
- For each copy event, record the outcome of every stage in both tools:
  1. types offered
  2. skip/keep decision and reason
  3. stored representation
  4. dedup decision
  5. position in the list
- The first stage that differs tells you where to look.

## 4. Privacy-safe diff records
- Record shape only: `{event_id, stage, uti, ours, theirs, len_ours, len_theirs, first_diff_byte, sha256_prefix}`.
- Never log clipboard text or image bytes. Keep the log at 0600 permissions and rotate it.

## 5. Fingerprint and triage
- Group records by `(stage, uti, ours, theirs, length-delta bucket)` and work through groups by frequency.
- After fixing the top group, re-run. Fixing one group often reveals others it was hiding.

## 6. Inner loop per fingerprint
1. Write a fixture that reproduces the fingerprint: synthetic pasteboard content with the same types and sizes.
2. If both tools agree on the fixture, the hypothesis was wrong. Try another.
3. If the diff reproduces, fix the new tool until it matches.
4. Add a regression test that fails on the old code.

## 7. Outer loop and cutover
- **Soak:** at least 7 days of normal use. Target 100% parity on oracle-scoped behaviours, excluding the listed deliberate differences.
- **Cut over in phases:**
  1. Both tools capture; the old tool owns the hotkey.
  2. The new tool owns the hotkey; the old tool keeps capturing as a fallback.
  3. Remove the old tool.
- **Rollback:** swap the hotkey back. Leave the old tool's data untouched until phase 3 has run for a week.

## Pitfalls
- 98% of tests passing ≠ parity on real input. Anthropic's Rust API passed ~98% of tests while only ~24% of real inputs matched. Require the soak.
- An agent matching outputs by hard-coding or copying data instead of implementing the behaviour: reject it at review.
- Dismissing a diff as noise because "the old tool is flaky": investigate first.

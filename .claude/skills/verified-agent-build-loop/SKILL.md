---
name: verified-agent-build-loop
description: Use when AI agents build or migrate software end to end — set up verifiers first, fast inner and slow outer loops, a human review gate, and a memory loop that turns corrections into rules.
---

# Verified agent build loop

Core principle (from Anthropic's Messages API → Rust migration): generating code is cheap; verifying it is the bottleneck. Build the verifier before the feature.

Tags: [A] = from the Anthropic article or its companion posts (Bun rewrite, long-running harness posts). [G] = general practice.

## Phase 0 — Define "correct" (human-owned) [A]
1. For each behaviour, pick the source of truth:
   - **Rule**: an invariant you can check mechanically (memory budgets, privacy rules, "every query is paged").
   - **Examples**: fixtures and acceptance tests.
   - **Oracle**: an existing system's behaviour (for migrations or replacements).
2. Write `SPEC.md` with:
   - acceptance criteria
   - `DELIBERATE_DIFFERENCES` (where you intentionally differ from the oracle)
   - non-goals
3. Write `features.json`: one entry per end-to-end behaviour, each starting with `"passes": false`.
   - Agents may change only the `passes` field.
   - Removing or rewording a feature is forbidden.
   - JSON is used because models are less likely to tamper with it than with Markdown.

## Phase 1 — Build verifiers before features
- **Inner-loop check (< 5 s)** [A]: core logic lives in a library target with a CLI or test entry point that needs no UI launch.
- **Acceptance suite outside the implementation** [A/G]: scripts that drive the built artifact from the outside. They must not import app internals or share its mocks. Tests tied to the implementation get weakened when the code changes; Anthropic's audit found more than 100 weakened assertions in ported tests.
- **Outer-loop signal** [A]: a long-running real-use run with periodic sampling (metrics CSV, parity log).
- **Diff records describe shape, never content** [A]: stage, type, lengths, first differing byte, hash.

## Phase 2 — Agent session protocol [A, harness posts]
1. Read the progress file, `git log -20` and `features.json`.
2. Run `./init.sh` and a smoke test. If anything is broken, fix it before starting new work.
3. Pick ONE failing feature. Write a test that fails first.
4. Implement it. Iterate only against the inner loop.
5. A feature counts as passing only after an end-to-end check, done the way a user would do it.
6. Commit with a descriptive message and update the progress file. Leave the tree mergeable.

## Phase 3 — Review seam [A]
Every change reaches main only through review: by a human, or by a separate adversarial reviewer agent that sees only the diff and is told to assume it is wrong [A, Bun].

Reviewer checklist:
- Does the change fix the cause, or only make the verifier pass? (Verifier gaming: agents find the cheapest way to match outputs.)
- Are any test assertions weakened, deleted or skipped? Diff the test files explicitly.
- Is this throwaway code that real requirements will delete later?
- Does it need a paragraph-long comment to justify a workaround? Then the code is wrong [A, Bun].
- For a port: did it copy the oracle's behaviour exactly, or guess? [A]

## Phase 4 — Outer loop [A]
- Run the build in real use. Compare builds with and without each fix on the same kind of workload.
- If the problem's fingerprint persists, send the work back to the inner loop with that evidence.

## Phase 5 — Memory loop [A]
- Every human correction becomes a rule in CLAUDE.md / AGENTS.md, with the reason.
- After adding a rule, have an agent search the codebase for existing violations of it.
- Turn repeated review comments into lints or CI greps.
- Every bug fix ships with a regression test that fails on the old code.

## Triage at volume [A]
- Group failures by fingerprint and handle each NEW kind once.
- Fix the most frequent group first; it may be hiding others.

## Pitfalls
- Parallel agents corrupting shared git state: ban `git stash` and `git reset`, and give each agent its own worktree [A, Bun].
- Stubbing to make code compile or tests pass: reject [A, Bun].
- Self-evaluation is lenient: use a separate, skeptical evaluator [A, harness post].
- Two languages in the hot path: measure the boundary-crossing cost first. Anthropic's partial Python→Rust split gained 8–10% CPU and was judged not worth the complexity [A].

## Done when
- Every `features.json` entry passes end to end.
- The acceptance suite is green with 0 skipped tests, and you have confirmed the tests actually ran.
- The outer-loop signal stays clean for the agreed soak period.

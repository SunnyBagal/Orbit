# Orbit

macOS clipboard manager replacing Maccy. Goals: very low idle RAM, instant panel, one-keystroke / one-click paste. Free and open source (MIT). Agents build it; the owner writes the spec, sets the budgets and reviews every change.

Current status and next steps: `STATE.md`. Decisions: `docs/adr/`. Research: `docs/research/`.

## Stack (decided in ADR-0001; don't relitigate)

Swift 6, macOS 15+, XcodeGen `project.yml` (never hand-edit `.xcodeproj`). AppKit shell (`LSUIElement` + `NSStatusItem`), non-activating `NSPanel`, view-based `NSTableView` with fixed row height. SwiftUI only for settings and preview, inside `NSHostingView`. GRDB over SQLite with paged queries; FTS5 trigram search. Image blobs stored on disk, content-addressed with CryptoKit SHA-256. ImageIO thumbnails; `NSCache` with a cost limit. Poll `changeCount`. sindresorhus/KeyboardShortcuts. Paste with a `CGEvent` ⌘V: non-sandboxed, needs Accessibility permission. Apple Development signing, fixed bundle ID `com.sunnybagal.orbit`, always run from `/Applications`. `SMAppService` for launch at login. No Rust.

## Hard rules

- **Privacy.** Never SELECT, print, copy or log clipboard content: no text, image bytes or titles, from Maccy's history or Orbit's. Only schema, counts, sizes and types. Diff and debug records describe shape, never content.
- **Public repo.** Never commit clipboard content, secrets, certificates, signing identities, emails or absolute personal paths. In docs, write `~/…` or relative paths.
- **Maccy is read-only.** Don't modify, quit or reconfigure it. Open its database read-only only: `sqlite3 "file:<path>?mode=ro"`.
- **Ask first** before installing anything or running anything that needs `sudo`.
- **Protected files.** Agents may not edit `scripts/mem-gate.sh`, `bench/workload/`, the budgets, the acceptance tests, `SPEC.md` or existing ClipCore tests without the owner's approval.
- In research docs, keep **facts** (cited by `file:line` or command output) separate from **inferences**.

## Verify

- Inner loop: `cd Packages/ClipCore && swift test` (harness self-tests must stay green; feature tests are red until built). Fixture CLI: `swift run clipcore-ingest <fixture.json> --db <dir> --json`.
- `features.json`: agents may change only `passes`, only after that entry's end-to-end check ran.
- App: `xcodegen generate`, then build Release. Signing comes from the git-ignored `Config/Signing.local.xcconfig` (see the `.example`).
- Memory/CPU gate: `scripts/mem-gate.sh --mode shell|full` (owner-protected, as are `bench/workload/` and `bench/budgets.json`).
- Fresh clone: run `./init.sh` (installs the commit-msg guard hook).
- **Guard:** commits touching protected paths (`scripts/mem-gate.sh`, `bench/`, `AcceptanceTests/`, `SPEC.md`, `ClipCoreTestSupport/`, `Tests/HarnessTests/`, the guard, CI and hooks), or editing `features.json` beyond `passes`, need `[owner-approved]`. Append-only (adding a new file is fine; modifying, deleting or renaming one is not): `bench/results/` and `Packages/ClipCore/Tests/` (outside `HarnessTests/`). CI runs the guard from the base commit, never the change's own copy. Where the marker counts:
  - **Pull request (CI):** the PR is checked as one change (its net diff, what squash merge lands) and is approved only by `[owner-approved]` in the **PR title**. Markers in commit messages don't count. Editing the title re-runs the check.
  - **Push to main (CI):** each commit by its own message. A squash commit's message carries the PR title, so keep the title as the squash commit's title.
  - **Local commit-msg hook:** each commit by its own message, so commits in an owner-approved PR carry the marker too.
  - **Agents add `[owner-approved]` (to a PR title or a commit) only when the owner explicitly approves that specific change.** CI labels every protected change `touches-protected`, approved or not.
- CI ratchet: no feature ID that passes on main may stop passing (set comparison); the harness self-tests must always pass. A skipped or cancelled test counts as not passing for every ID it names.
- **Branches and PRs:** every change, infra and bench included, goes on a branch with a PR into main. No direct pushes to main: branch protection requires a PR, the guard and ClipCore checks, and an up-to-date branch, with no bypass (admins included). Squash merge only. One `features.json` slice per PR; the PR description lists the feature IDs it flips and the test output.

## Skills

- `verified-agent-build-loop`: the overall method. Build verifiers before features; the owner defines "correct".
- `low-memory-macos-menubar-app`: the target architecture and its hard rules.
- `honest-memory-benchmarking`: how to measure and report memory and latency.
- `replacement-parity-testing`: using Maccy as the oracle, the deliberate differences, and phased cutover.
- `karpathy-guidelines`: always on.

## Agent skills

### Issue tracker

Issues live in GitHub Issues for SunnyBagal/orbit (via the `gh` CLI). See `docs/agents/issue-tracker.md`.

### Triage labels

Default vocabulary: needs-triage, needs-info, ready-for-agent, ready-for-human, wontfix. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: one `GLOSSARY.md` + `docs/adr/` at the repo root. See `docs/agents/domain.md`.

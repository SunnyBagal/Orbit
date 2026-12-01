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
- **Protected files.** Paths in `.github/CODEOWNERS` (spec, `features.json`, bench and budgets, the gate, the guard, `scripts/ci/`, `init.sh`, `.githooks/`, CI, `Package.swift`, `Package.resolved`, test support, existing ClipCore tests, acceptance tests) change only through a PR that @SunnyBagal approves.
- **Identity.** Agents work as the bot account `sinister2099`: `gh` with `GH_CONFIG_DIR=~/.config/gh-bunny`, commits authored with its GitHub noreply email, pushes with its credentials. Never use the owner's (SunnyBagal) credentials or keychain entries.
- In research docs, keep **facts** (cited by `file:line` or command output) separate from **inferences**.

## Verify

- Inner loop: `cd Packages/ClipCore && swift test` (harness self-tests must stay green; feature tests are red until built). Fixture CLI: `swift run clipcore-ingest <fixture.json> --db <dir> --json`.
- `features.json`: agents may change only `passes`, only after that entry's end-to-end check ran. Any other change is proposed in a PR for the owner's review.
- App: `xcodegen generate`, then build Release. Signing comes from the git-ignored `Config/Signing.local.xcconfig` (see the `.example`).
- Memory/CPU gate: `scripts/mem-gate.sh --mode shell|full` (owner-protected, as are `bench/workload/` and `bench/budgets.json`).
- Fresh clone: run `./init.sh` (installs the pre-commit guard hook).
- **Approval = @SunnyBagal's approving GitHub review** on the PR (CODEOWNERS + branch protection). There are no approval markers: nothing in a commit message or PR title approves anything.
- **Guard (`scripts/guard.sh`): a tripwire plus structural rules.**
  - Tripwire: CI labels a PR `touches-protected` (a commit status on main) when it touches a protected path, matched case- and Unicode-insensitively. It never fails. Not listed: `passes` flips in `features.json`, and new files under `Packages/ClipCore/Tests/` outside `HarnessTests/`.
  - Structural rules fail CI and nothing overrides them: `features.json` is valid (a `features` list, unique string IDs, boolean `passes`; checked on every run); no symlink or submodule at, under or above a protected path; no two paths that differ only in case or Unicode normalization.
  - CI runs only for PRs into main and takes the guard from main, never from the change. The local pre-commit hook warns about protected paths and blocks structural violations.
- CI ratchet: no feature ID that passes on main may stop passing (set comparison); the harness self-tests must always pass. A skipped or cancelled test counts as not passing for every ID it names.
- **Branches and PRs:** every change, infra and bench included, goes on a branch with a PR into main, opened by the bot. No direct pushes to main: branch protection requires a PR, @SunnyBagal's approving review, the guard and ClipCore checks, and an up-to-date branch, with no bypass (admins included). Squash merge only. One `features.json` slice per PR; the PR description lists the feature IDs it flips and the test output.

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

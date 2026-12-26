# Soltro

Soltro is a free, open-source (MIT) clipboard manager for macOS 15+. It lives in the menu bar, with a Dock icon you can turn off, and hangs two non-activating panels side by side under the notch (images on the left, text on the right), built in Swift 6 / AppKit with paged SQLite storage (GRDB + FTS5 trigram search) and content-addressed on-disk image blobs so history size does not grow idle RAM.

The app was called Orbit until December 2026. Its inner names still say so, because history, settings and permissions hang on them: the file `Orbit.app`, the bundle ID `com.sunnybagal.orbit`, the data folder, this repository and the code.

**Status:** v1 core (`ClipCore`), AppKit app, acceptance driver, shadow-week parity recorder, and owner verification tooling are on `main`, awaiting owner installed-app verification and phased cutover. See `STATE.md` for current status and `SPEC.md` for the approved v1 specification.

## Highlights

- **Low, flat memory:** paged keyset queries, content-addressed on-disk blobs (`0600`), 256 px serial background thumbnails, and a bounded `NSCache` emptied 60 s after panels close and on memory pressure.
- **Instant open & one-action paste:** press the hotkey (`⌃⌘V` default during shadow week, configurable) for the history panels in keyboard mode, or hover the notch for the section you opened last, at first Workspace (mouse-only, never steals keystrokes); flush 720 pt panels with an integrated in-panel search bar and a hover side preview card let you inspect and paste with Return or a single click (`⇧` plain text, `⌘` copy only).
- **Soltro Library & secure exports:** open the full-window Soltro Library (from the menu bar or Spotlight/Dock reopen) to browse clipboard history by category or source app with a 50/50 hover-to-preview stage, embedded Settings, and one-click exports that only your account can read (`0600`): `.txt` files go in a Soltro-owned private folder, and images go in your screenshot folder or one you choose.
- **Privacy by design:** concealed/transient/auto-generated pasteboard markers, ignored apps, pause/ignore-next controls, and regex rules are enforced without logging clipboard content; history is stored at `~/Library/Application Support/Orbit` (`0700`), marked `.metadata_never_index`, and excluded from Time Machine by default.
- **Deletion controls:** confirmed Delete Last Hour keeps pins and clips last copied before the hour; Clear History keeps pins, Clear All removes them, and optional Clear on Quit removes all history including pins. See the owner runbook for installed-app deletion and quit checks.

## Building and testing

Requires macOS 15+, Xcode with Swift 6, and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
# 1. Install the pre-commit guard hook
./init.sh

# 2. Configure local Apple Development signing (git-ignored)
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
# Set DEVELOPMENT_TEAM in Config/Signing.local.xcconfig

# 3. Run ClipCore tests, script unit tests, and standalone AppKit probes
(cd Packages/ClipCore && swift test)
python3 -m unittest discover -s scripts -p 'test_*.py'
scripts/run-app-probes.sh --task local-probes

# 4. Generate Orbit.xcodeproj and build Release
xcodegen generate
xcodebuild -project Orbit.xcodeproj -scheme Orbit -configuration Release build

# 5. Check the signed app's entitlements before installing it
scripts/check_entitlements.py path/to/Orbit.app
```

The AppKit runner needs cached SwiftPM repositories for GRDB.swift and KeyboardShortcuts at the pinned versions. It checks the window and sound guard before running probes. Use `scripts/run-app-probes.sh --list` to see the names without building or add `--filter DeletePaths` to the command above to run one probe. Use a distinct task name for each checkout. The runner keeps build files and logs under `~/Projects/orbit-work/builds/<task>/` and prints the evidence path for each run.

Install the signed Release `Orbit.app` into `/Applications/Orbit.app` and grant Accessibility permission in **System Settings → Privacy & Security → Accessibility** for auto-paste (without Accessibility, Soltro copies and shows a `"Copied. Press ⌘V to paste"` hint).

## Documentation

- `SPEC.md` — approved v1 specification, deliberate differences, and budgets (`B1`–`B13`)
- `STATE.md` — current build status and open verification items
- `docs/owner-runbook.md` — installed-app verification runbook (acceptance suite and budgets)
- `docs/cutover.md` — three-phase Maccy → Soltro cutover guide
- `docs/privacy.md` — what Soltro keeps, reads and sends
- `docs/first-run.md` — what a new user sees, in order
- `docs/uninstall.md` — how to remove Soltro and every trace of it
- `docs/adr/` — architecture decision records (`0001-stack.md`, `0002-open-source-distribution.md`)
- [`docs/roadmap/`](docs/roadmap/README.md) — planned, not started: GitHub + CI, Services and System tabs
- `LICENSE` — MIT
- `THIRD_PARTY_NOTICES.md` — licences of the packages and logos in the app
- `App/Resources/Assets.xcassets/CompanyLogos/README.md` — the product logos: trademarks of their owners, not covered by the MIT licence, no endorsement

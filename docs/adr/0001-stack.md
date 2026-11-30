# ADR-0001: Technology stack

- Status: Accepted
- Date: 2026-11-30
- Decider: owner (Sunny Bagal)

## Context

Orbit replaces Maccy (2.8.0). It has three goals: very low idle RAM, an instant panel, and paste in one keystroke or one click. Maccy's memory problems come from its architecture: it keeps decoded images in memory, loads the whole history at once, and stores blobs inside SQLite through SwiftData. The language is not the cause. See `docs/research/maccy-teardown.md`.

## Decision

| Choice | Reason |
|---|---|
| **Swift 6, not Rust** | Memory use comes from architecture, not language. All the system APIs Orbit needs (NSPasteboard, ImageIO, CGEvent, AppKit) are native to Swift. A second language in the hot path adds a boundary and complexity for no measured gain. |
| **macOS 15+** | One modern target. `SMAppService` and current AppKit/Observation APIs are available, with no fallbacks for older OS releases. |
| **XcodeGen `project.yml`** | The project definition is text and easy to review. Agents never hand-edit `.xcodeproj`. |
| **AppKit shell** (`LSUIElement` + `NSStatusItem`) | A menu-bar app with no Dock icon, and full control over the window and event loop. |
| **Non-activating `NSPanel`** | Opening the panel doesn't take focus from the app you're pasting into, so focus returns quickly for the paste. |
| **View-based `NSTableView` with fixed row height, not SwiftUI `List`/`LazyVStack`** | Row recycling is predictable, scrolling and memory stay steady with large lists, and a click on a row is handled synchronously, with no gesture arbitration. |
| **SwiftUI only for settings and preview** (inside `NSHostingView`) | Quick to build for screens that are off the hot path. |
| **GRDB over SQLite, not SwiftData** | Explicit SQL, paging with `LIMIT` or keysets, and control over which columns get loaded. SwiftData materialises whole object graphs, blobs included, into the main context. |
| **FTS5 trigram search** | Substring search at the database level without loading items into memory; a `LIKE` fallback handles queries under 3 characters. |
| **Blobs outside SQLite**, content-addressed by CryptoKit SHA-256 | The database stays small and fast to page. Identical images are deduplicated for free, and blob bytes are never loaded by accident with a row. |
| **ImageIO thumbnails** (`CGImageSourceCreateThumbnailAtIndex`, max pixel size set) | Images are decoded straight to thumbnail size; the full bitmap is never allocated. |
| **`NSCache` with `totalCostLimit`** (cost = w×h×4) | A hard limit on decoded pixels in memory. Emptied when the panel closes and under memory pressure. |
| **Polling `changeCount`** (about 0.5 s) | The only public way to detect clipboard changes on macOS. Types are checked before any data is read. |
| **sindresorhus/KeyboardShortcuts** | A proven, maintained global-hotkey library (Maccy uses it too) with a recorder UI. |
| **`CGEvent` ⌘V paste**: non-sandboxed, Accessibility permission | Auto-paste needs synthetic key events. Non-sandboxed avoids App Store constraints we don't need. |
| **Apple Development signing, fixed bundle ID `com.sunnybagal.orbit`, always run from `/Applications`** | The Accessibility (TCC) grant survives rebuilds. Ad-hoc signing or running from DerivedData resets it. |
| **`SMAppService.mainApp`** | The supported launch-at-login API. |

## Consequences

- More code to write by hand than with SwiftUI and SwiftData: table data source, SQL, migrations.
- No App Store distribution, because the app isn't sandboxed. Distribution is covered in ADR-0002.
- Every history query must be paged. This is enforced later with CI greps and acceptance tests.

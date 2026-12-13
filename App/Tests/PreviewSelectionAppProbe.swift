import ClipCore
import ClipCoreTestSupport
import Foundation

/// Exercise selection restoration and preview routing without opening panels or starting Orbit.
@main
@MainActor
enum PreviewSelectionAppProbe {
  private typealias Origin = OrbitApp.PreviewOrigin
  private struct Failure: Error { let reason: String }

  static func main() throws {
    let directory = try makeTemporaryStoreDirectory("preview-selection")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    let rows = HistoryPanelRows(store: store, panel: .text)
    let pins = PinHistoryProjection()

    func insert(_ index: Int) throws -> ItemID {
      let snapshot = RecordingSnapshot(changeCount: index, [(PasteboardTypes.plainText, .text("Fixture \(index)"))])
      let result = try store.ingest(snapshot, context: CaptureContext(now: Date(timeIntervalSince1970: Double(index))))
      guard case .stored(let id) = result else { throw Failure(reason: "Synthetic insert failed") }
      return id
    }

    let older = try insert(1)
    let first = try insert(2)
    let initial = try rows.reload(using: pins)
    guard initial.selectedID == first, let next = rows.itemID(at: 1), next == older else {
      throw Failure(reason: "Expected two newest-first rows")
    }
    let follow = Origin.selection
    guard follow.update(target: first, from: first, to: next, in: .text) == .show(older, .text) else {
      throw Failure(reason: "Stepping down must retarget a selection preview")
    }

    let newest = try insert(3)
    let refreshed = try rows.reload(using: pins)
    let preserved = try rows.reload(using: pins, preserving: older)
    guard refreshed.selectedID == newest, preserved.selectedID == older,
          follow.update(target: first, from: first, to: refreshed.selectedID, in: .text) == .show(newest, .text),
          follow.update(target: older, from: older, to: preserved.selectedID, in: .text) == .keep else {
      throw Failure(reason: "Refresh must follow default selection and preserve an intentional one")
    }

    let image = ItemID("synthetic-image")
    guard follow.update(target: first, from: first, to: image, in: .images) == .show(image, .images),
          follow.update(target: image, from: image, to: first, in: .text) == .show(first, .text),
          follow.update(target: first, from: first, to: nil, in: .text) == .close,
          follow.update(target: nil, from: nil, to: first, in: .text) == .keep,
          follow.update(target: older, from: first, to: newest, in: .text) == .keep else {
      throw Failure(reason: "Incorrect panel, empty selection or unrelated preview handling")
    }
    for origin in [Origin.contextMenu, .hover(.text), .hover(.images)] {
      guard origin.update(target: first, from: first, to: newest, in: .text) == .keep,
            origin.update(target: first, from: first, to: nil, in: .text) == .keep else {
        throw Failure(reason: "Selection must not take over a menu or hover preview")
      }
    }
    print("Preview selection, capture restoration, panel changes and independent previews passed.")
  }
}

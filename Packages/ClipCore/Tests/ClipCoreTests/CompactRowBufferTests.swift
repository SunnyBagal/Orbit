import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Unit tests for `CompactRowBuffer`: bounds safety, UTF-8 fidelity (including >64 KiB titles),
/// `covers` parity with `PanelDisplayWindow`, reuse/replacement, and live `ClipStore` deletes.
@Suite("CompactRowBuffer bounds, UTF-8, reuse, and deletes")
struct CompactRowBufferTests {
  private enum FixtureError: Error { case unexpectedIngest }
  private static let baseTime = 1_800_000_000.0

  private func ingest(_ store: ClipStore, _ text: String, change: Int) throws -> ItemID {
    let snap = RecordingSnapshot(changeCount: change, [(PasteboardTypes.plainText, .text(text))])
    let res = try store.ingest(
      snap,
      context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: Self.baseTime + Double(change)))
    )
    guard case .stored(let id) = res else { throw FixtureError.unexpectedIngest }
    return id
  }

  @Test("Empty buffer and out-of-bounds indices return nil safely")
  func boundsSafety() {
    let empty = CompactRowBuffer(start: 0, rows: [])
    #expect(empty.isEmpty)
    #expect(empty.count == 0)
    #expect(empty.range == 0..<0)
    #expect(empty.row(at: 0) == nil)
    #expect(empty.itemID(at: 0) == nil)
    #expect(empty.row(at: -1) == nil)

    let shifted = CompactRowBuffer(
      start: 50,
      rows: [
        CompactRowBuffer.Row(id: ItemID("id-50"), title: "row 50"),
        CompactRowBuffer.Row(id: ItemID("id-51"), title: "row 51"),
      ]
    )
    #expect(shifted.range == 50..<52)
    #expect(shifted.row(at: -5) == nil)
    #expect(shifted.row(at: 49) == nil)
    #expect(shifted.itemID(at: 49) == nil)
    #expect(shifted.row(at: 50) == CompactRowBuffer.Row(id: ItemID("id-50"), title: "row 50"))
    #expect(shifted.itemID(at: 51) == ItemID("id-51"))
    #expect(shifted.row(at: 52) == nil)
    #expect(shifted.itemID(at: 52) == nil)
  }

  @Test("UTF-8 fidelity holds across empty, multibyte, emoji, and >64 KiB titles")
  func utf8Fidelity() {
    let longTitle = String(repeating: "é🎉漢字", count: 8_000)  // > 96,000 UTF-8 bytes (> UInt16.max)
    let rows = [
      CompactRowBuffer.Row(id: ItemID("empty"), title: ""),
      CompactRowBuffer.Row(id: ItemID("ascii"), title: "plain ascii title"),
      CompactRowBuffer.Row(id: ItemID("multi"), title: "Café 東京 🚀 naïve résumé"),
      CompactRowBuffer.Row(id: ItemID("long"), title: longTitle),
    ]
    let buffer = CompactRowBuffer(start: 0, rows: rows)
    #expect(buffer.count == rows.count)
    for (idx, expected) in rows.enumerated() {
      #expect(buffer.row(at: idx) == expected)
      #expect(buffer.itemID(at: idx) == expected.id)
    }
  }

  @Test("Live ClipStore window packing, reuse across scrolled windows, covers parity, and deletes")
  func storeWindowReuseAndDeletes() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let store = try ClipStore(directory: directory)
    var ids: [ItemID] = []
    for i in 1...180 {
      ids.append(try ingest(store, "item-\(String(format: "%03d", i))", change: i))
    }

    // First window at start = 0 matches PanelDisplayWindow row-for-row.
    let w0 = try store.panelDisplayRows(.text, startingAt: 0)
    let b0 = CompactRowBuffer(from: w0)
    #expect(b0.range == w0.range)
    #expect(b0.count == w0.rows.count)
    for idx in w0.range {
      let expected = try #require(w0[idx])
      let actual = try #require(b0.row(at: idx))
      #expect(actual.id == expected.id)
      #expect(actual.title == expected.title)
      #expect(b0.itemID(at: idx) == expected.id)
    }
    #expect(b0.covers(0..<20, totalRows: 180) == w0.covers(0..<20, totalRows: 180))
    #expect(b0.covers(115..<130, totalRows: 180) == w0.covers(115..<130, totalRows: 180))

    // Scrolled window starting mid-list matches covers() and row contents.
    let w1 = try store.panelDisplayRows(.text, startingAt: 60, neighboring: w0)
    let b1 = CompactRowBuffer(from: w1)
    #expect(b1.range == w1.range)
    #expect(b1.covers(75..<95, totalRows: 180) == w1.covers(75..<95, totalRows: 180))
    #expect(b1.covers(62..<80, totalRows: 180) == w1.covers(62..<80, totalRows: 180))
    #expect(b1.covers(170..<180, totalRows: 180) == w1.covers(170..<180, totalRows: 180))
    for idx in w1.range {
      let expected = try #require(w1[idx])
      #expect(b1.row(at: idx) == CompactRowBuffer.Row(id: expected.id, title: expected.title))
    }

    // Delete newest 10 rows and reload: deleted IDs are gone, order stays newest-first.
    let deleted = Set(ids.suffix(10))
    for id in deleted { try store.delete(id) }
    let wAfter = try store.panelDisplayRows(.text, startingAt: 0)
    let bAfter = CompactRowBuffer(from: wAfter)
    #expect(bAfter.count == min(PanelDisplayWindow.capacity, 170))
    #expect(bAfter.row(at: 0)?.title == "item-170")
    for idx in bAfter.range {
      let id = try #require(bAfter.itemID(at: idx))
      #expect(!deleted.contains(id))
    }
  }
}

import ClipCoreTestSupport
import Foundation
import GRDB
import SQLite3
import Testing
@testable import ClipCore

/// A long history with few files or none: neither the Files page nor the first count of the
/// sidebar may ask every clip for its stored types. Work is counted in SQLite steps, not in time.
@Suite("Library with few files")
struct LibraryFewFilesTests {
  private final class Steps { var hundreds = 0 }

  /// SQLite steps `body` takes, to the nearest hundred.
  private func steps(_ store: ClipStore, _ body: () throws -> Void) throws -> Int {
    let steps = Steps()
    try withExtendedLifetime(steps) {
      try store.db.writeWithoutTransaction { db in
        sqlite3_progress_handler(db.sqliteConnection, 100, { context in
          Unmanaged<Steps>.fromOpaque(context!).takeUnretainedValue().hundreds += 1
          return 0
        }, Unmanaged.passUnretained(steps).toOpaque())
      }
      defer { try? store.db.writeWithoutTransaction { sqlite3_progress_handler($0.sqliteConnection, 0, nil, nil) } }
      try body()
    }
    return steps.hundreds * 100
  }

  private func add(_ store: ClipStore, _ clock: Clock, files: Set<Int>, of count: Int) throws -> [ItemID] {
    try (0..<count).map { index in
      let entry: (String, Provider) = files.contains(index)
        ? (T.fileURL, .bytes(Synthetic.fileURL("/tmp/orbit-synthetic/few-\(index).pdf")))
        : (T.plainText, .text("synthetic clip \(index)"))
      return try #require(try store.copy([entry], clock: clock).0.itemID)
    }
  }

  private func pages(_ store: ClipStore, _ filter: LibraryFilter, limit: Int) throws -> [ItemID] {
    var found: [ItemID] = [], cursor: PageCursor?
    repeat {
      let page = try store.libraryPage(filter: filter, after: cursor, limit: limit)
      found += page.items.map(\.id)
      cursor = page.next
    } while cursor != nil
    return found
  }

  @Test("The Files page and the first count take a few steps per clip")
  func work() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let count = 1_500
    let ids = try add(store, Clock(), files: [3], of: count)
    var listed: [ItemID] = [], counts: [LibraryCategory: Int] = [:]
    let page = try steps(store) { listed = try store.libraryPage(filter: LibraryFilter(scope: .category(.files))).items.map(\.id) }
    #expect(listed == [ids[3]])
    #expect(page < count * 8, "\(page) steps for the Files page over \(count) clips")
    let first = try steps(store) { counts = try store.libraryCategoryCounts() }
    #expect(counts == [.files: 1, .snippets: count - 1])
    #expect(first < count * 20, "\(first) steps for the first count over \(count) clips")
  }

  /// Above 2,000 clips a rare word is looked up in the search index, which needs no list of files.
  @Test("A rare word searched under Files doesn't read every clip's stored types")
  func search() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let count = 2_100
    let ids = try add(store, Clock(), files: [3], of: count)
    var listed: [ItemID] = []
    let search = try steps(store) {
      listed = try store.libraryPage(filter: LibraryFilter(scope: .category(.files), query: "few-3")).items.map(\.id)
    }
    #expect(listed == [ids[3]])
    #expect(search < count, "\(search) steps for a search over \(count) clips")
  }

  /// 620 is more than the store calls few, so those pages take the other way.
  @Test("Few files or many, the Files pages list the same clips in the same order", arguments: [0, 1, 7, 40, 620])
  func sameClips(files: Int) throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let count = files + 60, chosen = Set((0..<files).map { $0 * count / files })
    let ids = try add(store, Clock(), files: chosen, of: count)
    let newestFirst = chosen.sorted(by: >)
    func listed(_ query: String, _ limit: Int) throws -> [ItemID] {
      try pages(store, LibraryFilter(scope: .category(.files), query: query), limit: limit)
    }
    for limit in [1, 4, 50] where files < 100 || limit == 50 {
      #expect(try listed("", limit) == newestFirst.map { ids[$0] })
      #expect(try listed("w-", limit) == newestFirst.map { ids[$0] })
      #expect(try listed("few-3", limit) == newestFirst.filter { "\($0)".hasPrefix("3") }.map { ids[$0] })
    }
    guard let gone = newestFirst.first else { return }
    _ = try store.stageDelete([ids[gone]])
    #expect(try listed("", 50) == newestFirst.dropFirst().map { ids[$0] })
  }
}

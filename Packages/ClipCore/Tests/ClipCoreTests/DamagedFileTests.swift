@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// A clip's file that a crash, a cleaning tool or a bad backup has damaged. All content is made up.
@Suite("Damaged clip file")
struct DamagedFileTests {
  private let text = "whole " + Synthetic.text(length: 20_000, seed: 5)

  private func payload(_ store: ClipStore) throws -> URL {
    try #require(filesUnder(store.directory).first { $0.lastPathComponent.count == 64 })
  }

  @Test("the next copy of the same text repairs its file", arguments: ["cut", "empty", "longer", "same size"])
  func nextCopyRepairs(_ damage: String) throws {
    let store = try freshStore(), clock = Clock()
    let id = try #require(try store.copyText(text, clock: clock).itemID)
    let file = try payload(store), whole = try Data(contentsOf: file)
    let before = try store.libraryStorageBytes() - (try store.diskUsage().databaseBytes + store.diskUsage().walBytes)
    let damaged = switch damage {
    case "cut": whole.prefix(3)
    case "empty": Data()
    case "longer": whole + Data("more".utf8)
    default: Data(count: whole.count)
    }
    try damaged.write(to: file)
    store.blobs.forgetTotalBytes()
    _ = try store.libraryStorageBytes()

    #expect(try store.copyText(text, clock: clock) == .merged(id))
    #expect(try Data(contentsOf: file) == whole)
    #expect(try store.exportableText(for: id) == text)
    let after = try store.libraryStorageBytes() - (try store.diskUsage().databaseBytes + store.diskUsage().walBytes)
    #expect(after == before, "the running total counts the file once")
    #expect(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == whole.count)
  }

  @Test("a whole file isn't written again by the next copy")
  func wholeFileStays() throws {
    let store = try freshStore(), clock = Clock()
    _ = try store.copyText(text, clock: clock)
    let file = try payload(store)
    let before = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
    _ = try store.copyText(text, clock: clock)
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int == before)
  }

  @Test("a picture whose file was damaged gets its thumbnail after the next copy")
  func thumbnailAfterRepair() async throws {
    let store = try freshStore(), clock = Clock()
    let png = Synthetic.image(width: 900, height: 700, format: .png, seed: 3)
    let id = try #require(try store.copy([(T.png, .bytes(png))], clock: clock).0.itemID)
    #expect(await (try store.waitForThumbnail(id)) != nil)
    let file = store.blobs.payloadURL(try #require(filesUnder(store.directory).first { $0.path.contains("/blobs/") }).lastPathComponent)
    try FileManager.default.removeItem(at: store.blobs.thumbnailURL(file.lastPathComponent))
    try Data("cut".utf8).write(to: file)
    #expect(await (try store.waitForThumbnail(id)) == nil)

    _ = try store.copy([(T.png, .bytes(png))], clock: clock)
    #expect(await (try store.waitForThumbnail(id)) != nil)
  }
}

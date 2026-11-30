import ClipCore
import Foundation

/// How a recording item produces the data for one type.
public enum Provider: Sendable {
  case bytes(Data)
  case text(String)
  /// Data that doesn't exist until asked for, like a lazy provider in a real app.
  /// `delay` simulates an app that is slow to render it.
  case lazy(delay: TimeInterval, Data)
  /// The provider returns nil (some apps advertise types they can't produce).
  case unavailable

  func produce() -> Data? {
    switch self {
    case .bytes(let data): return data
    case .text(let string): return Data(string.utf8)
    case .lazy(let delay, let data):
      if delay > 0 { Thread.sleep(forTimeInterval: delay) }
      return data
    case .unavailable: return nil
    }
  }
}

/// One `data(forType:)` call, as recorded. Shape only.
public struct ReadEvent: Equatable, Sendable {
  public let type: String
  public let byteCount: Int?
  public let onMainThread: Bool
}

/// A pasteboard item whose every data read is recorded, so tests can prove
/// "decided before reading" without looking inside ClipCore.
public final class RecordingItem: PasteboardItemSnapshot, @unchecked Sendable {
  public let types: [String]
  private let providers: [String: Provider]
  private let lock = NSLock()
  private var _reads: [ReadEvent] = []

  /// `entries` keeps the declared type order, as a real pasteboard does.
  public init(_ entries: [(String, Provider)]) {
    types = entries.map(\.0)
    providers = Dictionary(entries, uniquingKeysWith: { first, _ in first })
  }

  public func data(forType type: String) -> Data? {
    let data = providers[type]?.produce()
    lock.withLock {
      _reads.append(ReadEvent(type: type, byteCount: data?.count, onMainThread: Thread.isMainThread))
    }
    return data
  }

  public var reads: [ReadEvent] { lock.withLock { _reads } }
  public var readTypes: [String] { reads.map(\.type) }
}

public final class RecordingSnapshot: PasteboardSnapshot, @unchecked Sendable {
  public let changeCount: Int
  public let recordingItems: [RecordingItem]
  public var items: [any PasteboardItemSnapshot] { recordingItems }

  public init(changeCount: Int, items: [RecordingItem]) {
    self.changeCount = changeCount
    self.recordingItems = items
  }

  public convenience init(changeCount: Int, _ entries: [(String, Provider)]) {
    self.init(changeCount: changeCount, items: [RecordingItem(entries)])
  }

  /// Every read across all items, in item order.
  public var reads: [ReadEvent] { recordingItems.flatMap(\.reads) }
  public var readTypes: [String] { reads.map(\.type) }
}

/// A fresh, empty, uniquely named store directory under the system temp dir.
public func makeTemporaryStoreDirectory(_ label: String = #function) throws -> URL {
  let safe = label.filter { $0.isLetter || $0.isNumber }
  let url = FileManager.default.temporaryDirectory
    .appendingPathComponent("clipcore-tests", isDirectory: true)
    .appendingPathComponent("\(safe)-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  return url
}

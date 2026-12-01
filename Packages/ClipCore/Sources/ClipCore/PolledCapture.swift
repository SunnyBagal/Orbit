import Foundation

/// What one poll saw: the pasteboard's `changeCount` and the context (frontmost app,
/// time) recorded at that moment.
///
/// Capture polls on the main thread and takes the snapshot later, off it. If the
/// pasteboard changed in between, this poll's frontmost app belongs to a different copy,
/// and pairing them could store a copy from an ignored app. Such a snapshot is dropped;
/// the next poll sees the newer `changeCount` and captures it with its own context.
public struct PolledCapture: Sendable, Equatable {
  public var changeCount: Int
  public var context: CaptureContext

  public init(changeCount: Int, context: CaptureContext) {
    self.changeCount = changeCount
    self.context = context
  }

  /// Whether `snapshot` is the pasteboard this poll saw.
  public func matches(_ snapshot: any PasteboardSnapshot) -> Bool {
    snapshot.changeCount == changeCount
  }
}

extension ClipStore {
  /// Ingests `snapshot` with `poll`'s context, but only if it is still the pasteboard
  /// that poll saw. Returns nil, with nothing read or stored, when it isn't.
  public func ingest(_ snapshot: any PasteboardSnapshot, polled poll: PolledCapture) throws -> IngestOutcome? {
    guard poll.matches(snapshot) else { return nil }
    return try ingest(snapshot, context: poll.context)
  }
}

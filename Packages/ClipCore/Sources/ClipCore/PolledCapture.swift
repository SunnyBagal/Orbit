import Foundation

/// What one poll saw: the pasteboard's `changeCount` and the context (frontmost app,
/// time) recorded at that moment.
///
/// Capture polls on the main thread and reads text and other kept types at once on a
/// separate queue; images are read later on the capture queue. If the
/// pasteboard changed in between, this poll's frontmost app belongs to a different copy,
/// and pairing them could store a copy from an ignored app. Such a snapshot is dropped;
/// the next poll sees the newer `changeCount` and captures it with its own context.
public struct PolledCapture: Sendable, Equatable {
  public var changeCount: Int
  public var context: CaptureContext
  /// A new text that Orbit wrote itself. Ignore Next Copy waits for a copy the person makes elsewhere.
  public var isOrbitText: Bool

  public init(changeCount: Int, context: CaptureContext, isOrbitText: Bool = false) {
    self.changeCount = changeCount
    self.context = context
    self.isOrbitText = isOrbitText
  }

  /// The settings as they apply to this copy.
  public func applying(_ settings: Settings) -> Settings {
    guard isOrbitText else { return settings }
    var settings = settings
    settings.ignoreNextCopy = false
    return settings
  }

  /// Whether `snapshot` is the pasteboard this poll saw.
  public func matches(_ snapshot: any PasteboardSnapshot) -> Bool {
    snapshot.changeCount == changeCount
  }
}

extension ClipStore {
  /// Ingests `snapshot` with `poll`'s context, but only if it is still the pasteboard
  /// that poll saw. Returns nil, with nothing read or stored, when it isn't.
  /// `completing`: the clip that this same copy became when it was read half written. It gets what
  /// was missing. If the whole copy equals an older clip, the half joins that one: `.merged` then names
  /// the older clip. An older clip that only equals the half stays as it was, and the whole copy gets a
  /// clip of its own. Nothing is stored if the clip is gone, unless `halfWasOlder`: then the clip was
  /// there before this copy, so deleting it says nothing about this copy, which gets a clip of its own.
  /// If such an older clip got a copy that turns out to be secret, it gives everything of it back.
  /// `missing`: what the last look at the same types found named and empty. If that is so again, nothing is
  /// stored and the answer is nil, with `lastMissing` the same.
  public func ingest(
    _ snapshot: any PasteboardSnapshot, polled poll: PolledCapture, completing clip: ItemID? = nil,
    halfWasOlder: Bool = false, missing: Set<NamedFormat> = []
  ) throws -> IngestOutcome? {
    guard poll.matches(snapshot) else { return nil }
    guard let clip else {
      return try ingest(snapshot, context: poll.context, skipExistingHash: false, isOrbitText: poll.isOrbitText, isPolled: true)
        ?? .skipped(.noUsableRepresentation)
    }
    let outcome = try ingest(snapshot, context: poll.context, skipExistingHash: false, completing: clip,
                             halfWasOlder: halfWasOlder, isOrbitText: poll.isOrbitText, isPolled: true, missing: missing)
    if case .skipped(let reason)? = outcome, reason.isSecret {
      withdrawHalves()
      if halfWasOlder { withdraw(from: clip, at: poll.context.now) }
    }
    return outcome
  }
}

/// One format of one pasteboard item.
public struct NamedFormat: Hashable, Sendable {
  public let item: Int
  public let type: String
}

/// Decides whether Orbit should capture the current pasteboard at launch.
///
/// Only captures when Orbit previously persisted a handled `changeCount` and the pasteboard
/// changed while Orbit was not running. Skips on first launch (nothing saved) and when the
/// count is unchanged (so Clear History, Delete, or clear-on-quit followed by a relaunch
/// never re-stores cleared content).
public enum StartupCaptureDecision {
  public static func shouldCapture(savedChangeCount: Int?, currentChangeCount: Int) -> Bool {
    guard let savedChangeCount else { return false }
    return savedChangeCount != currentChangeCount
  }
}

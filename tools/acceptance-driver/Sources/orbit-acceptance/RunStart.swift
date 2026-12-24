import DriverCore

/// How a run began. Decided once: a refused start has no session, so nothing later can go on without one.
@MainActor
enum RunStart {
  case ready(Session)
  case refused(String)

  /// Begins `session`, or undoes the beginning and keeps the reason.
  init(_ session: Session, begin: () throws -> Void) {
    do {
      try begin()
      self = .ready(session)
    } catch {
      session.outbox.clearOwnClip()
      session.stop()
      self = .refused((error as? DriverError)?.reason ?? "event guard failed")
    }
  }

  /// Why the next check doesn't run, or nil.
  var refusal: String? {
    switch self {
    case .refused(let reason): "setup: " + reason
    case .ready(let session): stopRequested ? "run interrupted before this check" : session.over
    }
  }

  var session: Session? { if case .ready(let session) = self { session } else { nil } }
}

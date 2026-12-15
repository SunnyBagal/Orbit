import Foundation
import GRDB

/// Why history couldn't be opened or written, as far as the user can act on it. This category is
/// all that logs and messages may hold: never content, titles, paths or app IDs.
public enum StorageFailure: String, Error, Equatable, Sendable, CaseIterable {
  case diskFull = "disk_full"
  case noPermission = "no_permission"
  case other

  /// Classifies SQLite, POSIX and Cocoa errors, looking through wrapped errors.
  public init(_ error: any Error) {
    if let rewrite = error as? ClearSearchRewriteFailure {
      self = rewrite.failure
      return
    }
    if let failure = error as? StorageFailure {
      self = failure
      return
    }
    if let database = error as? DatabaseError {
      self = switch database.resultCode.primaryResultCode {
      case .SQLITE_FULL: .diskFull
      case .SQLITE_PERM, .SQLITE_READONLY, .SQLITE_AUTH: .noPermission
      default: .other
      }
      return
    }
    var current: NSError? = error as NSError
    for _ in 0..<4 {
      guard let candidate = current else { break }
      if let known = Self.known(candidate) {
        self = known
        return
      }
      current = candidate.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    self = .other
  }

  private static func known(_ error: NSError) -> StorageFailure? {
    switch error.domain {
    case NSPOSIXErrorDomain:
      switch Int32(error.code) {
      case ENOSPC, EDQUOT: return .diskFull
      case EACCES, EPERM, EROFS: return .noPermission
      default: return nil
      }
    case NSCocoaErrorDomain:
      switch CocoaError.Code(rawValue: error.code) {
      case .fileWriteOutOfSpace: return .diskFull
      case .fileReadNoPermission, .fileWriteNoPermission, .fileWriteVolumeReadOnly: return .noPermission
      default: return nil
      }
    default: return nil
    }
  }

  /// Completes "Last copy wasn't saved: …".
  public var reason: String {
    switch self {
    case .diskFull: "disk full"
    case .noPermission: "no permission"
    case .other: "unexpected error"
    }
  }
}

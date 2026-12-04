import Foundation
import ObjectiveC

/// One built acceptance check: its ID, the hardware it needs, and the code that runs it
/// against a harness the driver provides.
///
/// `Harness` is the protocol the check's slice defines (for example `Slice1Harness`). The
/// driver passes itself; if it doesn't implement that protocol, the check fails and says so.
public struct Check: Sendable {
  public let id: String
  public let requirements: Set<Requirement>
  private let body: @MainActor @Sendable (AnyObject) throws -> CheckResult

  public init<Harness>(_ id: String, requirements: Set<Requirement> = [], harness: Harness.Type,
                       run: @escaping @MainActor @Sendable (Harness) throws -> CheckResult) {
    self.id = id
    self.requirements = requirements
    body = { driver in
      guard let harness = driver as? Harness else {
        return CheckResult(id: id, status: .fail, reason: "the driver does not provide \(Harness.self)")
      }
      return try run(harness)
    }
  }

  /// Runs the check. A result filed under another ID is a check bug and fails.
  @MainActor
  public func run(on driver: AnyObject) throws -> CheckResult {
    let result = try body(driver)
    guard result.id == id else {
      return CheckResult(id: id, status: .fail, reason: "the check reported under another ID")
    }
    return result
  }
}

/// A slice's checks. Each slice adds one `final` subclass of `CheckSlice` (directly, not of
/// another slice) in a file of its own; `Registry` finds it at run time. Nothing else lists
/// the slices, so adding one never edits an existing file.
open class CheckSlice: NSObject {
  open class var checks: [Check] { [] }
}

public enum Registry {
  /// Every direct subclass of `CheckSlice` in this module's image, by class name. All slices
  /// live in this module, so its image holds every one of them.
  public static func slices() -> [CheckSlice.Type] {
    let base = ObjectIdentifier(CheckSlice.self)
    var found: [CheckSlice.Type] = []
    // The default image is the caller's: this module.
    for candidate in objc_enumerateClasses(subclassing: CheckSlice.self) {
      guard let superclass = class_getSuperclass(candidate), ObjectIdentifier(superclass) == base,
            let slice = candidate as? CheckSlice.Type else { continue }
      found.append(slice)
    }
    return found.sorted { NSStringFromClass($0) < NSStringFromClass($1) }
  }

  public struct Resolved: Sendable {
    /// The one check for each ID that has exactly one.
    public var checks: [String: Check] = [:]
    /// IDs claimed by more than one check. They fail rather than run either.
    public var conflicts: Set<String> = []
    /// Check IDs that aren't in `Catalog`. They never run.
    public var unknown: Set<String> = []
  }

  public static func resolve(_ checks: [Check]) -> Resolved {
    var resolved = Resolved()
    for check in checks {
      if !Catalog.contains(check.id) {
        resolved.unknown.insert(check.id)
      } else if resolved.conflicts.contains(check.id) {
        continue
      } else if resolved.checks[check.id] != nil {
        resolved.checks[check.id] = nil
        resolved.conflicts.insert(check.id)
      } else {
        resolved.checks[check.id] = check
      }
    }
    return resolved
  }

  /// Every check of every linked slice.
  public static func resolveLinked() -> Resolved { resolve(slices().flatMap { $0.checks }) }
}

public enum Planner {
  /// Why the ID must report `skipped` before anything runs, or nil when its check should run.
  /// A skipped ID never becomes `pass`.
  public static func skipReason(for id: String, check: Check?, profile: HardwareProfile,
                                selected: Set<String>?) -> String? {
    if let selected, !selected.contains(id) { return "not selected in this run (--only)" }
    guard let check else { return "not built in this driver yet" }
    let missing = check.requirements.filter { !profile.offers($0) }.map(\.rawValue).sorted()
    if !missing.isEmpty { return "this Mac lacks: " + missing.joined(separator: ", ") }
    return nil
  }
}

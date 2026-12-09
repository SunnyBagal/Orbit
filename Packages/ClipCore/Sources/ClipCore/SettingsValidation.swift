import Foundation

/// Pure validation and normalization helpers for Orbit Settings
/// (SPEC user story 4: app ignore-list picker; SPEC panels & interaction:
/// global hotkey must include ⌘ or ⌃).
public enum SettingsValidation {
  /// Message shown in Settings when a recorded shortcut omits both ⌘ and ⌃.
  public static let hotkeyModifierNotice = "Shortcut must include ⌘ or ⌃."

  /// True when a global hotkey includes Command (⌘) or Control (⌃).
  public static func hasRequiredHotkeyModifier(command: Bool, control: Bool) -> Bool {
    command || control
  }

  /// Appends trimmed, non-empty bundle identifiers that are not already present,
  /// preserving existing order.
  public static func mergeIgnoredApps(existing: [String], adding: [String]) -> [String] {
    var result = existing
    var seen = Set(existing)
    for raw in adding {
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
      result.append(trimmed)
    }
    return result
  }
}

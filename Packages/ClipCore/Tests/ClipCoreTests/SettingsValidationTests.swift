import ClipCore
import Testing

@Suite("Settings validation")
struct SettingsValidationTests {
  @Test("Global hotkey requires Command or Control modifier")
  func hotkeyModifierRule() {
    #expect(SettingsValidation.hasRequiredHotkeyModifier(command: true, control: false))
    #expect(SettingsValidation.hasRequiredHotkeyModifier(command: false, control: true))
    #expect(SettingsValidation.hasRequiredHotkeyModifier(command: true, control: true))
    #expect(!SettingsValidation.hasRequiredHotkeyModifier(command: false, control: false))
  }

  @Test("Ignored app picker merges bundle identifiers without blanks or duplicates")
  func mergeIgnoredAppsDeduplicatesAndPreservesOrder() {
    let existing = ["com.apple.Passwords", "com.apple.keychainaccess"]
    let added = [
      "  com.agilebits.onepassword7  ",
      "com.apple.Passwords",
      "",
      "   ",
      "com.agilebits.onepassword7",
      "com.bitwarden.desktop",
    ]
    let merged = SettingsValidation.mergeIgnoredApps(existing: existing, adding: added)
    #expect(merged == [
      "com.apple.Passwords",
      "com.apple.keychainaccess",
      "com.agilebits.onepassword7",
      "com.bitwarden.desktop",
    ])
  }
}

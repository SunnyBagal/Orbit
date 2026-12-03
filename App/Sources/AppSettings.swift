import ClipCore
import Foundation
import KeyboardShortcuts
import Observation
import ServiceManagement

@MainActor
@Observable
final class AppSettings {
  struct Values: Codable, Equatable {
    var plainTextDefault = false
    var historyLimit = 1_000
    var diskBudgetMB = 1_000
    var expireAfterDays: Int?
    var ignoredApps = Settings().ignoredApps
    var ignoreAllAppsExceptListed = false
    var ignoredTypes = Settings().ignoredTypes
    var regexRules: [String] = []
    var clearOnQuit = false
    var excludeFromBackup = true
    var launchAtLogin = false
    var hoverDwellMilliseconds = 200

    var normalized: Self {
      var value = self
      value.historyLimit = min(max(historyLimit, 100), 100_000)
      value.diskBudgetMB = min(max(diskBudgetMB, 1), Int.max / 1_000_000)
      value.expireAfterDays = expireAfterDays.map { max(1, $0) }
      value.hoverDwellMilliseconds = min(max(hoverDwellMilliseconds, 50), 2_000)
      return value
    }

    // Only copy fields owned by Settings. Pause and Ignore Next Copy are capture controls.
    func apply(to settings: inout Settings) {
      settings.historyLimit = historyLimit
      settings.diskBudgetBytes = diskBudgetMB * 1_000_000
      settings.ageLimit = expireAfterDays.map { Double($0) * 86_400 }
      settings.ignoredApps = ignoredApps
      settings.ignoreAllAppsExceptListed = ignoreAllAppsExceptListed
      settings.ignoredTypes = ignoredTypes
      settings.regexRules = regexRules
      settings.excludeFromBackup = excludeFromBackup
    }

    var storeSettings: Settings {
      var settings = Settings()
      apply(to: &settings)
      return settings
    }

    var dwell: TimeInterval { Double(hoverDwellMilliseconds) / 1_000 }
  }

  private static let valuesKey = "OrbitSettings"
  private let defaults: UserDefaults
  private let hoverPreferences: HoverPreferences
  let shortcutName: KeyboardShortcuts.Name
  private var stored: Values
  @ObservationIgnored private weak var store: ClipStore?
  @ObservationIgnored private weak var hover: HoverInteraction?
  @ObservationIgnored var onHoverPreferenceChange: (() -> Void)?
  private(set) var regexStatuses: [String: RegexRuleStatus] = [:]
  private(set) var storageNotice: String?
  private(set) var loginNotice: String?

  var values: Values {
    get { stored }
    set {
      let previous = stored
      stored = newValue.normalized
      guard stored != previous else { return }
      if stored.storeSettings != previous.storeSettings { updateStore() }
      if stored.dwell != previous.dwell { hover?.updateDwell(stored.dwell) }
      persist()
    }
  }

  var hoverOnNotchedDisplay: Bool {
    didSet {
      guard hoverOnNotchedDisplay != oldValue else { return }
      hoverPreferences.setEnabled(hoverOnNotchedDisplay, hasNotch: true)
      onHoverPreferenceChange?()
    }
  }

  var hoverOnUnnotchedDisplay: Bool {
    didSet {
      guard hoverOnUnnotchedDisplay != oldValue else { return }
      hoverPreferences.setEnabled(hoverOnUnnotchedDisplay, hasNotch: false)
      onHoverPreferenceChange?()
    }
  }

  var shortcut: KeyboardShortcuts.Shortcut? {
    get { KeyboardShortcuts.getShortcut(for: shortcutName) }
    set { KeyboardShortcuts.setShortcut(newValue, for: shortcutName) }
  }

  var initialStoreSettings: Settings { stored.storeSettings }

  init(defaults: UserDefaults = .standard, shortcutName: KeyboardShortcuts.Name = Hotkey.name) {
    self.defaults = defaults
    self.shortcutName = shortcutName
    let hoverPreferences = HoverPreferences(defaults: defaults)
    self.hoverPreferences = hoverPreferences
    hoverOnNotchedDisplay = hoverPreferences.isEnabled(hasNotch: true)
    hoverOnUnnotchedDisplay = hoverPreferences.isEnabled(hasNotch: false)
    let decoded = defaults.data(forKey: Self.valuesKey).flatMap {
      try? PropertyListDecoder().decode(Values.self, from: $0)
    }
    stored = (decoded ?? Values()).normalized
  }

  func connect(store: ClipStore, hover: HoverInteraction) {
    self.store = store
    self.hover = hover
    hover.updateDwell(stored.dwell)
    updateStore()
  }

  func hoverEnabled(hasNotch: Bool) -> Bool {
    hasNotch ? hoverOnNotchedDisplay : hoverOnUnnotchedDisplay
  }

  func toggleHover(hasNotch: Bool) {
    if hasNotch { hoverOnNotchedDisplay.toggle() }
    else { hoverOnUnnotchedDisplay.toggle() }
  }

  func refreshRuleStatuses() {
    guard let store, let statuses = try? store.regexRuleStatus(), statuses != regexStatuses else { return }
    regexStatuses = statuses
  }

  func restoreLoginPreference() {
    if stored.launchAtLogin { setLaunchAtLogin(true) }
  }

  func setLaunchAtLogin(_ enabled: Bool) {
    let service = SMAppService.mainApp
    let status = service.status
    guard status != .notFound else {
      loginNotice = "macOS couldn’t find Orbit’s login item."
      return
    }
    do {
      switch status {
      case .notRegistered where enabled:
        try service.register()
      case .enabled, .requiresApproval:
        if !enabled { try service.unregister() }
      default:
        break
      }
      values.launchAtLogin = enabled
      refreshLoginNotice()
    } catch {
      loginNotice = enabled ? "Orbit couldn’t enable launching at login." : "Orbit couldn’t turn off launching at login."
    }
  }

  func refreshLoginNotice() {
    if stored.launchAtLogin && SMAppService.mainApp.status == .requiresApproval {
      loginNotice = "Allow Orbit in System Settings under General → Login Items."
    } else {
      loginNotice = nil
    }
  }

  private func updateStore() {
    guard let store else { return }
    do {
      try store.update(settings: stored.apply)
      storageNotice = nil
    } catch {
      // Preserve the effective backup policy and still apply the other preferences.
      stored.excludeFromBackup = store.settings.excludeFromBackup
      try? store.update(settings: stored.apply)
      storageNotice = "Orbit couldn’t change the Time Machine setting for clipboard history."
    }
    refreshRuleStatuses()
  }

  private func persist() {
    guard let data = try? PropertyListEncoder().encode(stored) else { return }
    defaults.set(data, forKey: Self.valuesKey)
  }
}

import ClipCore
import Foundation

/// Keeps the bench lease alive for as long as the app can access the store.
struct BenchStore {
  let lease: BenchStoreLease

  var directory: URL { lease.directory }

  var settings: Settings {
    var settings = Settings()
    // Keep the scale fixture intact when the normal launch retention pass runs.
    settings.historyLimit = max(settings.historyLimit, lease.seededItemCount)
    return settings
  }

  static func configuration(defaults: UserDefaults = .standard) throws -> BenchStore? {
    try BenchStoreLease.forApp(
      benchHooks: defaults.bool(forKey: "OrbitBenchHooks"),
      directoryOverride: defaults.string(forKey: "OrbitStoreDirectory")
    ).map(BenchStore.init)
  }
}

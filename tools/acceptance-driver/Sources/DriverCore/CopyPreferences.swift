import CoreFoundation

/// The only code of the driver that reads or writes an app's saved settings, and it knows one app: the test copy.
/// Nothing here takes an app's ID, so no caller can name another.
public struct CopyPreferences {
  private static var app: CFString { TestCopy.bundleID as CFString }

  // macOS's own calls. A test puts its own in their place.
  var copy: (_ key: CFString, _ app: CFString) -> CFPropertyList? = CFPreferencesCopyAppValue
  var set: (_ key: CFString, _ value: CFPropertyList?, _ app: CFString) -> Void = CFPreferencesSetAppValue
  var synchronize: (_ app: CFString) -> Bool = CFPreferencesAppSynchronize

  /// What the copy saved under `key`, read fresh.
  func value(_ key: String) -> CFPropertyList? {
    _ = synchronize(Self.app)
    return copy(key as CFString, Self.app)
  }

  /// Saves each value for the copy; nil removes the key.
  func save(_ values: [(key: String, value: CFPropertyList?)]) {
    for (key, value) in values { set(key as CFString, value, Self.app) }
    _ = synchronize(Self.app)
  }
}

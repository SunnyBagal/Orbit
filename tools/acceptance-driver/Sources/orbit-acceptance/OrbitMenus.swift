import AcceptanceChecks
import DriverCore
import AppKit
import ApplicationServices

/// The only place the driver reads a label or a control's value, and only from Orbit's own
/// UI: its context menu, its status menu and its Settings window. Each label is compared at
/// once with Orbit's fixed labels (`MenuTitles`, `StatusMenuTitles`, `SettingsLabels`) and
/// dropped. A value is read only from a control already mapped to a setting A025 drives, and
/// only as a bool or a number. Row titles, tile labels and list entries are never read.
@MainActor
enum OrbitMenus {
  /// A menu item's, tab's or control's label: its title, else a text field's placeholder,
  /// else its description. Callers map it at once.
  private static func label(_ element: AXUIElement) -> String? {
    if let text: String = axAttribute(element, kAXTitleAttribute), !text.isEmpty { return text }
    if let placeholder: String = axAttribute(element, "AXPlaceholderValue"), !placeholder.isEmpty { return placeholder }
    return axAttribute(element, kAXDescriptionAttribute)
  }

  private static func role(_ element: AXUIElement) -> String? { axAttribute(element, kAXRoleAttribute) }
  private static func children(_ element: AXUIElement) -> [AXUIElement] { axAttribute(element, kAXChildrenAttribute) ?? [] }

  static func frame(_ element: AXUIElement) -> CGRect? {
    guard let positionValue: AXValue = axAttribute(element, kAXPositionAttribute),
          let sizeValue: AXValue = axAttribute(element, kAXSizeAttribute) else { return nil }
    var position = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(positionValue, .cgPoint, &position), AXValueGetValue(sizeValue, .cgSize, &size) else { return nil }
    return CGRect(origin: position, size: size)
  }

  // MARK: Context menu (slice 2)

  static func openMenu(_ pid: pid_t) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    return children(app).first { role($0) == kAXMenuRole as String }
  }

  /// The menu's entries in order, each with its element (separators are skipped).
  static func entries(_ menu: AXUIElement) -> [(entry: MenuEntry, element: AXUIElement)] {
    children(menu).compactMap { item in
      guard role(item) == kAXMenuItemRole as String, let title = label(item), !title.isEmpty else { return nil }
      return (MenuTitles.entry(title), item)
    }
  }

  static func press(_ element: AXUIElement) -> Bool {
    guard (try? Input.permit()) != nil else { return false }
    return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
  }

  static func cancel(_ menu: AXUIElement) {
    guard (try? Input.permit()) != nil else { return }
    _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
  }

  // MARK: Status menu (slice 3)

  /// Orbit's status item in the menu bar's extras.
  static func statusItem(_ pid: pid_t) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    guard let extras: AXUIElement = axAttribute(app, "AXExtrasMenuBar") else { return nil }
    return children(extras).first { role($0) == kAXMenuBarItemRole as String }
  }

  /// The status item's open menu, if any.
  static func statusMenu(_ pid: pid_t, item: AXUIElement) -> AXUIElement? {
    children(item).first { role($0) == kAXMenuRole as String } ?? openMenu(pid)
  }

  static func statusEntries(_ menu: AXUIElement) -> [(entry: StatusMenuEntry, element: AXUIElement)] {
    children(menu).compactMap { item in
      guard role(item) == kAXMenuItemRole as String, let title = label(item), !title.isEmpty else { return nil }
      return (StatusMenuTitles.entry(title), item)
    }
  }

  static func submenu(of item: AXUIElement) -> AXUIElement? { children(item).first { role($0) == kAXMenuRole as String } }

  /// A check mark on the item (`AXMenuItemMarkChar` is a glyph, not text from anywhere else).
  static func isChecked(_ item: AXUIElement) -> Bool {
    let mark: String? = axAttribute(item, kAXMenuItemMarkCharAttribute)
    return !(mark ?? "").isEmpty
  }

  // MARK: Settings window (slice 3)

  private static func walk(_ root: AXUIElement, visit: (AXUIElement, String) -> Bool) {
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    while let (element, depth) = stack.popLast(), visited < 3_000 {
      visited += 1
      guard let role = role(element) else { continue }
      if !visit(element, role) { return }
      if depth < 20 { stack.append(contentsOf: children(element).map { ($0, depth + 1) }) }
    }
  }

  /// Orbit's Settings window: a standard window holding a tab group.
  static func settingsWindow(_ pid: pid_t) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    let windows: [AXUIElement] = axAttribute(app, kAXWindowsAttribute) ?? []
    return windows.first { window in
      guard (axAttribute(window, kAXSubroleAttribute) as String?) == kAXStandardWindowSubrole as String else { return false }
      var found = false
      walk(window) { _, role in
        found = role == kAXTabGroupRole as String
        return !found
      }
      return found
    }
  }

  static func selectTab(_ tab: SettingsLabels.Tab, in window: AXUIElement) -> Bool {
    var target: AXUIElement?
    walk(window) { element, role in
      guard role == kAXRadioButtonRole as String, SettingsLabels.tab(label(element)) == tab else { return true }
      target = element
      return false
    }
    guard let target else { return false }
    return press(target)
  }

  /// The toggle or text field for `setting`, found by its fixed label.
  static func control(_ setting: PersistedSetting, in window: AXUIElement) -> AXUIElement? {
    let wantedRole = SettingsLabels.isToggle(setting) ? kAXCheckBoxRole as String : kAXTextFieldRole as String
    var found: AXUIElement?
    walk(window) { element, role in
      guard role == wantedRole, SettingsLabels.control(label(element)) == setting else { return true }
      found = element
      return false
    }
    return found
  }

  /// The value of a control `control(_:in:)` returned, never of anything else.
  private static func mappedValue(_ control: AXUIElement) -> CFTypeRef? { axAttribute(control, kAXValueAttribute) }

  static func boolValue(_ toggle: AXUIElement) -> Bool? { (mappedValue(toggle) as? NSNumber)?.boolValue }

  /// A number field's value (A025 reads only the hover dwell field).
  static func intValue(_ field: AXUIElement) -> Int? {
    guard let text = mappedValue(field) as? String else { return nil }
    return Int(text.filter(\.isNumber))
  }

  /// Gives the field keyboard focus and reports whether it has it.
  static func focus(_ field: AXUIElement) -> Bool {
    guard (try? Input.permit()) != nil else { return false }
    _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    return (axAttribute(field, kAXFocusedAttribute) as Bool?) == true
  }

  static func close(_ window: AXUIElement) -> Bool {
    guard let button: AXUIElement = axAttribute(window, kAXCloseButtonAttribute) else { return false }
    return press(button)
  }
}

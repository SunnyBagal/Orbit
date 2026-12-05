import AcceptanceChecks
import DriverCore
import AppKit
import ApplicationServices

/// Orbit's open context menu. This is the only place the driver reads a title: a menu item's,
/// compared at once with Orbit's fixed labels (`MenuTitles.entry`) and dropped. Only items of
/// a menu owned by Orbit's process are read; row titles and tile labels never are.
@MainActor
enum OrbitMenus {
  static func openMenu(_ pid: pid_t) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    let children: [AXUIElement] = axAttribute(app, kAXChildrenAttribute) ?? []
    return children.first { (axAttribute($0, kAXRoleAttribute) as String?) == kAXMenuRole as String }
  }

  /// The menu's entries in order, each with its element (separators are skipped).
  static func entries(_ menu: AXUIElement) -> [(entry: MenuEntry, element: AXUIElement)] {
    let items: [AXUIElement] = axAttribute(menu, kAXChildrenAttribute) ?? []
    return items.compactMap { item in
      guard (axAttribute(item, kAXRoleAttribute) as String?) == kAXMenuItemRole as String else { return nil }
      let title: String? = axAttribute(item, kAXTitleAttribute)
      guard let title, !title.isEmpty else { return nil }
      return (MenuTitles.entry(title), item)
    }
  }

  static func press(_ element: AXUIElement) -> Bool {
    AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
  }

  static func cancel(_ menu: AXUIElement) {
    _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
  }
}

import AppKit

// EMPTY SHELL for the Phase 3 memory/CPU baseline (SPEC.md, "Budgets and measurement
// method"). It contains only what every later build will also contain: a status item,
// the transparent hover window over the notch, and the two empty panels. No database,
// no capture, no hotkey, no features. Budgets B1–B13 are measured relative to this.

@main
@MainActor
final class ShellApp: NSObject, NSApplicationDelegate {
  static func main() {
    let app = NSApplication.shared
    let delegate = ShellApp()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
  }

  private var statusItem: NSStatusItem?
  private var hoverWindow: NSPanel?
  private var panels: [NSPanel] = []

  func applicationDidFinishLaunching(_ notification: Notification) {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(systemSymbolName: "circle.dotted", accessibilityDescription: "Orbit")
    let menu = NSMenu()
    menu.addItem(withTitle: "Quit Orbit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    item.menu = menu
    statusItem = item

    guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main else { return }
    let geometry = NotchGeometry(screen: screen)
    hoverWindow = makeHoverWindow(frame: geometry.notchRect)
    panels = [
      makePanel(frame: geometry.leftPanelRect, color: NSColor(srgbRed: 0.85, green: 0.20, blue: 0.18, alpha: 1)),
      makePanel(frame: geometry.rightPanelRect, color: NSColor(srgbRed: 0.35, green: 0.62, blue: 0.95, alpha: 1)),
    ]

    // Bench hook, registered only when launched with `-OrbitBenchHooks YES`:
    // a distributed notification toggles the panels so the workload can drive
    // open/close from outside without Accessibility.
    if UserDefaults.standard.bool(forKey: "OrbitBenchHooks") {
      DistributedNotificationCenter.default().addObserver(
        self, selector: #selector(benchToggle), name: Notification.Name("com.sunnybagal.orbit.bench.toggle"), object: nil)
    }
  }

  @objc private func benchToggle() {
    let visible = panels.first?.isVisible ?? false
    for panel in panels {
      if visible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
    }
  }

  private func makeHoverWindow(frame: NSRect) -> NSPanel {
    let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.level = .statusBar
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    let view = TrackingView(frame: NSRect(origin: .zero, size: frame.size))
    window.contentView = view
    window.orderFrontRegardless()
    return window
  }

  private func makePanel(frame: NSRect, color: NSColor) -> NSPanel {
    let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    panel.hidesOnDeactivate = false
    let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
    content.wantsLayer = true
    content.layer?.backgroundColor = color.cgColor
    content.layer?.cornerRadius = 20
    content.layer?.cornerCurve = .continuous
    panel.contentView = content
    return panel
  }
}

/// The notch rect and the two panel frames hanging either side of it.
/// Screens without a notch use a notch-sized area at the top centre.
struct NotchGeometry {
  let notchRect: NSRect
  let leftPanelRect: NSRect
  let rightPanelRect: NSRect

  @MainActor
  init(screen: NSScreen, panelSize: NSSize = NSSize(width: 440, height: 360)) {
    let frame = screen.frame
    let menuBarHeight = max(screen.safeAreaInsets.top, frame.maxY - screen.visibleFrame.maxY)
    let notchWidth: CGFloat
    if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
      notchWidth = right.minX - left.maxX
    } else {
      notchWidth = 200
    }
    notchRect = NSRect(x: frame.midX - notchWidth / 2, y: frame.maxY - menuBarHeight, width: notchWidth, height: menuBarHeight)
    let top = frame.maxY - menuBarHeight
    leftPanelRect = NSRect(x: notchRect.minX - panelSize.width, y: top - panelSize.height, width: panelSize.width, height: panelSize.height)
    rightPanelRect = NSRect(x: notchRect.maxX, y: top - panelSize.height, width: panelSize.width, height: panelSize.height)
  }
}

/// Holds the hover tracking area the real app will use (NSTrackingArea, not a global monitor).
/// In the shell it does nothing on enter/exit.
final class TrackingView: NSView {
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
  }
}

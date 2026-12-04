import AcceptanceChecks
import CoreGraphics

/// Reads Orbit's state from its on-screen windows (window-server frames only, no content).
///
/// Orbit's windows: the two history panels (~440×360), the search pill hanging between them
/// (30 pt tall: a 30 pt magnifier in hover mode, a wider "Type to search" field in keyboard
/// mode), a notch-sized hover window per hover screen (spanning the gap too while hover panels
/// are open), and the preview (~420×320).
public enum OrbitWindows {
  public static let pillHeight: CGFloat = 30
  public static let hoverPillMaxWidth: CGFloat = 60

  /// The search pill: a short status-level window horizontally between the panels, below
  /// their top edge (hover windows start at the top of the screen).
  public static func pill(in windows: [WindowInfo], statusLayer: Int, panels: PanelFrames) -> WindowInfo? {
    windows.first {
      $0.layer == statusLayer && abs($0.bounds.height - pillHeight) <= 4 && $0.bounds.minY >= panels.images.minY - 1
        && $0.bounds.midX > panels.images.maxX && $0.bounds.midX < panels.text.minX
    }
  }

  public static func panels(in windows: [WindowInfo], statusLayer: Int) -> PanelsObservation {
    guard let frames = PanelFrames.find(in: windows, statusLayer: statusLayer) else {
      return PanelsObservation(state: .closed)
    }
    let state: PanelState
    if let pill = pill(in: windows, statusLayer: statusLayer, panels: frames) {
      state = pill.bounds.width < hoverPillMaxWidth ? .hover : .keyboard
    } else {
      state = .openUnknownMode
    }
    return PanelsObservation(state: state, images: frames.images, text: frames.text)
  }

  public static func previewOpen(in windows: [WindowInfo]) -> Bool {
    windows.contains { abs($0.bounds.width - 420) <= 4 && abs($0.bounds.height - 320) <= 4 }
  }

  /// Windows that appeared since `before` (window numbers) and aren't panels, the pill or
  /// the preview: a hint, an alert or a prompt.
  public static func appeared(_ windows: [WindowInfo], since before: Set<Int>, statusLayer: Int) -> [WindowInfo] {
    windows.filter { window in
      guard !before.contains(window.number) else { return false }
      let panelSized = window.layer == statusLayer && window.bounds.width >= 300 && window.bounds.height >= 200
      let preview = abs(window.bounds.width - 420) <= 4 && abs(window.bounds.height - 320) <= 4
      return !panelSized && !preview && window.bounds.width > 1 && window.bounds.height > 1
    }
  }
}

/// Context menu titles → entries. The title is compared with Orbit's fixed menu labels and
/// dropped; an unknown title becomes `.other`, so menu text never leaves this function.
public enum MenuTitles {
  public static func entry(_ title: String?) -> MenuEntry {
    switch title {
    case "Paste": .paste
    case "Paste as Plain Text", "Paste as plain text": .pastePlainText
    case "Pin": .pin
    case "Unpin": .unpin
    case "Preview": .preview
    case "Delete": .delete
    default: .other
    }
  }
}

/// Orbit's saved settings that slice 2 reads: the "Open on hover" choices and the dwell.
public enum OrbitPreferences {
  public static let domain = "com.sunnybagal.orbit"

  public static func openOnHoverKey(notchScreens: Bool) -> String {
    notchScreens ? "OrbitOpenOnHoverNotched" : "OrbitOpenOnHoverUnnotched"
  }

  public static let settingsKey = "OrbitSettings"

  /// The dwell from Orbit's encoded settings, keeping that one number only.
  public static func dwellMs(fromSettings settings: [String: Any]?) -> Int? {
    settings?["hoverDwellMilliseconds"] as? Int
  }
}

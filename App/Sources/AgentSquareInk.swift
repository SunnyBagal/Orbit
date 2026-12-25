import AppKit
import ClipCore

/// The colours of the loading square, from the upper left to the lower right: those of the chosen Panel Background,
/// light enough to read on a dark card.
enum AgentSquareInk {
  /// `saved` is what the Panel Background menu keeps. Nothing saved is Classic Dusk, as there.
  static func colours(_ saved: String?) -> [NSColor] {
    guard let saved else { return colours(.dusk) }
    if let study = StudyBackground(rawValue: saved) { return colours(study) }
    return colours(PanelBackgroundStyle(rawValue: saved) ?? .defaultStyle)
  }
  private static func colours(_ study: StudyBackground) -> [NSColor] {
    switch study {
    case .dusk: [.study(0xF0809F), .study(0xA594DC), .study(0x6FA9F5)]
    case .slate: [.study(0xB4C6E6), .study(0x7E9BD3)]
    case .crimson: [.study(0x6E86FF), .study(0xA877F2), .study(0xFF5F7A)]
    case .graphite: [.study(0xDCC6B2), .study(0xFFA94F)]
    case .aurora: [.study(0x2FD0DC), .study(0xFFD9A3), .study(0xFF6178)]
    }
  }
  private static func colours(_ plain: PanelBackgroundStyle) -> [NSColor] {
    switch plain {
    case .slate: [.study(0xFFFFFF), .study(0xB4B2BC)]
    case .orbit: [.study(0xEDEBE8), .study(0xA9A6A2)]
    case .aurora: [.study(0xF2F2F5), .study(0xB9B9C2)]
    case .redBlue: [.study(0xB3C7FF), .study(0x6F91F2)]
    }
  }
}

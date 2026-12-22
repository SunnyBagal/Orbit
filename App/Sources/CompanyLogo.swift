import AppKit

/// A supported agent's or app's own logo. The raw value is the name Orbit shows for it, and only
/// that exact name or bundle ID finds it, never part of a title. See CompanyLogos/README.md.
enum CompanyLogo: String, CaseIterable {
  case aider = "Aider", amp = "Amp", antigravity = "Antigravity", ardia = "Ardia", brave = "Brave"
  case claude = "Claude", claudeCode = "Claude Code", codex = "Codex", copilot = "Copilot", cursor = "Cursor"
  case gemini = "Gemini", goose = "Goose", grok = "Grok", herdr = "Herdr", opencode = "OpenCode"
  case rex = "Rex", t3Code = "T3 Code"

  static func named(_ name: String) -> Self? {
    name == "GitHub Copilot" ? .copilot : Self(rawValue: name)
  }

  /// Bundle IDs read from the apps themselves. An app's name proves nothing, so it isn't asked.
  static func app(_ bundle: String) -> Self? {
    switch bundle {
    case "com.ardia.browser": .ardia
    case "com.brave.Browser": .brave
    case "com.anthropic.claudefordesktop": .claude
    case "com.todesktop.230313mzl4w4u92": .cursor
    case "dev.herdr.app": .herdr
    default: nil
    }
  }

  /// `light` is the surface's appearance, not the ink's.
  func asset(light: Bool) -> String {
    let base = "Brand-" + rawValue.lowercased().replacingOccurrences(of: " ", with: "-")
    switch self {
    case .codex, .copilot, .cursor, .grok, .opencode: return base + (light ? "-light" : "-dark")
    default: return base
    }
  }

  /// Whole and in proportion, centred in `rect`. False if the artwork is missing, with nothing drawn.
  @MainActor @discardableResult
  func draw(in rect: NSRect, light: Bool) -> Bool {
    guard let image = NSImage(named: asset(light: light)), image.size.width > 0, image.size.height > 0 else { return false }
    let scale = min(rect.width / image.size.width, rect.height / image.size.height)
    let w = image.size.width * scale, h = image.size.height * scale
    let fit = NSRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
    if self == .herdr, !light {
      // Herdr's mark is black and would vanish on dark, so it gets a white tile behind it.
      NSColor.white.setFill()
      NSBezierPath(roundedRect: fit, xRadius: w * 0.2, yRadius: h * 0.2).fill()
    }
    image.draw(in: fit, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
               hints: [.interpolation: NSImageInterpolation.high.rawValue])
    return true
  }
}

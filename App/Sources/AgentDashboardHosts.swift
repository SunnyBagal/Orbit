import AppKit

/// Look up each host once per page. Retain only the small raster, never the
/// multi-resolution application icon returned by IconServices.
@MainActor
final class AgentDashboardHosts {
  private let icons = NSCache<NSString, NSImage>()
  private var requested: Set<String> = []
  var changed: (() -> Void)?

  init() { icons.totalCostLimit = 100 * 32 * 32 * 4 }

  func request(_ bundle: String) {
    guard !bundle.isEmpty, requested.insert(bundle).inserted else { return }
    Task { [weak self] in
      let image = await Task.detached(priority: .utility) {
        autoreleasepool { Self.raster(bundle) }
      }.value
      guard let self, let image else { return }
      let icon = NSImage(cgImage: image, size: NSSize(width: 16, height: 16))
      icons.setObject(icon, forKey: bundle as NSString, cost: image.bytesPerRow * image.height)
      changed?()
    }
  }

  nonisolated private static func raster(_ bundle: String) -> CGImage? {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return nil }
    var rect = NSRect(x: 0, y: 0, width: 32, height: 32)
    guard let source = NSWorkspace.shared.icon(forFile: url.path).cgImage(forProposedRect: &rect, context: nil, hints: nil),
          let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.interpolationQuality = .high
    context.draw(source, in: CGRect(x: 0, y: 0, width: 32, height: 32))
    return context.makeImage()
  }

  func draw(_ bundle: String, fallback: StudyIcon, in rect: NSRect) {
    if let icon = icons.object(forKey: bundle as NSString) {
      icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    } else { fallback.draw(in: rect, color: NotchInk.quiet) }
  }
}

/// The empty Agents page, in the same words wherever it appears. Only terminals are promised:
/// an agent built into an editor may not be visible to Orbit.
struct AgentEmptyText {
  let title: String
  let lines: [String]
  var hint: String { lines.joined(separator: " ") }

  @MainActor init(_ hub: OrbitWorkspace) {
    if hub.showsRunningAgents {
      title = "No agents running"
      lines = ["Agents like Claude and Codex show up here", "when you start one in a terminal."]
    } else {
      title = "Running agents are hidden"
      lines = ["Turn on Show running agents automatically", "in General settings."]
    }
  }
}

/// What a detected session may say, in the same words on the compact list and the full page.
struct AgentRowText {
  let title: String
  let source: String
  let state: String
  /// What the button that shows it says. Nil when Orbit can't bring it forward.
  let open: String?

  @MainActor init?(_ s: WatchSession, hub: OrbitWorkspace) {
    guard let found = hub.detected[s.id] else { return nil }
    title = found.project?.value ?? found.provider
    source = found.project == nil ? s.app : found.provider + " · " + s.app
    state = found.word
    open = hub.openTitle(s.id)
  }
}

extension AgentSession.State {
  /// On the notch's black: green runs, orange needs you, and a finished turn is quiet.
  @MainActor var ink: NSColor {
    switch self {
    case .running, .working: NotchInk.mint
    case .waiting: NotchInk.orange
    case .yourTurn, .ended: NotchInk.quiet
    }
  }
}

extension WatchSession {
  /// A completed turn is still a live process. Never infer success from exit.
  @MainActor func dashboardStatus(_ details: AgentDetails?) -> String {
    if state == .attention { return "Waiting for you" }
    if state == .ended { return "Ended" }
    if state == .running {
      if signalUnavailable == true { return "Unavailable" }
      return details?.action == "Turn finished" ? "Turn finished" : "Running"
    }
    return shown
  }
}

extension String {
  /// A drawn "~12:30" as VoiceOver should say it.
  var spokenTime: String { hasPrefix("~") ? "about " + dropFirst() : self }
}

import AppKit

/// Look up each host once per page. Retain only the small raster, never the
/// multi-resolution application icon returned by IconServices.
@MainActor
final class AgentDashboardHosts {
  private let icons = NSCache<NSString, NSImage>()
  private var requested: Set<String> = []
  private var unreadable: Set<String> = []
  private let read: @Sendable (String) -> CGImage?
  var changed: (() -> Void)?

  init(read: @escaping @Sendable (String) -> CGImage? = AgentDashboardHosts.raster) {
    self.read = read
    icons.totalCostLimit = 100 * 32 * 32 * 4
  }

  func request(_ bundle: String) {
    guard !bundle.isEmpty, requested.insert(bundle).inserted else { return }
    Task { [weak self, read] in
      let image = await Task.detached(priority: .utility) {
        autoreleasepool { read(bundle) }
      }.value
      guard let self else { return }
      guard let image else {
        unreadable.insert(bundle)
        changed?()
        return
      }
      let icon = NSImage(cgImage: image, size: NSSize(width: 16, height: 16))
      icons.setObject(icon, forKey: bundle as NSString, cost: image.bytesPerRow * image.height)
      changed?()
    }
  }

  nonisolated static func raster(_ bundle: String) -> CGImage? {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return nil }
    var rect = NSRect(x: 0, y: 0, width: 32, height: 32)
    guard let source = NSWorkspace.shared.icon(forFile: url.path).cgImage(forProposedRect: &rect, context: nil, hints: nil),
          let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.interpolationQuality = .high
    context.draw(source, in: CGRect(x: 0, y: 0, width: 32, height: 32))
    return context.makeImage()
  }

  func icon(_ bundle: String) -> NSImage? { icons.object(forKey: bundle as NSString) }

  /// The app's real icon. Its logo only once that turned out unreadable, so one never flashes before the other.
  func draw(_ bundle: String, light: Bool = false, fallback: StudyIcon, in rect: NSRect) {
    if let icon = icons.object(forKey: bundle as NSString) {
      icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    } else if !unreadable.contains(bundle) || CompanyLogo.app(bundle)?.draw(in: rect, light: light) != true {
      fallback.draw(in: rect, color: NotchInk.quiet)
    }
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
  /// What it does now, or nil when the state says it all.
  let line: String?
  let words: AgentWords
  /// What the button that shows it says. Nil when Orbit can't bring it forward.
  let open: String?

  @MainActor init?(_ s: WatchSession, hub: OrbitWorkspace) {
    guard let found = hub.detected[s.id], let words = AgentWords(s.id, hub: hub) else { return nil }
    self.words = words
    title = words.title
    source = title == found.provider ? s.app : found.provider + " · " + s.app
    state = words.state
    line = words.news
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

import AppKit
import ClipCore

/// The notch list loads only identifiers and titles. This looks up, for rows on screen, the app a
/// clip came from and whether it is a file, off the main thread and for a bounded number of clips.
@MainActor
final class ClipOrigins {
  final class Origin {
    let app: String?
    let category: LibraryCategory
    fileprivate let reading: Int
    init(app: String?, category: LibraryCategory, reading: Int) {
      self.app = app; self.category = category; self.reading = reading
    }
  }
  typealias Read = @Sendable (ItemID) -> ItemSummary?
  private let read: Read
  private let known: NSCache<NSString, Origin> = {
    let cache = NSCache<NSString, Origin>()
    cache.countLimit = 240
    return cache
  }()
  private var names: [String: String] = [:]
  private var wanted: [ItemID] = []
  private var job: Task<Void, Never>?
  private var reading = 0
  var onResolve: (([ItemID]) -> Void)?

  /// Only probes pass `read`, to hold one open.
  init(store: ClipStore, read: Read? = nil) { self.read = read ?? { try? store.summary($0) } }

  /// The same clip can be copied again from another app. What is known stays on show until each
  /// row that asks has been read again.
  func recheck() { reading += 1 }

  func origin(_ id: ItemID) -> Origin? {
    let hit = known.object(forKey: id.rawValue as NSString)
    if let hit, hit.reading == reading { return hit }
    if !wanted.contains(id) { wanted.append(id) }
    guard job == nil else { return hit }
    job = Task { [weak self] in
      // One read for all the rows a layout pass asks about.
      await Task.yield()
      guard let self, !Task.isCancelled else { return }
      let ids = wanted, read = self.read, reading = self.reading
      wanted = []
      let found = await Task.detached(priority: .userInitiated) {
        ids.compactMap { id in read(id).map { (id, $0.sourceApp, LibraryCategory.classify($0)) } }
      }.value
      guard !Task.isCancelled else { return }
      for (id, bundle, category) in found {
        known.setObject(Origin(app: bundle.map(name), category: category, reading: reading), forKey: id.rawValue as NSString)
      }
      job = nil
      onResolve?(found.map(\.0))
      if let next = wanted.first { _ = origin(next) }
    }
    return hit
  }

  private func name(_ bundle: String) -> String {
    if let name = names[bundle] { return name }
    let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
    let name = url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
      ?? bundle.split(separator: ".").last.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? bundle
    names[bundle] = name
    return name
  }

  func clear() {
    job?.cancel()
    job = nil
    wanted = []
    known.removeAllObjects()
  }
}

/// A list row's small tile: the clip's kind in its own colour on the notch's dark gray.
final class NotchBadge: NSView {
  var category: LibraryCategory? { didSet { if category != oldValue { needsDisplay = true } } }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override var isFlipped: Bool { true }
  static func look(_ category: LibraryCategory) -> (StudyIcon, NSColor) {
    switch category {
    case .links: (.link, .study(0x78BDFF))
    case .code: (.code, .study(0x62DFB1))
    case .files: (.paper, .study(0xC2A9FF))
    case .images: (.image, .study(0xFFAB76))
    default: (.text, .study(0xFCCA68))
    }
  }
  static func draw(_ category: LibraryCategory, in rect: NSRect) {
    NSColor.study(0x25252A).setFill()
    NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
    let (icon, tint) = look(category)
    icon.draw(in: CGRect(x: rect.midX - 7.5, y: rect.midY - 7.5, width: 15, height: 15), color: tint)
  }
  override func draw(_ dirtyRect: NSRect) { if let category { Self.draw(category, in: bounds) } }
}

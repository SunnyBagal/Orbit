import AppKit
import ClipCore
import ImageIO
import QuartzCore

/// Explicit opt-in visual fixture. It never opens the ordinary store, polls the
/// clipboard, registers a hotkey, or requests Accessibility/Screen Recording.
@MainActor
enum PanelBackgroundPreview {
  static var requested: Bool {
    UserDefaults.standard.bool(forKey: "OrbitBenchHooks")
      && UserDefaults.standard.bool(forKey: "OrbitPanelBackgroundPreview")
  }
  static func makeStore() throws -> BenchStore {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-panel-preview-\(UUID())")
    let lease = try BenchStoreLease.seed(at: folder)
    try lease.markReady(itemCount: 0)
    return BenchStore(lease: lease)
  }
  nonisolated static func seed(_ store: ClipStore) throws {
    let notes = ["Design notes — synthetic preview", "A quiet workspace for ideas", "Review the panel backgrounds",
                 "Collected references for Friday", "The seam shares one continuous field", "Keep the important things close",
                 "Four moods, one Orbit", "A small detail worth saving", "Readability comes first", "An idea for tomorrow",
                 "Keep the light under the notch", "All content in this preview is synthetic"]
    for (index, text) in notes.enumerated() {
      let result = try store.ingest(PreviewSnapshot(count: index, type: PasteboardTypes.plainText, data: Data(text.utf8)),
                                    context: CaptureContext(now: Date(timeIntervalSince1970: Double(index))))
      if index < 2, case .stored(let id) = result { try store.pin(id) }
    }
    for index in 0..<9 {
      let width = 384, height = 256
      let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      let a = CGColor(srgbRed: CGFloat(index % 3) * 0.20 + 0.12, green: 0.24 + CGFloat(index) * 0.045,
                      blue: 0.65 - CGFloat(index) * 0.04, alpha: 1)
      let b = CGColor(srgbRed: 0.8, green: 0.48, blue: 0.35 + CGFloat(index % 3) * 0.15, alpha: 1)
      let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [a, b] as CFArray,
                                locations: [0, 1])!
      context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
      context.setFillColor(CGColor(gray: 1, alpha: 0.18))
      context.fillEllipse(in: CGRect(x: 80 + index * 9, y: 40, width: 180, height: 180))
      let data = NSMutableData()
      let destination = CGImageDestinationCreateWithData(data, PasteboardTypes.png as CFString, 1, nil)!
      CGImageDestinationAddImage(destination, context.makeImage()!, nil)
      guard CGImageDestinationFinalize(destination) else { throw PreviewError.encoding }
      let result = try store.ingest(PreviewSnapshot(count: 100 + index, type: PasteboardTypes.png, data: data as Data),
                                    context: CaptureContext(now: Date(timeIntervalSince1970: Double(100 + index))))
      if index == 0, case .stored(let id) = result { try store.pin(id) }
    }
  }

  /// Builds hidden windows solely as AppKit backing hosts. Never orders a window,
  /// activates the app, installs a status item, or reads the desktop.
  static func render(store: ClipStore, style: PanelBackgroundStyle, to url: URL) async throws {
    let leftRect = NSRect(x: 0, y: 0, width: 440, height: 720)
    let rightRect = NSRect(x: 440, y: 0, width: 440, height: 720)
    let union = leftRect.union(rightRect)
    let left = OrbitPanel.make(frame: leftRect, background: style, union: union, edge: .left)
    let right = OrbitPanel.make(frame: rightRect, background: style, union: union, edge: .right)
    let grid = ImageGridController(store: store)
    grid.scrollView.frame = left.contentView!.bounds
    left.contentView!.addSubview(grid.scrollView)
    let list = TextListController(store: store)
    let layout = TextPanelLayout(bounds: right.contentView!.bounds)
    list.scrollView.frame = layout.list
    right.contentView!.addSubview(list.scrollView)
    let search = SearchBar(frame: layout.searchBar)
    right.contentView!.addSubview(search)
    grid.reload(); list.reload()
    left.contentView!.layoutSubtreeIfNeeded(); right.contentView!.layoutSubtreeIfNeeded()
    grid.panelDidAppear()
    for _ in 0..<10 {
      left.displayIfNeeded(); right.displayIfNeeded()
      try await Task.sleep(for: .milliseconds(100))
    }
    for row in 0..<list.table.numberOfRows {
      guard let view = list.table.rowView(atRow: row, makeIfNecessary: true),
            view.layer?.sublayers?.contains(where: { $0.name == "row-contrast-scrim" }) == true else {
        throw PreviewError.missingScrim
      }
    }
    guard !left.isVisible && !right.isVisible else { throw PreviewError.visibleWindow }
    try save(windows: [left, right], to: url)
    grid.panelDidClose(); list.releaseWindow()
  }

  /// Capture only the synthetic view trees, never the desktop or other apps.
  /// Full-size bitmaps exist only while writing this explicit screenshot artifact.
  static func save(windows: [NSWindow], to url: URL) throws {
    guard let first = windows.first else { throw PreviewError.encoding }
    let union = windows.reduce(first.frame) { $0.union($1.frame) }
    let scale = first.backingScaleFactor
    let context = CGContext(data: nil, width: Int(union.width * scale), height: Int(union.height * scale),
                            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(gray: 0.035, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: union.width * scale, height: union.height * scale))
    context.scaleBy(x: scale, y: scale)
    for panel in windows {
      panel.displayIfNeeded()
      guard let view = panel.contentView else { throw PreviewError.encoding }
      view.layoutSubtreeIfNeeded()
      view.displayIfNeeded()
      context.saveGState()
      context.translateBy(x: panel.frame.minX - union.minX, y: panel.frame.minY - union.minY)
      if let layer = view.layer {
        layer.render(in: context)
      } else {
        // The preview's transparent host contains a layer-backed card offset by the gap.
        for child in view.subviews {
          child.layoutSubtreeIfNeeded()
          child.displayIfNeeded()
          if let layer = child.layer {
            context.saveGState()
            context.translateBy(x: child.frame.minX, y: child.frame.minY)
            layer.render(in: context)
            context.restoreGState()
          }
        }
      }
      context.restoreGState()
    }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, PasteboardTypes.png as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { throw PreviewError.encoding }
  }
  enum PreviewError: Error { case encoding, visibleWindow, missingScrim }
}

private final class PreviewSnapshot: PasteboardSnapshot {
  let changeCount: Int
  let items: [any PasteboardItemSnapshot]
  init(count: Int, type: String, data: Data) {
    changeCount = count
    items = [PreviewItem(type: type, bytes: data)]
  }
}
private final class PreviewItem: PasteboardItemSnapshot {
  let type: String
  let bytes: Data
  var types: [String] { [type] }
  init(type: String, bytes: Data) { self.type = type; self.bytes = bytes }
  func data(forType type: String) -> Data? { type == self.type ? bytes : nil }
}

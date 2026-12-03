import AppKit
import ClipCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PreviewPopover {
  enum Contents: Sendable {
    case image(CGImage)
    case text(String)
    case unavailable
  }

  private final class PreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
  }

  private let panel = PreviewPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: true)
  private let store: ClipStore
  private var target: ItemID?
  private var loadTask: Task<Void, Never>?
  private let contentSize = NSSize(width: 420, height: 320)
  var isOpen: Bool { target != nil }
  var hostedController: NSViewController? { panel.contentViewController }

  init(store: ClipStore) {
    self.store = store
    panel.title = "Preview"
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hidesOnDeactivate = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle]
  }

  func toggle(_ id: ItemID, anchoredTo view: NSView) {
    let wasShowing = target == id
    close()
    guard !wasShowing, let window = view.window, window.isVisible else { return }
    target = id
    let controller = NSHostingController(rootView: PreviewView(contents: nil))
    panel.contentViewController = controller
    let anchor = window.convertToScreen(view.convert(view.bounds, to: nil))
    panel.setFrame(NSRect(x: anchor.midX - contentSize.width / 2,
                          y: anchor.minY - contentSize.height - 8,
                          width: contentSize.width, height: contentSize.height), display: true)
    window.addChildWindow(panel, ordered: .above)
    panel.orderFrontRegardless()
    let scale = window.backingScaleFactor
    let pixels = NSSize(width: contentSize.width * scale, height: contentSize.height * scale)
    let store = self.store
    loadTask = Task.detached(priority: .userInitiated) { [weak self, weak controller] in
      guard !Task.isCancelled else { return }
      let contents = Self.load(store: store, id: id, pixels: pixels)
      guard !Task.isCancelled else { return }
      await MainActor.run {
        guard self?.target == id, let controller else { return }
        controller.rootView = PreviewView(contents: contents)
      }
    }
  }

  func close() {
    target = nil
    loadTask?.cancel()
    loadTask = nil
    panel.parent?.removeChildWindow(panel)
    panel.orderOut(nil)
    panel.contentViewController = nil
    panel.contentView = nil
  }

  nonisolated static func load(store: ClipStore, id: ItemID, pixels: NSSize) -> Contents {
    autoreleasepool {
      guard let summary = try? store.summary(id), let representations = try? store.representations(id),
            !Task.isCancelled else { return .unavailable }
      if summary.panel == .images {
        guard let original = representations.first(where: { UTType($0.type)?.conforms(to: .image) == true }),
              let image = downsample(original.data, to: pixels) else { return .unavailable }
        return .image(image)
      }
      let limit = 64 * 1024
      if let plain = representations.first(where: { $0.type == PasteboardTypes.plainText }) {
        let text = String(decoding: plain.data.prefix(limit), as: UTF8.self)
        return .text(plain.data.count > limit ? text + "\n…" : text)
      }
      return .text(summary.title)
    }
  }

  private nonisolated static func downsample(_ data: Data, to pixels: NSSize) -> CGImage? {
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, uncached) else { return nil }
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, uncached) as? [CFString: Any]
    var maxSize = max(pixels.width, pixels.height)
    if let width = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
       let height = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, width > 0, height > 0 {
      let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
      let oriented = (5...8).contains(orientation) ? NSSize(width: height, height: width)
        : NSSize(width: width, height: height)
      maxSize = min(1, pixels.width / oriented.width, pixels.height / oriented.height)
        * max(oriented.width, oriented.height)
    }
    let options = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxSize)),
    ] as CFDictionary
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
  }
}

private struct PreviewView: View {
  let contents: PreviewPopover.Contents?

  var body: some View {
    Group {
      switch contents {
      case .none: ProgressView().accessibilityLabel("Loading preview")
      case .unavailable: Text("Preview unavailable")
      case .image(let image):
        Image(decorative: image, scale: 1).resizable().scaledToFit().accessibilityLabel("Image preview")
      case .text(let text):
        ScrollView {
          Text(text).frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(nsColor: .windowBackgroundColor))
    .clipShape(RoundedRectangle(cornerRadius: 12))
  }
}

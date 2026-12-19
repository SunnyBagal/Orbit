import AppKit
import ClipCore
import CoreText
import UniformTypeIdentifiers

/// What a clip would look like in Finder once saved: text as a white page with that text on it,
/// a link or a file as its type's own icon. Drawn at row size, off the main thread, from the
/// summary the list already holds, so it reads nothing more from the store.
enum DocumentIcon {
  /// 40 pt at 2x, the row's leading column.
  static let side = 80
  private static let pageSize = CGSize(width: 62, height: 80)

  static func make(for item: ItemSummary) -> CGImage? {
    autoreleasepool {
      switch LibraryCategory.classify(item) {
      case .links: systemIcon(for: UTType("com.apple.web-internet-location") ?? .url)
      case .files: systemIcon(for: fileType(named: item.title))
      case .code: page(item.title, monospaced: true)
      case .notes, .snippets, .images: page(item.title, monospaced: false)
      }
    }
  }

  /// A files clip's title is its file names, comma-separated; the first one decides the icon.
  static func fileType(named title: String) -> UTType {
    let first = title.components(separatedBy: ", ").first ?? title
    let ext = (first as NSString).pathExtension
    // The summary doesn't say whether a name without an extension is a folder; most are.
    guard !ext.isEmpty else { return .folder }
    return UTType(filenameExtension: ext) ?? .data
  }

  private static func systemIcon(for type: UTType) -> CGImage? {
    var rect = NSRect(x: 0, y: 0, width: side, height: side)
    guard let source = NSWorkspace.shared.icon(for: type).cgImage(forProposedRect: &rect, context: nil, hints: nil),
          let context = bitmap(CGSize(width: side, height: side)) else { return nil }
    context.interpolationQuality = .high
    context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
    return context.makeImage()
  }

  private static func page(_ text: String, monospaced: Bool) -> CGImage? {
    guard let context = bitmap(pageSize) else { return nil }
    let sheet = CGRect(origin: .zero, size: pageSize).insetBy(dx: 1, dy: 1)
    let outline = CGPath(roundedRect: sheet, cornerWidth: 6, cornerHeight: 6, transform: nil)
    context.addPath(outline)
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fillPath()

    let size: CGFloat = 5
    let font = monospaced ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size)
    let words = NSAttributedString(string: text, attributes: [
      .font: font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.12, alpha: 1),
    ])
    context.saveGState()
    context.addPath(outline)
    context.clip()
    let body = CGPath(rect: sheet.insetBy(dx: 6, dy: 7), transform: nil)
    let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(words), CFRange(), body, nil)
    CTFrameDraw(frame, context)
    context.restoreGState()

    // Keeps the page's edge on a white list.
    context.addPath(outline)
    context.setStrokeColor(CGColor(gray: 0, alpha: 0.18))
    context.setLineWidth(1)
    context.strokePath()
    return context.makeImage()
  }

  private static func bitmap(_ size: CGSize) -> CGContext? {
    CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  }
}

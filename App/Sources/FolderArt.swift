import Accelerate
import AppKit
import ClipCore

/// What one print inside a folder shows.
struct FolderPrint: Sendable {
  let id: ItemID
  let title: String
  let category: LibraryCategory
  var isImage: Bool { category == .images }
}

/// The study's folder: a tabbed back, up to three prints, and a translucent front with the logo on
/// it. Every part is a layer in a 184 × 116 space, so hover moves layers and redraws nothing.
final class FolderArt: NSView {
  static let size = CGSize(width: 184, height: 116)
  var zoom: CGFloat = 1 { didSet { if zoom != oldValue { needsLayout = true } } }

  private let stage = CALayer()
  private let ground = CALayer()
  private let back = CAGradientLayer()
  private let tab = CAShapeLayer()
  private let front = CALayer()
  private let glass = CALayer()
  private let sheen = CAGradientLayer()
  private let tintWash = CAGradientLayer()
  private var prints: [(shadow: CALayer, paper: CALayer, pose: Pose)] = []
  private var glassImages: (rest: CGImage?, raised: CGImage?)
  private var tint = NSColor.systemBlue
  private(set) var raised = false

  struct Pose { let x, y, degrees: CGFloat }
  /// Resting places around the folder's centre. The last print always stands highest.
  static func poses(_ count: Int) -> [Pose] {
    switch count {
    case 0: []
    case 1: [Pose(x: 0, y: -34, degrees: -4)]
    case 2: [Pose(x: -31, y: -25, degrees: -12), Pose(x: 32, y: -34, degrees: 11)]
    default: [Pose(x: -31, y: -25, degrees: -12), Pose(x: 32, y: -26, degrees: 11), Pose(x: 0, y: -34, degrees: -4)]
    }
  }

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = false
    setAccessibilityElement(false)
    stage.anchorPoint = .zero
    stage.bounds = CGRect(origin: .zero, size: Self.size)
    layer?.addSublayer(stage)
    for part in [ground, back, tab] as [CALayer] { stage.addSublayer(part) }
    stage.addSublayer(front)
    front.zPosition = 10
    // The front squashes toward its lower edge.
    front.anchorPoint = CGPoint(x: 0.5, y: 1)
    front.bounds = CGRect(x: 0, y: 0, width: 184, height: 84)
    front.position = CGPoint(x: 92, y: 116)
    buildFront()
  }
  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    stage.position = .zero
    stage.transform = CATransform3DMakeScale(zoom, zoom, 1)
    let scale = window?.backingScaleFactor ?? 2
    for part in stage.sublayers ?? [] { part.contentsScale = scale }
    CATransaction.commit()
  }

  private static func shape(_ rect: CGRect, _ tl: CGFloat, _ tr: CGFloat, _ br: CGFloat, _ bl: CGFloat) -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
    p.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.maxY), radius: tr)
    p.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY), radius: br)
    p.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.minY), radius: bl)
    p.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY), tangent2End: CGPoint(x: rect.maxX, y: rect.minY), radius: tl)
    p.closeSubpath()
    return p
  }

  /// CSS gradient line for `degrees`, in a y-down unit square.
  private static func line(_ degrees: CGFloat, _ size: CGSize) -> (CGPoint, CGPoint) {
    let a = degrees * .pi / 180, half = (abs(size.width * sin(a)) + abs(size.height * cos(a))) / 2
    let dx = sin(a) * half / size.width, dy = -cos(a) * half / size.height
    return (CGPoint(x: 0.5 - dx, y: 0.5 - dy), CGPoint(x: 0.5 + dx, y: 0.5 + dy))
  }

  private func buildFront() {
    let box = CGRect(x: 0, y: 0, width: 184, height: 84), outline = Self.shape(box, 10, 10, 15, 15)
    front.shadowPath = outline
    front.shadowColor = NSColor.study(0x131938).cgColor
    front.shadowOpacity = 0.10
    front.shadowRadius = 3
    front.shadowOffset = CGSize(width: 0, height: 3)
    let body = CALayer()
    body.frame = box
    let mask = CAShapeLayer()
    mask.path = outline
    body.mask = mask
    glass.frame = box
    glass.contentsGravity = .resize
    glass.magnificationFilter = .linear
    sheen.frame = box
    sheen.colors = [NSColor.white.withAlphaComponent(0.333).cgColor, NSColor.white.withAlphaComponent(0).cgColor]
    (sheen.startPoint, sheen.endPoint) = Self.line(100, box.size)
    tintWash.frame = box
    (tintWash.startPoint, tintWash.endPoint) = Self.line(175, box.size)
    for part in [glass, sheen, tintWash] as [CALayer] { body.addSublayer(part) }
    // Inset highlight along the top edge, a soft shade along the bottom, and the fine rule.
    let light = CAShapeLayer()
    light.path = Self.shape(box.insetBy(dx: 0.75, dy: 0.75), 10, 10, 15, 15)
    light.fillColor = nil
    light.strokeColor = NSColor.white.withAlphaComponent(0.69).cgColor
    light.lineWidth = 1.5
    let fade = CAGradientLayer()
    fade.frame = box
    fade.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0.1).cgColor, NSColor.clear.cgColor]
    fade.locations = [0, 0.1, 0.5]
    light.mask = fade
    body.addSublayer(light)
    let shade = CALayer()
    shade.frame = CGRect(x: 0, y: 82, width: 184, height: 2)
    shade.backgroundColor = NSColor.study(0x1E1745, 0x16).cgColor
    body.addSublayer(shade)
    let rule = CALayer()
    rule.frame = CGRect(x: 11, y: 5, width: 162, height: 1)
    rule.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
    body.addSublayer(rule)
    let mark = CAShapeLayer()
    mark.path = StudyIcon.home.path
    mark.frame = CGRect(x: 80, y: 33.5, width: 24, height: 24)
    mark.fillColor = nil
    mark.strokeColor = NSColor.white.withAlphaComponent(0.67).cgColor
    mark.lineWidth = 1.85
    mark.lineCap = .round
    mark.lineJoin = .round
    mark.shadowColor = NSColor.study(0x141933).cgColor
    mark.shadowOpacity = 0.13
    mark.shadowRadius = 0.5
    mark.shadowOffset = CGSize(width: 0, height: 1)
    body.addSublayer(mark)
    front.addSublayer(body)
  }

  func setTint(_ color: NSColor) {
    tint = color
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let pale = color.mixed(0.25, with: .white)
    ground.frame = CGRect(x: 7, y: 101, width: 170, height: 20)
    ground.shadowPath = CGPath(rect: CGRect(x: 0, y: 0, width: 170, height: 20), transform: nil)
    ground.shadowColor = color.cgColor
    ground.shadowOpacity = 0.36
    ground.shadowRadius = 10
    ground.shadowOffset = .zero
    let box = CGRect(x: 0, y: 0, width: 178, height: 106), outline = Self.shape(box, 9, 12, 15, 15)
    back.frame = CGRect(x: 3, y: 10, width: 178, height: 106)
    back.colors = [pale.cgColor, color.cgColor, color.mixed(0.18, with: .black).cgColor]
    back.locations = [0, 0.56, 1]
    (back.startPoint, back.endPoint) = Self.line(145, box.size)
    let mask = CAShapeLayer()
    mask.path = outline
    back.mask = mask
    let flap = CGMutablePath()
    flap.move(to: CGPoint(x: 3, y: 18.5))
    flap.addLine(to: CGPoint(x: 3, y: 11))
    flap.addArc(tangent1End: CGPoint(x: 3, y: 0), tangent2End: CGPoint(x: 14, y: 0), radius: 11)
    flap.addLine(to: CGPoint(x: 62, y: 0))
    flap.addQuadCurve(to: CGPoint(x: 69, y: 2.8), control: CGPoint(x: 66.5, y: 0))
    flap.addLine(to: CGPoint(x: 80, y: 11))
    flap.addLine(to: CGPoint(x: 80, y: 14))
    flap.closeSubpath()
    tab.path = flap
    tab.fillColor = pale.cgColor
    tintWash.colors = [color.mixed(0.44, with: .study(0xFFFFFF, 0x42)).cgColor,
                       color.mixed(0.12, with: .study(0xFFFFFF, 0xAD)).cgColor, color.cgColor]
    tintWash.locations = [0, 0.72, 1]
  }

  /// `faces` are finished 208 × 166 px pictures, back to front.
  func setPrints(_ faces: [CGImage]) {
    for print in prints { print.shadow.removeFromSuperlayer() }
    prints = []
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (face, pose) in zip(faces, Self.poses(faces.count)) {
      let shadow = CALayer(), paper = CALayer(), size = CGRect(x: 0, y: 0, width: 104, height: 83)
      shadow.bounds = size
      shadow.position = CGPoint(x: 92, y: 58)
      shadow.shadowPath = CGPath(roundedRect: size, cornerWidth: 8, cornerHeight: 8, transform: nil)
      shadow.shadowColor = NSColor.study(0x19264A).cgColor
      shadow.shadowOpacity = 0.25
      shadow.shadowRadius = 3.5
      shadow.shadowOffset = CGSize(width: 0, height: 2)
      paper.frame = size
      paper.backgroundColor = NSColor.white.cgColor
      paper.contents = face
      paper.contentsGravity = .resizeAspectFill
      paper.cornerRadius = 8
      paper.masksToBounds = true
      paper.borderColor = NSColor.white.cgColor
      paper.borderWidth = 3
      paper.allowsEdgeAntialiasing = true
      shadow.addSublayer(paper)
      shadow.transform = Self.transform(pose, raised: raised)
      stage.insertSublayer(shadow, below: front)
      prints.append((shadow, paper, pose))
    }
    glassImages = (Self.glass(faces, raised: false, tint: tint), Self.glass(faces, raised: true, tint: tint))
    glass.contents = raised ? glassImages.raised : glassImages.rest
    CATransaction.commit()
  }

  private static func transform(_ pose: Pose, raised: Bool) -> CATransform3D {
    CATransform3DRotate(CATransform3DMakeTranslation(raised ? pose.x * 1.22 : pose.x, raised ? pose.y - 10 : pose.y, 0),
                        pose.degrees * .pi / 180, 0, 0, 1)
  }

  /// Hover fans the prints out and up while the front gives a little. Starts from what is on
  /// screen, so leaving halfway turns round smoothly.
  func setRaised(_ on: Bool, animated: Bool = true) {
    guard on != raised else { return }
    raised = on
    let moves = animated && !Study.reduceMotion
    func animate(_ layer: CALayer, _ key: String, to value: Any, _ duration: Double, _ timing: CAMediaTimingFunction) {
      if moves {
        let a = CABasicAnimation(keyPath: key)
        a.fromValue = (layer.presentation() ?? layer).value(forKeyPath: key)
        a.toValue = value
        a.duration = duration
        a.timingFunction = timing
        layer.add(a, forKey: key)
      }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      layer.setValue(value, forKeyPath: key)
      CATransaction.commit()
    }
    let fan = CAMediaTimingFunction(controlPoints: 0.21, 0.78, 0.24, 1.22), ease = CAMediaTimingFunction(name: .default)
    for print in prints { animate(print.shadow, "transform", to: Self.transform(print.pose, raised: on), 0.26, fan) }
    animate(front, "transform", to: on ? CATransform3DMakeScale(1, 0.92, 1) : CATransform3DIdentity, 0.24, ease)
    if let image = on ? glassImages.raised : glassImages.rest { animate(glass, "contents", to: image, 0.24, ease) }
  }

  // MARK: Pictures

  /// What the front blurs: the back and the prints behind it, at half size, softened by 5 px.
  private static func glass(_ faces: [CGImage], raised: Bool, tint: NSColor) -> CGImage? {
    let w = 92, h = 42
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
    context.translateBy(x: 0, y: CGFloat(h))
    context.scaleBy(x: 0.5, y: -0.5)
    context.translateBy(x: 0, y: -32)
    context.setFillColor(tint.mixed(0.05, with: .black).cgColor)
    context.fill([CGRect(x: 3, y: 10, width: 178, height: 106)])
    for (face, pose) in zip(faces, poses(faces.count)) {
      context.saveGState()
      context.translateBy(x: 92 + (raised ? pose.x * 1.22 : pose.x), y: 58 + (raised ? pose.y - 10 : pose.y))
      context.rotate(by: pose.degrees * .pi / 180)
      context.setFillColor(.white)
      context.fill([CGRect(x: -52, y: -41.5, width: 104, height: 83)])
      context.clip(to: CGRect(x: -49, y: -38.5, width: 98, height: 77))
      context.scaleBy(x: 1, y: -1)
      let fill = max(104 / CGFloat(face.width), 83 / CGFloat(face.height))
      let size = CGSize(width: CGFloat(face.width) * fill, height: CGFloat(face.height) * fill)
      context.draw(face, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
      context.restoreGState()
    }
    guard let data = context.data else { return nil }
    let scratch = UnsafeMutableRawPointer.allocate(byteCount: w * h * 4, alignment: 16)
    defer { scratch.deallocate() }
    var a = vImage_Buffer(data: data, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
    var b = vImage_Buffer(data: scratch, height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
    // Two tent passes are a close stand-in for a 2.5 px Gaussian at this size.
    vImageTentConvolve_ARGB8888(&a, &b, nil, 0, 0, 7, 7, nil, vImage_Flags(kvImageEdgeExtend))
    vImageTentConvolve_ARGB8888(&b, &a, nil, 0, 0, 5, 5, nil, vImage_Flags(kvImageEdgeExtend))
    return context.makeImage()
  }

  /// A text slip or a document, drawn once as a picture.
  static func paper(_ print: FolderPrint) -> CGImage? {
    let w = 208, h = 166
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.translateBy(x: 0, y: CGFloat(h))
    context.scaleBy(x: 2, y: -2)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 104, height: 83).fill()
    let isFile = print.category == .files
    let icon: StudyIcon = switch print.category {
    case .links: .link
    case .code: .code
    case .files: .paper
    default: .text
    }
    let side: CGFloat = isFile ? 19 : 15
    icon.draw(in: CGRect(x: 10, y: 9, width: side, height: side), color: .study(0x6583BB))
    let ext = (print.title as NSString).pathExtension
    let words = isFile ? (ext.isEmpty || ext.count > 5 ? "FILE" : ext.uppercased()) : print.title
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byWordWrapping
    let text = NSAttributedString(string: String(words.prefix(90)), attributes: [
      .font: NSFont.study(8, 650), .foregroundColor: NSColor.study(0x233253), .paragraphStyle: style])
    let top = 9 + side + 5
    let height = min(20, ceil(text.boundingRect(with: NSSize(width: 84, height: 200), options: .usesLineFragmentOrigin).height))
    text.draw(with: NSRect(x: 10, y: top, width: 84, height: height), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    NSColor.study(0xDFE5ED).setFill()
    for (i, width) in [0.9, 0.9, 0.55].enumerated() {
      NSBezierPath(roundedRect: NSRect(x: 10, y: top + height + 5 + CGFloat(i) * 8, width: 84 * width, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
    }
    return context.makeImage()
  }
}

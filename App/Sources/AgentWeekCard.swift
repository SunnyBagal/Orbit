import AppKit

/// The three ways to draw the week: Overview, Usage and Limits.
enum AgentWeekShape: Sendable { case grid, ridge, wheel }

/// A card with the usual week in it. It is a still picture at any `time`; the page moves the time while the dust settles.
final class AgentWeekCard: NSView {
  let week: AgentWeek, shape: AgentWeekShape
  /// Drawn beside the wheel: the limits, or the words when there are none. Gets the room and the seconds since it may fill.
  var aside: ((NSRect, Double) -> Void)?
  /// Seconds since the page came. From `AgentDust.end` on, nothing changes.
  var time = AgentDust.end { didSet { if time != oldValue { needsDisplay = true } } }
  /// The hour under the pointer, and how far the others have stepped back.
  private(set) var hovered: AgentWeek.Slot?
  var dim: CGFloat = 0 { didSet { if dim != oldValue { needsDisplay = true } } }
  var onHover: ((AgentWeek.Slot?) -> Void)?
  private var picture: (image: CGImage, size: NSSize)?
  override var isFlipped: Bool { true }

  init(_ week: AgentWeek, _ shape: AgentWeekShape, title: String, spoken: String) {
    self.week = week
    self.shape = shape
    super.init(frame: .zero)
    wantsLayer = true
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self, userInfo: nil))
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    setAccessibilityLabel(title)
    setAccessibilityValue(spoken)
  }
  required init?(coder: NSCoder) { nil }
  override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); picture = nil }

  // MARK: Places

  static let ringGap: CGFloat = .pi / 12 // each side of the letters, at the top
  private var tall: Bool { bounds.height >= 230 }
  var plot: NSRect {
    switch shape {
    case .grid, .ridge:
      return NSRect(x: 54, y: 56, width: bounds.width - 70, height: bounds.height - 56 - (tall ? 62 : 40))
    case .wheel:
      let side = min(bounds.height, 300) - 64
      return NSRect(x: 34, y: 48, width: side, height: side)
    }
  }
  private var cell: NSSize { NSSize(width: plot.width / 24, height: plot.height / 7) }
  /// The ridges: how high the highest stands, and where each day's ground is.
  private var rise: CGFloat { plot.height * 0.27 }
  private func ground(_ day: Int) -> CGFloat { plot.minY + rise + CGFloat(day) * (plot.height - rise) / 6 }
  private func hourX(_ hour: CGFloat) -> CGFloat { plot.minX + hour / 23 * plot.width }
  private var hub: CGPoint { CGPoint(x: plot.midX, y: plot.midY) }
  private var inner: CGFloat { plot.width * 0.155 }
  private var ring: CGFloat { (plot.width / 2 - inner) / 7 }
  private static func angle(_ hour: CGFloat) -> CGFloat { ringGap + hour * (2 * .pi - 2 * ringGap) / 24 } // from the top, to the right

  func center(_ s: AgentWeek.Slot) -> CGPoint {
    switch shape {
    case .grid: return CGPoint(x: plot.minX + (CGFloat(s.hour) + 0.5) * cell.width, y: plot.minY + (CGFloat(s.day) + 0.5) * cell.height)
    case .ridge: return CGPoint(x: hourX(CGFloat(s.hour)), y: ground(s.day) - lift(s.day, CGFloat(s.hour)))
    case .wheel:
      let a = Self.angle(CGFloat(s.hour) + 0.5), r = inner + (CGFloat(s.day) + 0.5) * ring
      return CGPoint(x: hub.x + sin(a) * r, y: hub.y - cos(a) * r)
    }
  }
  func slot(at p: CGPoint) -> AgentWeek.Slot? {
    switch shape {
    case .grid:
      guard plot.contains(p) else { return nil }
      return .init(day: min(6, Int((p.y - plot.minY) / cell.height)), hour: min(23, Int((p.x - plot.minX) / cell.width)))
    case .ridge:
      guard plot.insetBy(dx: -4, dy: -4).contains(p) else { return nil }
      let hour = min(23, max(0, Int(((p.x - plot.minX) / plot.width * 23).rounded())))
      return .init(day: (0..<7).min { abs(center(.init(day: $0, hour: hour)).y - p.y) < abs(center(.init(day: $1, hour: hour)).y - p.y) } ?? 0, hour: hour)
    case .wheel:
      let dx = p.x - hub.x, dy = p.y - hub.y, r = hypot(dx, dy)
      var a = atan2(dx, -dy)
      if a < 0 { a += 2 * .pi }
      let day = Int(floor((r - inner) / ring)), hour = Int(floor((a - Self.ringGap) / (2 * .pi - 2 * Self.ringGap) * 24))
      return (0..<7).contains(day) && (0..<24).contains(hour) ? .init(day: day, hour: hour) : nil
    }
  }
  /// How far along the sweep a point of the card is: left to right, or round the clock.
  func order(_ p: CGPoint) -> CGFloat {
    guard shape == .wheel else { return (p.x - plot.minX) / plot.width }
    var a = atan2(p.x - hub.x, hub.y - p.y)
    if a < 0 { a += 2 * .pi }
    return (a - Self.ringGap) / (2 * .pi - 2 * Self.ringGap)
  }
  private func order(hour: Int) -> CGFloat { shape == .ridge ? CGFloat(hour) / 23 : (CGFloat(hour) + 1) / 24 }

  // MARK: Pointer

  override func mouseMoved(with event: NSEvent) { hover(slot(at: convert(event.locationInWindow, from: nil))) }
  override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
  override func mouseExited(with event: NSEvent) { hover(nil) }
  func hover(_ slot: AgentWeek.Slot?) {
    // Nothing to say about an hour before its dust is down.
    let slot = slot.flatMap { order(hour: $0.hour) <= AgentDust.front(time) + 0.001 ? $0 : nil }
    guard slot != hovered else { return }
    if let slot { lit = slot }
    hovered = slot
    needsDisplay = true
    onHover?(slot)
  }
  /// The last hour under the pointer, while the others come back.
  private var lit: AgentWeek.Slot?

  // MARK: The chart

  private func heat(_ day: Int, _ hour: Int) -> CGFloat? { week.values[day][hour].map(week.heat) }
  private func smooth(_ day: Int, _ hour: CGFloat) -> CGFloat {
    // Level at every peak and dip, so the line never passes above or below what was counted.
    let i = min(22, max(0, Int(hour))), t = hour - CGFloat(i)
    func at(_ h: Int) -> CGFloat { heat(day, min(23, max(0, h))) ?? 0 }
    func lean(_ h: Int) -> CGFloat {
      guard h > 0, h < 23 else { return 0 }
      let a = at(h) - at(h - 1), b = at(h + 1) - at(h)
      return a * b > 0 ? 2 * a * b / (a + b) : 0
    }
    let t2 = t * t, t3 = t2 * t
    return (2 * t3 - 3 * t2 + 1) * at(i) + (t3 - 2 * t2 + t) * lean(i) + (3 * t2 - 2 * t3) * at(i + 1) + (t3 - t2) * lean(i + 1)
  }
  private func lift(_ day: Int, _ hour: CGFloat) -> CGFloat { 2 + smooth(day, hour) * (rise - 2) }

  private func outline(_ s: AgentWeek.Slot) -> CGPath {
    if shape == .grid {
      let r = NSRect(x: plot.minX + CGFloat(s.hour) * cell.width, y: plot.minY + CGFloat(s.day) * cell.height, width: cell.width, height: cell.height).insetBy(dx: 1, dy: 1)
      return CGPath(roundedRect: r, cornerWidth: min(3, r.width / 3), cornerHeight: min(3, r.height / 3), transform: nil)
    }
    let low = inner + CGFloat(s.day) * ring + 0.6, high = inner + CGFloat(s.day + 1) * ring - 0.6, path = CGMutablePath()
    func edge(_ hour: CGFloat, _ r: CGFloat, _ side: CGFloat) -> CGFloat { Self.angle(hour) - .pi / 2 + side * 0.9 / r }
    let h = CGFloat(s.hour)
    path.addArc(center: hub, radius: high, startAngle: edge(h, high, 1), endAngle: edge(h + 1, high, -1), clockwise: false)
    path.addArc(center: hub, radius: low, startAngle: edge(h + 1, low, -1), endAngle: edge(h, low, 1), clockwise: true)
    path.closeSubpath()
    return path
  }
  private func paint(_ s: AgentWeek.Slot, _ c: CGContext) {
    c.addPath(outline(s))
    if let heat = heat(s.day, s.hour) {
      c.setFillColor(AgentHeat.color(heat))
    } else {
      c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.035)) // not counted yet
    }
    c.fillPath()
  }
  private func paintRidge(_ day: Int, _ c: CGContext, line: CGFloat = 0.62) {
    let base = ground(day), step: CGFloat = 1.5, n = Int(plot.width / step)
    var points: [CGPoint] = []
    for i in 0...n { let x = plot.minX + CGFloat(i) * step; points.append(CGPoint(x: x, y: base - lift(day, (x - plot.minX) / plot.width * 23))) }
    let body = CGMutablePath()
    body.move(to: CGPoint(x: plot.minX, y: base))
    points.forEach { body.addLine(to: $0) }
    body.addLine(to: CGPoint(x: points[n].x, y: base))
    body.closeSubpath()
    c.saveGState()
    c.addPath(body)
    c.clip()
    for (i, p) in points.enumerated() {
      let heat = smooth(day, CGFloat(i) * step / plot.width * 23)
      c.setFillColor(AgentHeat.color(heat))
      c.fill(CGRect(x: p.x - step / 2, y: plot.minY - 4, width: step + 0.4, height: base - plot.minY + 4))
    }
    // Darker to the ground.
    if let shade = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [AgentHeat.ground.withAlphaComponent(0).cgColor, AgentHeat.ground.withAlphaComponent(0.5).cgColor] as CFArray, locations: [0.35, 1]) {
      c.drawLinearGradient(shade, start: CGPoint(x: 0, y: base - rise), end: CGPoint(x: 0, y: base), options: [])
    }
    c.restoreGState()
    c.setLineJoin(.round)
    for (width, color) in [(3.0, AgentHeat.ground.withAlphaComponent(0.8).cgColor), (1.1, CGColor(srgbRed: 0.87, green: 0.84, blue: 0.95, alpha: line))] {
      c.addLines(between: points)
      c.setLineWidth(width)
      c.setStrokeColor(color)
      c.strokePath()
    }
  }
  /// The whole chart, in the card's points.
  func paint(_ c: CGContext) {
    if shape == .ridge { for day in 0..<7 { paintRidge(day, c) }; return }
    for day in 0..<7 { for hour in 0..<24 { paint(.init(day: day, hour: hour), c) } }
  }

  func dust(from source: [SIMD2<Float>], room: NSRect) -> AgentDust {
    AgentDust(size: bounds.size, order: order, source: source, room: room) { paint($0) }
  }

  private func image() -> CGImage? {
    if let picture, picture.size == bounds.size { return picture.image }
    let scale = window?.backingScaleFactor ?? 2
    guard let c = CGContext(data: nil, width: Int(bounds.width * scale), height: Int(bounds.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
    c.translateBy(x: 0, y: CGFloat(c.height))
    c.scaleBy(x: scale, y: -scale)
    paint(c)
    guard let image = c.makeImage() else { return nil }
    picture = (image, bounds.size)
    return image
  }
  private func put(_ image: CGImage, _ c: CGContext, alpha: CGFloat) {
    c.saveGState()
    c.setAlpha(alpha)
    c.translateBy(x: 0, y: bounds.height)
    c.scaleBy(x: 1, y: -1)
    c.draw(image, in: CGRect(origin: .zero, size: bounds.size))
    c.restoreGState()
  }

  // MARK: Drawing

  @discardableResult
  private func mono(_ value: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor, x: CGFloat, mid: CGFloat, align: NSTextAlignment = .left) -> CGFloat {
    let s = NSAttributedString(string: value, attributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: weight), .foregroundColor: color]), box = s.size()
    s.draw(at: NSPoint(x: align == .right ? x - box.width : align == .center ? x - box.width / 2 : x, y: mid - box.height / 2))
    return ceil(box.width)
  }

  /// What the reading says at this moment: the busiest hour the sweep has passed, and how long it has said so.
  private var reading: (slot: AgentWeek.Slot, age: Double)? {
    let front = AgentDust.front(time)
    if front >= 1 {
      let hour = order(hour: week.best.hour)
      return (week.best, time - Double(AgentDust.start + AgentDust.spread) - Double(hour) * Double(AgentDust.sweep))
    }
    // Only a clear step up is news, or the reading would never stand still.
    var top: AgentWeek.Slot?
    for hour in 0..<24 where order(hour: hour) <= front {
      guard let day = (0..<7).max(by: { (week.values[$0][hour] ?? 0) < (week.values[$1][hour] ?? 0) }), let value = week.values[day][hour], value > 0 else { continue }
      if top.flatMap({ week[$0] }).map({ value > $0 * 1.6 }) ?? true { top = .init(day: day, hour: hour) }
    }
    return top.map { ($0, time - Double(AgentDust.start + AgentDust.spread) - Double(order(hour: $0.hour)) * Double(AgentDust.sweep)) }
  }
  /// The characters come in one after another.
  private static func roll(_ text: String, _ age: Double) -> String {
    guard age < 0.35 else { return text }
    return String(text.enumerated().map { i, c in
      guard c.isNumber || c.isLetter, age < 0.1 + Double(i) * 0.02 else { return c }
      return c.isNumber ? Character(String(Int(AgentNoise.hash(Int32(i), Int32(age * 24)) * 9.9))) : " "
    })
  }

  override func draw(_ dirtyRect: NSRect) {
    guard let c = NSGraphicsContext.current?.cgContext, let image = image() else { return }
    let quiet = NSColor.study(0x8F8B9C), faint = NSColor.study(0x7D798B)
    AgentPages.ground(bounds)
    let read = reading, focus = dim > 0 ? (hovered ?? lit) : nil, best = week.best, known = time >= AgentDust.settled
    let since = Date().timeIntervalSince(week.since) < 28 * 86_400 ? "since " + week.since.formatted(.dateTime.day().month(.wide)) : "last 30 days"
    NotchInk.text("When your agents work", 13.75, 600, .white, x: 16, mid: 22, width: bounds.width - 170)
    NotchInk.text("Tokens by hour, " + since, 11, 450, quiet, x: 16, mid: 39, width: bounds.width - 170)

    // The reading: top right, or in the middle of the wheel.
    let name = read.map { Self.roll(week.short($0.slot.day), $0.age) } ?? "---", clock = read.map { Self.roll(AgentWeek.clock($0.slot.hour), $0.age) } ?? "--:--"
    let value = read.map { Self.roll(AgentWeek.amount(week[$0.slot] ?? 0), $0.age) } ?? "--"
    let ink = read.map { AgentHeat.ink(week.heat(week[$0.slot] ?? 0)) } ?? faint, plain = read == nil ? faint : NSColor.white
    if shape == .wheel {
      let r = inner - 5
      c.setFillColor(AgentHeat.color(0.05))
      c.fillEllipse(in: CGRect(x: hub.x - r, y: hub.y - r, width: 2 * r, height: 2 * r))
      c.setStrokeColor(CGColor(gray: 1, alpha: 0.14))
      c.setLineWidth(1)
      c.strokeEllipse(in: CGRect(x: hub.x - r, y: hub.y - r, width: 2 * r, height: 2 * r))
      if !known { // the sweep, as a hand's trace round the hub
        c.addArc(center: hub, radius: r, startAngle: Self.angle(0) - .pi / 2, endAngle: Self.angle(24 * max(0.001, AgentDust.front(time))) - .pi / 2, clockwise: false)
        c.setStrokeColor(CGColor(gray: 1, alpha: 0.85))
        c.strokePath()
      }
      let k = min(1, plot.width / 190)
      mono(name, 8.5 * k, .regular, quiet, x: hub.x, mid: hub.y - 12 * k, align: .center)
      mono(clock, 11.5 * k, .semibold, plain, x: hub.x, mid: hub.y, align: .center)
      mono(value, 9.5 * k, .medium, ink, x: hub.x, mid: hub.y + 12.5 * k, align: .center)
    } else {
      NotchInk.text("Busiest hour", 10.5, 450, quiet, x: bounds.width - 136, mid: 22, width: 120, align: .right)
      let w = mono(value, 12, .medium, ink, x: bounds.width - 16, mid: 39, align: .right)
      mono(name + " " + clock, 12, .medium, plain, x: bounds.width - 16 - w - 7, mid: 39, align: .right)
    }

    // The part of the chart that is down.
    let front = AgentDust.front(time)
    if front > 0 {
      c.saveGState()
      if front < 1 {
        if shape == .wheel {
          c.move(to: hub)
          c.addArc(center: hub, radius: plot.width, startAngle: Self.angle(0) - .pi / 2, endAngle: Self.angle(24 * front) - .pi / 2, clockwise: false)
          c.closePath()
          c.clip()
        } else {
          c.clip(to: CGRect(x: 0, y: 0, width: plot.minX + plot.width * front, height: bounds.height))
        }
      }
      put(image, c, alpha: 1 - 0.68 * dim)
      c.restoreGState()
    }
    if known, time < AgentDust.settled + 0.5 || dim < 1 { glow(best, c, (1 - dim * 0.6) * CGFloat(min(1, (time - AgentDust.settled) / 0.4))) }
    if let focus { spotlight(focus, c) }
    axes(focus, known: known, faint: faint)

    // The sentence and the scale.
    let foot = shape == .wheel ? NSRect(x: plot.maxX + 40, y: 0, width: bounds.width - plot.maxX - 56, height: bounds.height) : bounds.insetBy(dx: 16, dy: 0)
    if shape == .wheel {
      aside?(NSRect(x: foot.minX, y: 48, width: foot.width, height: bounds.height - 48 - 74), max(0, time - Double(AgentDust.start + AgentDust.sweep)))
      UsageInk.box(NSRect(x: foot.minX, y: bounds.height - 72, width: foot.width, height: 1), .white.withAlphaComponent(0.07))
      note(in: NSRect(x: foot.minX, y: bounds.height - 65, width: foot.width, height: 32))
    } else if tall { note(in: NSRect(x: foot.minX, y: bounds.height - 40.5, width: foot.width, height: 17)) }
    let y = bounds.height - 15.5
    let from = mono("0", 9.5, .regular, quiet, x: foot.minX, mid: y)
    let bar = NSRect(x: foot.minX + from + 6, y: y - 2.5, width: 92, height: 5)
    UsageInk.box(bar, .white.withAlphaComponent(0.06), 2.5)
    c.saveGState()
    c.addPath(CGPath(roundedRect: CGRect(x: bar.minX, y: bar.minY, width: max(0.1, bar.width * front), height: 5), cornerWidth: min(2.5, bar.width * front / 2), cornerHeight: min(2.5, bar.width * front / 2), transform: nil))
    c.clip()
    if let scale = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: AgentHeat.stops.map { AgentHeat.color($0.at) } as CFArray, locations: AgentHeat.stops.map(\.at)) {
      c.drawLinearGradient(scale, start: CGPoint(x: bar.minX, y: 0), end: CGPoint(x: bar.maxX, y: 0), options: [])
    }
    c.restoreGState()
    mono(AgentWeek.amount(week.peak), 9.5, .regular, quiet, x: bar.maxX + 6, mid: y)
    if shape != .wheel { NotchInk.text("Average tokens an hour", 10.5, 450, quiet, x: bounds.width - 186, mid: y, width: 170, align: .right) }
  }

  private func note(in box: NSRect) {
    guard let note = week.note else { return }
    let text = NSMutableAttributedString(), start = AgentDust.settled + 0.2, para = NSMutableParagraphStyle()
    para.lineBreakMode = .byWordWrapping
    var strong = false, n = 0
    // It brightens word by word, as if read.
    for (i, part) in note.components(separatedBy: "*").enumerated() {
      strong = i % 2 == 1
      for word in part.split(separator: " ", omittingEmptySubsequences: false).enumerated() {
        let lit = min(1, max(0, (time - start - Double(n) * 0.035) / 0.2))
        text.append(NSAttributedString(string: (word.offset > 0 ? " " : "") + word.element, attributes: [
          .font: NSFont.study(11, strong ? 550 : 450, tabular: strong), .foregroundColor: (strong ? NSColor.white : .study(0xA9A5B6)).withAlphaComponent(0.25 + 0.75 * lit), .paragraphStyle: para]))
        n += 1
      }
    }
    text.draw(with: box, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
  }

  private func axes(_ focus: AgentWeek.Slot?, known: Bool, faint: NSColor) {
    let mark = focus ?? (known ? week.best : nil)
    func ink(_ on: Bool) -> NSColor { on ? .white : faint }
    for day in 0..<7 {
      switch shape {
      case .grid: mono(week.short(day), 9.5, .regular, ink(mark?.day == day), x: 16, mid: plot.minY + (CGFloat(day) + 0.5) * cell.height)
      case .ridge: mono(week.short(day), 9.5, .regular, ink(mark?.day == day), x: 16, mid: ground(day) - 4)
      case .wheel: mono(week.letter(day), min(8.5, ring * 0.72), .regular, ink(mark?.day == day), x: hub.x, mid: hub.y - inner - (CGFloat(day) + 0.5) * ring, align: .center)
      }
    }
    let every = shape == .wheel ? 6 : 3
    for hour in stride(from: 0, to: 24, by: every) {
      let on = mark.map { $0.hour / every * every == hour } == true, name = String(format: "%02d", hour)
      switch shape {
      case .grid: mono(name, 9.5, .regular, ink(on), x: plot.minX + (CGFloat(hour) + 0.5) * cell.width, mid: plot.maxY + 11, align: .center)
      case .ridge: mono(name, 9.5, .regular, ink(on), x: hourX(CGFloat(hour)), mid: plot.maxY + 11, align: .center)
      case .wheel:
        let a = Self.angle(CGFloat(hour) + 0.5), r = plot.width / 2 + 11
        mono(name, 9.5, .regular, ink(on), x: hub.x + sin(a) * r, mid: hub.y - cos(a) * r, align: .center)
      }
    }
  }

  /// The busiest hour glows once everything is down.
  private func glow(_ s: AgentWeek.Slot, _ c: CGContext, _ strength: CGFloat) {
    let p = center(s), r: CGFloat = shape == .ridge ? 13 : 17
    guard strength > 0, let light = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [AgentHeat.color(1, alpha: 0.42 * strength), AgentHeat.color(1, alpha: 0)] as CFArray, locations: nil) else { return }
    c.drawRadialGradient(light, startCenter: p, startRadius: 0, endCenter: p, endRadius: r, options: [])
    if shape == .ridge { dot(p, c, strength) }
    guard shape == .wheel else { return }
    // The three busiest hours, along the rim.
    let from = CGFloat(week.busiest.from), grown = 3 * strength
    c.addArc(center: hub, radius: plot.width / 2 + 3.5, startAngle: Self.angle(from) - .pi / 2, endAngle: Self.angle(from + max(0.01, grown)) - .pi / 2, clockwise: false)
    c.setStrokeColor(AgentHeat.color(1, alpha: 0.8 * strength))
    c.setLineWidth(1.4)
    c.setLineCap(.round)
    c.strokePath()
  }
  private func dot(_ p: CGPoint, _ c: CGContext, _ alpha: CGFloat) {
    c.setFillColor(CGColor(srgbRed: 1, green: 0.98, blue: 0.9, alpha: alpha))
    c.fillEllipse(in: CGRect(x: p.x - 2.6, y: p.y - 2.6, width: 5.2, height: 5.2))
  }

  /// The hour under the pointer, with its day and its hour of the other days.
  private func spotlight(_ s: AgentWeek.Slot, _ c: CGContext) {
    c.saveGState()
    c.setAlpha(dim)
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    if shape == .ridge {
      let p = center(s)
      c.setLineDash(phase: 0, lengths: [2, 2.5])
      c.move(to: CGPoint(x: p.x, y: plot.minY - 4))
      c.addLine(to: CGPoint(x: p.x, y: plot.maxY))
      c.setStrokeColor(CGColor(gray: 1, alpha: 0.4))
      c.setLineWidth(1)
      c.strokePath()
      c.setLineDash(phase: 0, lengths: [])
      paintRidge(s.day, c, line: 0.95)
      dot(p, c, 1)
    } else {
      for hour in 0..<24 { paint(.init(day: s.day, hour: hour), c) }
      for day in 0..<7 where day != s.day { paint(.init(day: day, hour: s.hour), c) }
      c.addPath(outline(s))
      c.setStrokeColor(CGColor(gray: 1, alpha: 0.95))
      c.setLineWidth(1.6)
      c.strokePath()
    }
    c.endTransparencyLayer()
    c.restoreGState()
  }
}

/// What one hour of the week says, beside the pointer.
final class AgentHourTip: NSView {
  static let size = NSSize(width: 186, height: 146)
  private var week: AgentWeek?, slot: AgentWeek.Slot?
  override var isFlipped: Bool { true }
  override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; alphaValue = 0; setAccessibilityElement(false) }
  required init?(coder: NSCoder) { nil }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  func show(_ week: AgentWeek, _ slot: AgentWeek.Slot) {
    guard self.slot != slot || self.week != week else { return }
    (self.week, self.slot) = (week, slot)
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    guard let week, let slot else { return }
    let quiet = NSColor.study(0x9793A5), value = week[slot], w = bounds.width
    UsageInk.box(bounds, .study(0x3A3548), 12)
    UsageInk.box(bounds.insetBy(dx: 1, dy: 1), .study(0x221D2D), 11)
    UsageInk.box(NSRect(x: 4, y: 27, width: w - 8, height: bounds.height - 31), .study(0x34303F), 8.5)
    UsageInk.box(NSRect(x: 5, y: 28, width: w - 10, height: bounds.height - 33), .study(0x100E18), 7.5)
    let day = (7..<19).contains(slot.hour)
    NSImage(systemSymbolName: day ? "sun.max.fill" : "moon.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold).applying(.init(paletteColors: [day ? .study(0xFFD9A0) : .study(0xB79CFB)])))?
      .drawCentered(at: NSPoint(x: 17, y: 14.5))
    NotchInk.text(week.long(slot.day), 11, 550, .white, x: 28, mid: 14.5, width: 100)
    let clock = NSAttributedString(string: AgentWeek.clock(slot.hour), attributes: [.font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular), .foregroundColor: quiet])
    clock.draw(at: NSPoint(x: w - 13 - clock.size().width, y: 14.5 - clock.size().height / 2))
    guard let value else {
      NotchInk.text("Not counted yet", 12, 550, .white, x: 15, mid: 46, width: w - 30)
      NotchInk.text("This hour hasn’t come by", 10.5, 450, quiet, x: 15, mid: 65, width: w - 30)
      NotchInk.text("since Orbit began to count.", 10.5, 450, quiet, x: 15, mid: 79, width: w - 30)
      return
    }
    let ink = AgentHeat.ink(week.heat(value)), wide = NotchInk.text(AgentWeek.amount(value), 18, 600, .white, x: 15, mid: 45, width: 90, tabular: true)
    if week.average > 0 {
      let ratio = value / week.average, text = (ratio >= 1 ? "↗ " : "↘ ") + AgentWeek.times(ratio)
      let pill = NSRect(x: 15 + wide + 8, y: 37, width: Study.width(text, .study(10, 550)) + 13, height: 16)
      UsageInk.box(pill, ink.withAlphaComponent(0.18), 8)
      NotchInk.text(text, 10, 550, ink, x: pill.minX, mid: pill.midY, width: pill.width, align: .center)
    }
    NotchInk.text("tokens · average \(AgentWeek.amount(week.average))", 10.5, 450, quiet, x: 15, mid: 64, width: w - 30)
    let rule = NSColor.white.withAlphaComponent(0.08), half = w / 2
    UsageInk.box(NSRect(x: 15, y: 75, width: w - 30, height: 1), rule)
    UsageInk.box(NSRect(x: half, y: 82, width: 1, height: 28), rule)
    UsageInk.box(NSRect(x: 15, y: 116, width: w - 30, height: 1), rule)
    for (x, symbol, tint, name, mean) in [(CGFloat(15), "calendar", NSColor.study(0xF77FBE), "Day", week.mean(day: slot.day)), (half + 10, "clock.fill", .study(0xA98BFA), "Hour", week.mean(hour: slot.hour))] {
      NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 8.5, weight: .semibold).applying(.init(paletteColors: [tint])))?.drawCentered(at: NSPoint(x: x + 5, y: 87))
      NotchInk.text(name + " average", 9.25, 450, quiet, x: x + 13, mid: 87, width: half - 22)
      guard let mean else { continue }
      let n = NotchInk.text(AgentWeek.amount(mean.value), 11, 600, .white, x: x, mid: 103, width: 44, tabular: true)
      NotchInk.text("#\(mean.rank) of \(mean.of)", 9.75, 450, quiet, x: x + n + 5, mid: 103.5, width: half - 18 - n)
    }
    NotchInk.text("Rank of all hours", 10.5, 450, quiet, x: 15, mid: 128.5, width: 100)
    let rank = week.ranked.count { (week[$0] ?? 0) > value } + 1, all = " of \(week.ranked.count)", end = Study.width(all, .study(10.5, 450)) + 2
    NotchInk.text(all, 10.5, 450, quiet, x: w - 15 - end, mid: 128.5, width: end, align: .right)
    NotchInk.text("#\(rank)", 10.5, 600, ink, x: w - 75 - end, mid: 128.5, width: 60, align: .right, tabular: true)
  }
}

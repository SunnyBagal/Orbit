import CoreGraphics
import Foundation

/// Enough of SVG path data for the study's icons: every command, relative or absolute.
enum SVGOutline {
  static func parse(_ source: String) -> CGPath {
    let path = CGMutablePath()
    var at = CGPoint.zero, control: CGPoint?, quad: CGPoint?
    var index = source.startIndex
    func skip() { while index < source.endIndex, source[index] == " " || source[index] == "," { index = source.index(after: index) } }
    func number() -> CGFloat {
      skip()
      let start = index
      var dot = false
      while index < source.endIndex {
        let c = source[index]
        if c == "-" || c == "+" { if index != start { break } }
        else if c == "." { if dot { break }; dot = true }
        else if !c.isNumber { break }
        index = source.index(after: index)
      }
      return CGFloat(Double(source[start..<index]) ?? 0)
    }
    /// Arc flags are single digits, so "0 1 1-8-8" and "011-8" both read correctly.
    func flag() -> Bool {
      skip()
      guard index < source.endIndex else { return false }
      defer { index = source.index(after: index) }
      return source[index] == "1"
    }
    var command: Character = "M"
    while true {
      skip()
      guard index < source.endIndex else { break }
      if source[index].isLetter { command = source[index]; index = source.index(after: index) }
      else if command == "M" { command = "L" } else if command == "m" { command = "l" }
      let relative = command.isLowercase
      func point() -> CGPoint {
        let x = number(), y = number()
        return relative ? CGPoint(x: at.x + x, y: at.y + y) : CGPoint(x: x, y: y)
      }
      var nextControl: CGPoint?, nextQuad: CGPoint?
      switch command.uppercased() {
      case "M": at = point(); path.move(to: at)
      case "L": at = point(); path.addLine(to: at)
      case "H": let x = number(); at.x = relative ? at.x + x : x; path.addLine(to: at)
      case "V": let y = number(); at.y = relative ? at.y + y : y; path.addLine(to: at)
      case "C", "S":
        let a = command.uppercased() == "C" ? point() : CGPoint(x: 2 * at.x - (control ?? at).x, y: 2 * at.y - (control ?? at).y)
        let b = point(), end = point()
        path.addCurve(to: end, control1: a, control2: b)
        nextControl = b
        at = end
      case "Q", "T":
        let c = command.uppercased() == "Q" ? point() : CGPoint(x: 2 * at.x - (quad ?? at).x, y: 2 * at.y - (quad ?? at).y)
        let end = point()
        path.addQuadCurve(to: end, control: c)
        nextQuad = c
        at = end
      case "A":
        let rx = number(), ry = number(), _ = number(), large = flag(), sweep = flag(), end = point()
        arc(path, from: at, to: end, rx: rx, ry: ry, large: large, sweep: sweep)
        at = end
      case "Z": path.closeSubpath(); at = path.currentPoint
      default: return path
      }
      control = nextControl
      quad = nextQuad
    }
    return path
  }

  /// SVG endpoint arc to centre form (no axis rotation: the icons have none).
  private static func arc(_ path: CGMutablePath, from p: CGPoint, to q: CGPoint, rx: CGFloat, ry: CGFloat, large: Bool, sweep: Bool) {
    guard p != q, rx > 0, ry > 0 else { return }
    let x = (p.x - q.x) / 2 / rx, y = (p.y - q.y) / 2 / ry
    let d = x * x + y * y, grow = max(1, sqrt(d))
    let k = (large == sweep ? -1 : 1) * sqrt(max(0, 1 / min(d, 1) - 1))
    let cx = k * y, cy = -k * x
    let start = atan2(y - cy, x - cx)
    var delta = atan2(-y - cy, -x - cx) - start
    if sweep, delta < 0 { delta += 2 * .pi } else if !sweep, delta > 0 { delta -= 2 * .pi }
    let transform = CGAffineTransform(translationX: (p.x + q.x) / 2 + cx * rx, y: (p.y + q.y) / 2 + cy * ry)
      .scaledBy(x: rx * grow, y: ry * grow)
    path.addRelativeArc(center: .zero, radius: 1, startAngle: start, delta: delta, transform: transform)
  }
}

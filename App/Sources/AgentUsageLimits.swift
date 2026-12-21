import AppKit

final class AgentLimitsPage: AgentUsageBody {
  private static let command = "/usage"
  private var selected: String?
  let copyButton: StudyButton
  let refreshButton: StudyButton

  override convenience init(palette: StudyPalette, hub: OrbitWorkspace) {
    self.init(palette: palette, hub: hub) { text in
      let board = NSPasteboard.general
      board.clearContents()
      return board.setString(text, forType: .string)
    }
  }

  init(palette: StudyPalette, hub: OrbitWorkspace, copy: @escaping (String) -> Bool) {
    copyButton = StudyButton("Copy", look: .pill, palette: palette)
    refreshButton = StudyButton("↻", look: .circle, palette: palette)
    super.init(palette: palette, hub: hub)
    copyButton.setAccessibilityLabel("Copy \(Self.command) to show Claude limits")
    copyButton.run = { [weak self] in
      guard let self, selected == "Claude", !copyButton.isHidden else { return }
      copyButton.confirm(copy(Self.command) ? "Copied" : "Failed")
    }
    refreshButton.setAccessibilityLabel("Refresh agent reports")
    refreshButton.toolTip = "Refresh agent reports"
    refreshButton.fontSize = 17
    refreshButton.run = { [weak hub] in hub?.refreshAgents() }
    canvas.addSubview(refreshButton)
    canvas.addSubview(copyButton)
    update(now: Date())
  }
  required init?(coder: NSCoder) { nil }

  override func arrange(_ left: NSRect, _ right: NSRect) {
    refreshButton.frame = NSRect(x: right.maxX - 40, y: 10, width: 28, height: 28)
    copyButton.frame = NSRect(x: right.maxX - 86, y: right.maxY - 49, width: 65, height: 26)
  }

  private func choose(_ row: AgentProviderRow, focus: Bool) {
    selected = row.name
    render()
    row.scrollToVisible(row.bounds)
    if focus { window?.makeFirstResponder(row) }
  }

  override func render() {
    if !rows.contains(where: { $0.name == selected }) { selected = rows.first?.name }
    let p = palette
    for row in rows {
      let name = row.name, chosen = name == selected
      let left = quotas[name]?.remaining
      let value = left.map { "\($0)%" } ?? "Unavailable"
      let tint = (left ?? 100) < 25 ? p.dateRed : p.green
      row.chosen = chosen
      row.summary = left.map { "\($0)% remaining" } ?? value
      row.pick = { [weak self, weak row] in
        if let row { self?.choose(row, focus: false) }
      }
      row.move = { [weak self, weak row] step in
        guard let self, let i = rows.firstIndex(where: { $0 === row }), rows.indices.contains(i + step) else { return }
        choose(rows[i + step], focus: true)
      }
      row.paint = { rect, hot in
        UsageInk.box(rect, chosen ? p.selected : hot ? p.hover : p.paper, 12)
        AgentMark.draw(name, in: NSRect(x: 8, y: rect.midY - 12, width: 24, height: 24))
        let w = rect.width - 48
        let size: CGFloat = w < 130 ? 10 : 11.5
        let labelWidth = Study.width(value, .study(size, 550))
        NotchInk.text(name, 12, 600, p.ink, x: 39, mid: rect.midY - 6, width: w - labelWidth - 3)
        NotchInk.text(value, size, 550, left == nil ? p.dim : p.ink, x: 39, mid: rect.midY - 6, width: w, align: .right)
        UsageInk.meter(NSRect(x: 39, y: rect.midY + 7, width: w, height: 3), fraction: Double(left ?? 0) / 100, tint: tint, track: p.sep)
      }
    }
    copyButton.isHidden = selected != "Claude"
    refreshButton.isHidden = selected == nil
    guard let name = selected, let quota = quotas[name] else {
      detail.describe("Limits", "Unavailable")
      detail.paint = { rect in
        UsageInk.box(rect, p.panel, 15)
        NotchInk.text("Limits unavailable", 13, 500, p.dim, x: 0, mid: rect.midY, width: rect.width, align: .center)
      }
      return
    }

    let updated = quota.updated.map { "Reported " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "Report unavailable"
    let period = quota.period ?? "Window unavailable"
    let reset = quota.seconds.map { "Resets in " + Self.countdown($0) } ?? "Reset unavailable"
    let remaining = quota.remaining.map { "\($0)% left" } ?? "Unavailable"
    let used = quota.remaining.map { "\(100 - $0)% used" } ?? ""
    let tint = (quota.remaining ?? 100) < 25 ? p.dateRed : p.green
    let pace = quota.elapsed.map { String(format: "%.0f%% of window elapsed", $0 * 100) } ?? ""
    var forecast = ""
    if let left = quota.remaining, let elapsed = quota.elapsed {
      let projection = Double(100 - left) / elapsed
      forecast = String(format: "%.0f%% projected at reset", projection)
    }
    let claude = name == "Claude"
    let command = Self.command
    let help = "Show limits in Claude Code."
    detail.describe("\(name) limits", [updated, period, reset, remaining, used, pace, forecast, claude ? "\(command). \(help)" : ""]
      .filter { !$0.isEmpty }.joined(separator: ", "))
    detail.paint = { rect in
      UsageInk.box(rect, p.panel, 15)
      let x: CGFloat = 13, w = rect.width - x * 2
      AgentMark.draw(name, in: NSRect(x: x, y: 12, width: 26, height: 26))
      NotchInk.text(name, 13, 600, p.ink, x: x + 35, mid: 17, width: w - 72)
      NotchInk.text(updated, 10.5, 450, p.dim, x: x + 35, mid: 33, width: w - 72)
      let top = min(67, rect.height - 141)
      let resetWidth = Study.width(reset, .study(11, 500))
      NotchInk.text(period, 12, 550, p.ink, x: x, mid: top, width: w - resetWidth - 6)
      NotchInk.text(reset, 11, 500, p.dim, x: x, mid: top, width: w, align: .right)
      NotchInk.text(remaining, 16, 620, p.ink, x: x, mid: top + 21, width: w - 85)
      NotchInk.text(used, 12, 500, p.dim, x: x, mid: top + 21, width: w, align: .right)
      if let left = quota.remaining {
        let meter = NSRect(x: x, y: top + 37, width: w, height: 10)
        UsageInk.meter(meter, fraction: Double(100 - left) / 100, tint: tint, track: p.sep)
        if let elapsed = quota.elapsed {
          let mark = NSRect(x: x + CGFloat(elapsed) * w - 1, y: meter.minY - 3, width: 2, height: 16)
          UsageInk.box(mark, p.ink, 1)
          NotchInk.text(forecast, 11.5, 500, p.dim, x: x, mid: top + 62, width: w)
        }
      }
      if claude {
        let card = NSRect(x: x, y: rect.maxY - 61, width: w, height: 50)
        UsageInk.box(card, p.surface, 10)
        NotchInk.text(command, 12.5, 600, p.ink, x: x + 10, mid: card.midY - 8, width: w - 92)
        NotchInk.text(help, 11, 450, p.dim, x: x + 10, mid: card.midY + 9, width: w - 92)
      }
    }
  }

  private static func countdown(_ seconds: TimeInterval) -> String {
    let s = Int(ceil(seconds))
    if s >= 86400 { return "\(s / 86400)d \(s / 3600 % 24)h" }
    if s >= 3600 { return "\(s / 3600)h \(s / 60 % 60)m" }
    if s >= 60 { return "\(s / 60)m \(s % 60)s" }
    return "\(s)s"
  }
}

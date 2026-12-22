import AcceptanceChecks
import CoreGraphics
import DriverCore
import Testing

/// The Classic panels of 7b430d2, on a 1512 pt wide screen: 440 × 473 pt, flush at x = 756.
@Suite("Classic layout and click confirmation")
struct ClassicLayoutTests {
  static let status = 25
  static let images = CGRect(x: 316, y: 37, width: 440, height: 473)
  static let text = CGRect(x: 756, y: 37, width: 440, height: 473)
  static let frames = PanelFrames(images: images, text: text)

  private func window(_ number: Int, _ bounds: CGRect, layer: Int = 26) -> WindowInfo {
    WindowInfo(number: number, layer: layer, bounds: bounds)
  }

  @Test("The panels are one level above the status bar, where the shape behind them is")
  func panelLevel() {
    let shape = window(1, Self.images.union(Self.text), layer: Self.status)
    let windows = [shape, window(2, Self.images), window(3, Self.text)]
    #expect(PanelFrames.find(in: windows, statusLayer: ClassicPanel.layer(statusLayer: Self.status)) == Self.frames)
    #expect(PanelFrames.find(in: windows, statusLayer: Self.status) == nil)
  }

  @Test("Text rows are 43 pt and start below the search field; nine fit")
  func rows() {
    #expect(ClassicPanel.searchField(in: Self.text) == CGRect(x: 766, y: 51, width: 405, height: 35))
    #expect(ClassicPanel.textList(in: Self.text) == CGRect(x: 766, y: 98, width: 405, height: 387))
    #expect(ClassicRows.frame(row: 0, panel: Self.text) == CGRect(x: 766, y: 98, width: 405, height: 43))
    #expect(ClassicRows.frame(row: 5, panel: Self.text).minY == 313)
    let list = ClassicPanel.textList(in: Self.text)
    #expect(list.contains(ClassicRows.frame(row: 8, panel: Self.text)))
    #expect(!list.contains(ClassicRows.frame(row: 9, panel: Self.text)))
  }

  @Test("Image tiles are 1.17:1 in three columns, 25 pt from the outside edge and 10 pt from the seam")
  func tiles() {
    let first = ClassicTiles.frame(index: 0, panel: Self.images, pinCount: 0)
    #expect(first.minX == 341 && first.minY == 98 && first.height == 111)
    #expect(abs(first.width - 391.0 / 3) < 0.001 && abs(first.width / first.height - 1.17) < 0.01)
    let third = ClassicTiles.frame(index: 2, panel: Self.images, pinCount: 0)
    #expect(abs(third.maxX - (Self.images.maxX - 10)) < 0.001 && third.minY == first.minY)
    #expect(ClassicTiles.frame(index: 3, panel: Self.images, pinCount: 0).minY == 216)
    // Two pins: heading 0, pins 1–2, heading 3, history from 4.
    #expect(ClassicTiles.frame(index: 0, panel: Self.images, pinCount: 2).height == 22)
    #expect(ClassicTiles.frame(index: 1, panel: Self.images, pinCount: 2).minY == 127)
    #expect(ClassicTiles.frame(index: 3, panel: Self.images, pinCount: 2).minY == 245)
    #expect(ClassicTiles.frame(index: 4, panel: Self.images, pinCount: 2).origin == CGPoint(x: 341, y: 274))
  }

  @Test("Tiles are numbered down the rows, then left to right, whatever order Accessibility lists them in")
  func readingOrder() {
    let shown = (0..<7).map { ClassicTiles.frame(index: $0, panel: Self.images, pinCount: 0) }
    #expect(ClassicTiles.readingOrder(shown.reversed()) == shown)
  }

  // MARK: Before a click

  private func refusal(point: CGPoint? = nil, index: Int = 0, slot: Int? = 1, seen: ClickTarget.Seen?) -> String? {
    let row = ClassicRows.frame(row: 0, panel: Self.text)
    return ClickTarget.refusal(at: point ?? row.center, index: index, slot: slot,
                               list: ClassicPanel.textList(in: Self.text), seen: seen)
  }

  @Test("A click needs the right place, the item's own badge and room to move; anything else stops it")
  func clickTarget() {
    let row = ClassicRows.frame(row: 0, panel: Self.text)
    let right = ClickTarget.Seen(index: 0, frame: row, badges: [1])
    #expect(refusal(seen: right) == nil)
    #expect(refusal(seen: nil) != nil)
    #expect(refusal(slot: nil, seen: right) != nil)
    #expect(refusal(seen: .init(index: 1, frame: row, badges: [1])) != nil, "another row")
    #expect(refusal(seen: .init(index: nil, frame: row, badges: [1])) != nil, "a row with no index")
    #expect(refusal(seen: .init(index: 0, frame: row, badges: [2])) != nil, "the right place, another item")
    #expect(refusal(seen: .init(index: 0, frame: row, badges: [])) != nil, "the right place, no badge")
    #expect(refusal(seen: .init(index: 0, frame: row, badges: [1, 2])) != nil, "two badges")
    #expect(refusal(point: CGPoint(x: row.midX, y: row.maxY - 2), seen: right) != nil, "3 px of movement leaves the row")
    #expect(refusal(point: CGPoint(x: Self.text.midX, y: Self.text.minY + 30),
                    seen: .init(index: 0, frame: Self.text, badges: [1])) != nil, "the search field")
  }

  @Test("The old 32 pt model aimed at the search field and at the wrong rows")
  func oldModelIsRefused() {
    let rows = (0..<9).map { ClassicRows.frame(row: $0, panel: Self.text) }
    for row in [0, 5] {
      let point = TextRows.frame(row: row, panel: Self.text).center
      let under = rows.firstIndex { $0.contains(point) }
      let seen = under.map { ClickTarget.Seen(index: $0, frame: rows[$0], badges: [$0 + 1]) }
      #expect(under != row)
      #expect(refusal(point: point, index: row, slot: row + 1, seen: seen) != nil)
    }
  }

  // MARK: What the driver sees

  @Test("The mode comes from the search field; unreadable is unknown, never a guess")
  func panelMode() {
    #expect(OrbitWindows.panels(nil, searchField: .textField).state == .closed)
    #expect(OrbitWindows.panels(Self.frames, searchField: .textField).state == .keyboard)
    #expect(OrbitWindows.panels(Self.frames, searchField: .staticText).state == .hover)
    #expect(OrbitWindows.panels(Self.frames, searchField: nil).state == .openUnknownMode)
  }

  @Test("The preview is the card beside the panels, not a panel, the rail or the shape")
  func preview() {
    let base = [window(2, Self.images), window(3, Self.text), window(1, Self.images.union(Self.text), layer: 25),
                window(4, CGRect(x: 656, y: 0, width: 260, height: 41))]
    func open(_ extra: [WindowInfo]) -> Bool {
      OrbitWindows.previewOpen(in: base + extra, panels: Self.frames, statusLayer: Self.status)
    }
    #expect(!open([]))
    #expect(open([window(5, CGRect(x: 1196, y: 37, width: 388, height: 473))]))
    #expect(open([window(5, CGRect(x: 68, y: 37, width: 248, height: 473))]), "narrowed, on the left")
    #expect(!open([window(5, CGRect(x: 546, y: 83, width: 420, height: 320), layer: 0)]))
    #expect(!OrbitWindows.previewOpen(in: base, panels: nil, statusLayer: Self.status))
  }

  @Test("A Workspace section is one window as wide as both panels; the panels, rail, preview and shape are not")
  func section() {
    let others = [window(2, Self.images), window(3, Self.text), window(1, Self.images.union(Self.text), layer: 25),
                  window(4, CGRect(x: 506, y: 0, width: 500, height: 41)), window(5, CGRect(x: 1196, y: 37, width: 388, height: 473))]
    #expect(!OrbitWindows.sectionOpen(in: others, statusLayer: Self.status))
    #expect(OrbitWindows.sectionOpen(in: [window(6, CGRect(x: 316, y: 37, width: 880, height: 80))], statusLayer: Self.status))
    #expect(OrbitWindows.sectionOpen(in: [window(6, CGRect(x: 516, y: 37, width: 480, height: 390))], statusLayer: Self.status))
  }

  @Test("Only a new 58 pt hint window is a hint; the rail, chips and shape are not")
  func hints() {
    let hint = window(9, CGRect(x: 612, y: 45, width: 288, height: 58), layer: 25)
    let others = [window(6, CGRect(x: 656, y: 0, width: 260, height: 41)), window(7, CGRect(x: 600, y: 0, width: 56, height: 32), layer: 25),
                  window(8, Self.images.union(Self.text), layer: 25)]
    #expect(OrbitWindows.hints(in: others, since: [], statusLayer: Self.status).isEmpty)
    #expect(OrbitWindows.hints(in: others + [hint], since: [], statusLayer: Self.status) == [hint])
    #expect(OrbitWindows.hints(in: others + [hint], since: [9], statusLayer: Self.status).isEmpty)
  }

  // MARK: Pixels

  @Test("Light text is measured as light, against the lightest background; dark text the other way")
  func ink() throws {
    // 90 % panel, 10 % text, and one stray pixel that must not stand for the text.
    let onDark = Array(repeating: 0.01, count: 890) + Array(repeating: 0.30, count: 109) + [1.0]
    let light = try #require(Luminance.ink(row: onDark))
    #expect(light.isLight && light.value == 0.30)
    let onLight = Array(repeating: 0.90, count: 890) + Array(repeating: 0.02, count: 110)
    let dark = try #require(Luminance.ink(row: onLight))
    #expect(!dark.isLight && dark.value == 0.02)
    let strip = Array(repeating: 0.01, count: 90) + Array(repeating: 0.05, count: 10)
    #expect(Luminance.worstBackground(strip, lightText: true) == 0.05)
    #expect(Luminance.worstBackground(strip, lightText: false) == 0.01)
    #expect(Luminance.ink(row: []) == nil)
    let blank = try #require(Luminance.ink(row: Array(repeating: 0.01, count: 100)))
    #expect(PanelLuminance.contrast(blank.value, 0.01) < 4.5, "a row with no text can't pass")
  }

  @Test("The sampled title leaves out the kind icon, the app name and the badge")
  func titleArea() {
    let row = CGRect(x: 10, y: 61, width: 405, height: 43)
    let title = Luminance.title(in: row)
    #expect(row.contains(title) && title.minX >= row.minX + 38 && title.maxX <= row.maxX - 9 - 27 - 8 - 95 && title.width > 150)
  }

  @Test("A tile is a thumbnail only in the driver's own colour, a placeholder only in Orbit's")
  func tileColour() {
    let base = TileColour.distinct([40, 60, 50])
    #expect(base.max()! >= 128 && TileColour.distinct([200, 40, 40]) == [200, 40, 40])
    let expected = TileColour.expected(base: base)
    #expect(TileColour.state(mean: expected, expected: expected) == .thumbnail)
    #expect(TileColour.state(mean: [36, 36, 38], expected: expected) == .placeholder)
    #expect(TileColour.state(mean: [220, 220, 220], expected: expected) == nil && TileColour.state(mean: nil, expected: expected) == nil)
    for low in UInt8(32)...127 {
      let darkest = TileColour.expected(base: TileColour.distinct([low, 32, 32]))
      #expect(TileColour.state(mean: [36, 36, 38], expected: darkest) == .placeholder)
    }
    let tile = CGRect(x: 0, y: 0, width: 130, height: 111)
    let icon = CGRect(x: 56, y: 46, width: 18, height: 18)
    #expect(tile.insetBy(dx: 2, dy: 2).contains(TileColour.sample(in: tile)) && !TileColour.sample(in: tile).intersects(icon))
    let rgba: [UInt8] = [10, 20, 30, 255, 30, 40, 50, 255]
    #expect(TileColour.mean(rgba: rgba, width: 2, height: 1, in: CGRect(x: 0, y: 0, width: 2, height: 1)) == [20, 30, 40])
  }
}

/// The wiring no unit test can drive: every click passes the confirmation first.
@Suite("Confirmed clicks in the driver's source")
struct ConfirmedClickTests {
  @Test("Both kinds of click are sent straight after the target is confirmed, and from nowhere else")
  func confirmedClicks() throws {
    let all = try PrivacyTests.sources("orbit-acceptance")
    for (call, file, confirmation) in [("Input.click(", "Session.swift", "try confirm(clickAim)"),
                                       ("Input.rightClick(", "Slice2Driver.swift", "try confirm(target)")] {
      for (name, text) in all {
        // The status menu's click is aimed at Orbit's own menu bar item, not at a clip.
        let clips = text.replacingOccurrences(of: "Input.click(at: frame.center, movement: .zero, flags: [])", with: "")
        #expect(clips.components(separatedBy: call).count - 1 == (name == file ? 1 : 0), "\(call) in \(name)")
      }
      let text = try #require(all.first { $0.name == file }?.text)
      let before = try #require(text.components(separatedBy: call).first).split(separator: "\n")
      #expect(before.dropLast().last?.trimmingCharacters(in: .whitespaces) == confirmation)
    }
    let menu = try #require(all.first { $0.name == "Slice3Driver.swift" }?.text)
    #expect(menu.components(separatedBy: "Input.click(").count == 2)
    #expect(menu.contains("let item = OrbitMenus.statusItem(pid), let frame = OrbitMenus.frame(item)"))
  }

  @Test("No live code uses the 32 pt rows or square tiles, or reads a quick slot's place from its badge")
  func oldFramesUnused() throws {
    for (name, text) in try PrivacyTests.sources("orbit-acceptance") {
      #expect(!text.contains("TextRows.frame(") && !text.contains("ImageTiles.frame("), "old layout in \(name)")
      #expect(!text.contains("TileImages.") && !text.contains("OrbitWindows.pill"), "old views in \(name)")
    }
  }
}

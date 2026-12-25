import Accelerate
import AppKit
import Metal
import QuartzCore

/// The moving parts of the Agents page over one loop: drawn picture by picture, played by Core Animation into a texture,
/// and in the card between numbers, words and commands. Every agent is made up and nothing comes on the screen.
@main @MainActor
enum AgentLoadingAppProbe {
  static var passed = 0, missed = 0
  static func check(_ ok: Bool, _ what: String, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(what) \(seen())") }
  }
  static func wait(_ done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: 10)
    while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    return done()
  }

  typealias Kind = AgentMotionView.Kind
  static let icons = AgentThinking.allCases.map(Kind.icon), squares = AgentEffect.allCases.map(Kind.square)
  static func name(_ kind: Kind) -> String {
    switch kind { case .icon(let i): "icon " + i.rawValue; case .square(let s): "square " + s.rawValue }
  }

  // MARK: Pictures

  /// How much ink each pixel takes, 0 to 255.
  static func bytes(_ image: CGImage) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: image.width * image.height)
    out.withUnsafeMutableBytes { buffer in
      let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)!
      context.setBlendMode(.copy)
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return out
  }
  static func edge(_ a: [UInt8], _ w: Int) -> UInt8 {
    (0..<w).reduce(0) { max($0, a[$1], a[(w - 1) * w + $1], a[$1 * w], a[$1 * w + w - 1]) }
  }
  static func apart(_ a: [UInt8], _ b: [UInt8]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return .infinity }
    var x = [Float](repeating: 0, count: a.count), y = x, z = x, mean: Float = 0
    vDSP_vfltu8(a, 1, &x, 1, vDSP_Length(a.count))
    vDSP_vfltu8(b, 1, &y, 1, vDSP_Length(b.count))
    vDSP_vsub(x, 1, y, 1, &z, 1, vDSP_Length(a.count))
    vDSP_meamgv(z, 1, &mean, vDSP_Length(a.count))
    return Double(mean)
  }
  /// The middle of all values.
  static func mean(_ a: [UInt8]) -> Double {
    var x = [Float](repeating: 0, count: a.count), mean: Float = 0
    vDSP_vfltu8(a, 1, &x, 1, vDSP_Length(a.count))
    vDSP_meanv(x, 1, &mean, vDSP_Length(a.count))
    return Double(mean)
  }

  static func pictures() {
    for kind in icons + squares {
      for scale in [1.0, 2.0] as [CGFloat] {
        for side in (icons.contains(kind) ? [15, 16, 18, 21] : [44, 48, 64, 104]) as [CGFloat] {
          let what = "\(name(kind)) \(Int(side)) pt \(Int(scale))x"
          guard let loop = AgentMotionPictures(kind, side: side, scale: scale) else { check(false, what); continue }
          let all = loop.drawings.map(bytes), w = Int(side * scale), (across, down) = AgentMotionPictures.margins(kind, side: side, scale: scale)
          check(all.count == AgentMotionPictures.count(kind) && loop.drawings.allSatisfy { $0.width == w - 2 * across && $0.height == w - 2 * down && $0.bitsPerPixel == 8 }, "\(what): pictures of one byte a pixel")
          if icons.contains(kind) { check(all.allSatisfy { edge($0, w) == 0 }, "\(what): nothing on the outermost pixels", all.map { edge($0, w) }.max() ?? 0) }
          // The edge that was left off held nothing, and the rest is as it was drawn.
          let whole = stride(from: 0, to: all.count, by: 5).allSatisfy { i in
            guard let drawn = AgentMotionPictures.draw(kind, side: side, scale: scale, phase: CGFloat(i) / CGFloat(all.count)).map(bytes) else { return false }
            var kept = [UInt8](repeating: 0, count: w * w)
            for y in 0..<(w - 2 * down) { for x in 0..<(w - 2 * across) { kept[(y + down) * w + x + across] = all[i][y * (w - 2 * across) + x] } }
            return kept == drawn
          }
          check(whole, "\(what): nothing is cut off")
          let ink = all.map(mean)
          // Build winds in from nothing, so only its small dots are there at first.
          check((ink.min() ?? 0) > (icons.contains(kind) ? 6 : 1), "\(what): no picture is empty", ink.min() ?? 0)
          let steps = (0..<all.count).map { apart(all[$0], all[($0 + 1) % all.count]) }
          let still = steps.count { $0 < 0.01 }
          // At the smallest sizes one of Dither's few dots can wait a moment.
          check(still <= (kind == .square(.dither) ? 4 : 0), "\(what): each picture differs from the next", still)
          // The step from the last picture to the first is one like the others.
          let rest = steps.dropLast()
          check(steps.last! <= (rest.max() ?? 0) * 1.05 + 0.01, "\(what): the loop joins", (steps.last!, rest.max() ?? 0))
        }
      }
      func at(_ p: CGFloat) -> [UInt8] {
        AgentMotionPictures.draw(kind, side: 104, scale: 2, phase: p).map(bytes) ?? []
      }
      let (start, end) = (at(0), at(0.999999))
      // Signs change in steps, so the last step may lie between them, but it is no bigger than the others.
      let step = apart(start, at(1 / CGFloat(AgentMotionPictures.count(kind))))
      check(apart(start, end) <= step * 0.75, "\(name(kind)): its end is its start", (apart(start, end), step))
    }
  }

  // MARK: Played

  /// Draws a copy of a view's layers with their animations at any moment, with room around it.
  final class Stage {
    static let margin = 12
    let pixels: Int, scale: CGFloat, root = CALayer()
    private let texture: MTLTexture, renderer: CARenderer, device: MTLDevice, queue: MTLCommandQueue
    static let start = 1_000.0
    init?(_ view: AgentMotionView, scale: CGFloat) {
      self.scale = scale
      let side = Int(view.bounds.width * scale) + 2 * Self.margin
      pixels = side
      let kind = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: side, height: side, mipmapped: false)
      kind.usage = [.renderTarget, .shaderRead]
      kind.storageMode = .shared
      guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(), let texture = device.makeTexture(descriptor: kind), let layer = view.layer else { return nil }
      (self.device, self.queue, self.texture) = (device, queue, texture)
      renderer = CARenderer(mtlTexture: texture, options: [kCARendererMetalCommandQueue: queue])
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      root.frame = CGRect(x: 0, y: 0, width: side, height: side)
      let copy = Self.copy(layer)
      copy.anchorPoint = .zero
      copy.position = CGPoint(x: Self.margin, y: Self.margin)
      copy.transform = CATransform3DMakeScale(scale, scale, 1)
      root.addSublayer(copy)
      renderer.layer = root
      renderer.bounds = root.frame
      CATransaction.commit()
      CATransaction.flush()
    }
    private static func copy(_ from: CALayer) -> CALayer {
      let to = CALayer()
      (to.bounds, to.anchorPoint, to.position, to.transform) = (from.bounds, from.anchorPoint, from.position, from.transform)
      (to.contents, to.contentsScale, to.contentsGravity, to.magnificationFilter) = (from.contents, from.contentsScale, from.contentsGravity, from.magnificationFilter)
      (to.backgroundColor, to.masksToBounds, to.opacity, to.isHidden) = (from.backgroundColor, from.masksToBounds, from.opacity, from.isHidden)
      for key in from.animationKeys() ?? [] {
        guard let play = from.animation(forKey: key)?.mutableCopy() as? CAAnimation else { continue }
        play.beginTime = start
        to.add(play, forKey: key)
      }
      from.sublayers?.forEach { to.addSublayer(copy($0)) }
      to.mask = from.mask.map(copy)
      return to
    }
    /// How solid every pixel is at a moment.
    func draw(_ seconds: Double) -> [UInt8] {
      let pass = MTLRenderPassDescriptor()
      pass.colorAttachments[0].texture = texture
      pass.colorAttachments[0].loadAction = .clear
      pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
      pass.colorAttachments[0].storeAction = .store
      if let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) {
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
      }
      renderer.beginFrame(atTime: Self.start + seconds, timeStamp: nil)
      renderer.addUpdate(renderer.bounds)
      renderer.render()
      renderer.endFrame()
      if let buffer = queue.makeCommandBuffer() { buffer.commit(); buffer.waitUntilCompleted() }
      var out = [UInt8](repeating: 0, count: pixels * pixels * 4)
      texture.getBytes(&out, bytesPerRow: pixels * 4, from: MTLRegionMake2D(0, 0, pixels, pixels), mipmapLevel: 0)
      return out.withUnsafeBufferPointer { all in [UInt8](unsafeUninitializedCapacity: pixels * pixels) { to, count in
        every4th(all.baseAddress! + 3, to.baseAddress!, pixels * pixels)
        count = pixels * pixels
      } }
    }
    private func every4th(_ from: UnsafePointer<UInt8>, _ to: UnsafeMutablePointer<UInt8>, _ count: Int) {
      var i = 0
      while i < count { to[i] = from[4 * i]; i += 1 }
    }
  }

  static func played() throws {
    let panel = OrbitPanel.shellWindow(frame: NSRect(x: -30000, y: -30000, width: 200, height: 200))
    panel.orderFrontRegardless() // under the guard, out of sight: Core Animation drops what plays in a window that isn\'t in
    defer { panel.orderOut(nil) }
    AgentMotionView.reduceMotion = { false }
    AgentMotionView.isSeen = { _ in true }
    for kind in icons + squares {
      let icon = icons.contains(kind), side: CGFloat = icon ? 16 : 104
      let view = AgentMotionView(kind)
      view.frame = NSRect(x: 0, y: 0, width: side, height: side)
      panel.contentView?.addSubview(view)
      view.layoutSubtreeIfNeeded()
      view.running = true
      check(wait { AgentLoadingAppProbe.moving(view) > 0 }, "\(name(kind)) plays")
      for scale in [1.0, 2.0] as [CGFloat] {
        let what = "\(name(kind)) played at \(Int(scale))x"
        guard let stage = Stage(view, scale: scale) else { check(false, "\(what): a stage"); continue }
        let loop = AgentMotionPictures.loop(kind), n = 60, w = stage.pixels, m = Stage.margin
        // Between two pictures, never on the moment they change.
        let moments = (0...n).map { (Double($0) + 0.25) / Double(n) * loop }
        let frames = moments.map(stage.draw)
        var out: UInt8 = 0, rim: UInt8 = 0
        for f in frames {
          // Only the room around the box and its first and last pixels.
          for y in 0..<w {
            for x in Array(0...m) + Array((w - m - 1)..<w) {
              for a in [(f[y * w + x], x, y), (f[x * w + y], y, x)] {
                if a.1 < m || a.2 < m || a.1 >= w - m || a.2 >= w - m { out = max(out, a.0) } else { rim = max(rim, a.0) }
              }
            }
          }
        }
        check(out == 0, "\(what): nothing leaves its box", out)
        if icon { check(rim == 0, "\(what): nothing on its outermost pixels", rim) }
        let ink = frames.map { mean($0) * Double(w * w) / Double((w - 2 * m) * (w - 2 * m)) }
        check((ink.min() ?? 0) > (icon ? 6 : 1) && (!icon || ink.max()! < ink.min()! * 1.6), "\(what): there all the time", (ink.min() ?? 0, ink.max() ?? 0))
        check(apart(frames[0], frames[n]) < 0.3, "\(what): the loop joins", apart(frames[0], frames[n]))
        let steps = (0..<n).count { apart(frames[$0], frames[$0 + 1]) > 0.01 }
        check(steps >= n / 2, "\(what): it moves", steps)
        if icon {
          // The planet stands still in the middle.
          let middle = frames.map { $0[(w / 2) * w + w / 2] }
          check(middle.min()! > 200, "\(what): the planet stays in the middle", middle.min()!)
        }
      }
      view.running = false
      check(moving(view) == 0, "\(name(kind)): nothing is left when it stops")
      view.removeFromSuperview()
    }
  }

  /// What each square takes while it plays, and what is left when it has stopped. Twice, because the first time also loads what drawing needs.
  static func memory() {
    let panel = OrbitPanel.shellWindow(frame: NSRect(x: -30000, y: -30000, width: 200, height: 200))
    panel.orderFrontRegardless() // under the guard, out of sight
    defer { panel.orderOut(nil) }
    AgentMotionView.reduceMotion = { false }
    AgentMotionView.isSeen = { _ in true }
    func settle() { CATransaction.flush(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25)) }
    for turn in 1...2 {
      for kind in squares {
        let view = AgentMotionView(kind)
        view.frame = NSRect(x: 0, y: 0, width: 104, height: 104)
        panel.contentView?.addSubview(view)
        view.layoutSubtreeIfNeeded()
        settle()
        let before = footprint()
        view.running = true
        check(wait { moving(view) > 0 }, "\(name(kind)) plays")
        settle()
        let playing = footprint()
        view.running = false
        settle()
        if turn == 2 { print(String(format: "INFO %@ 104 pt: playing takes %.1f MB, %.1f MB is left after it stopped", name(kind), playing - before, footprint() - before)) }
        view.removeFromSuperview()
      }
    }
  }

  /// What the system counts as this program's memory, in MB.
  static func footprint() -> Double {
    var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
    return Double(info.phys_footprint) / 1_048_576
  }

  static func moving(_ view: NSView) -> Int {
    func count(_ layer: CALayer) -> Int { (layer.animationKeys()?.count ?? 0) + ((layer.sublayers ?? []) + [layer.mask].compactMap { $0 }).reduce(0) { $0 + count($1) } }
    return view.layer.map(count) ?? 0
  }

  /// Stopped in the middle of drawing, asleep, Reduce Motion.
  static func rests() {
    let panel = OrbitPanel.shellWindow(frame: NSRect(x: -30000, y: -30000, width: 200, height: 200))
    panel.orderFrontRegardless() // under the guard, out of sight: Core Animation drops what plays in a window that isn\'t in
    defer { panel.orderOut(nil) }
    AgentMotionView.reduceMotion = { false }
    AgentMotionView.isSeen = { _ in true }
    let view = AgentMotionView(.square(.halftone))
    view.frame = NSRect(x: 0, y: 0, width: 104, height: 104)
    panel.contentView?.addSubview(view)
    view.layoutSubtreeIfNeeded()
    view.running = true
    view.running = false
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
    check(moving(view) == 0, "stopped while its pictures are drawn: they never play")
    view.running = true
    for kind in squares { view.kind = kind }
    check(wait { moving(view) > 0 } && moving(view) == 1, "the last choice of many plays, and only that", moving(view))
    let center = NSWorkspace.shared.notificationCenter
    center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    check(!view.isMoving && moving(view) == 0 && !view.isHidden, "asleep: a still picture")
    center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    check(view.isMoving && wait { moving(view) > 0 }, "awake: it goes on")
    AgentMotionView.reduceMotion = { true }
    center.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
    check(!view.isMoving && moving(view) == 0 && !view.isHidden, "Reduce Motion: a still picture")
    AgentMotionView.reduceMotion = { false }
    // Names of an older Orbit.
    let defaults = UserDefaults(suiteName: "orbit-agent-loading-" + UUID().uuidString)!, hub = OrbitWorkspace()
    hub.connect(defaults: defaults)
    for old in ["Dots", "Wave", "Lanes", "nonsense"] { defaults.set(old, forKey: "OrbitAgentEffect"); check(hub.agentEffect == .halftone, "\(old) becomes Halftone") }
    for old in ["Orbits", "Globe", "Ring", "nonsense"] { defaults.set(old, forKey: "OrbitAgentThinking"); check(hub.agentThinking == .orbit, "\(old) becomes Orbit") }
  }

  // MARK: The card

  private actor Source: AgentAdapter, AgentJumping, AgentReplying {
    func open(_ session: AgentSession) async -> Bool { true }
    func bringForward() async -> Bool { true }
    func reply(_ text: String, to session: AgentSession) async -> AgentReply { .sent }
    nonisolated let source = AgentSource.herdr
    private var waiting: [AgentReport]
    init(_ waiting: [AgentReport]) { self.waiting = waiting }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { defer { waiting = [] }; return waiting }
    func close() async {}
  }

  static let now = Date()
  static let numbers = AgentDetails(title: "Rewrite checkout page", project: "storefront", model: "Opus 5.6", action: "Run npm run typecheck",
    input: 59_000, output: 93_000, cache: 17_300_000, context: 252_000, contextUsed: 149_000, rate: 14, turnStarted: Int(now.timeIntervalSince1970) - 116)
  static let few = AgentDetails(title: "Split checkout into steps", project: "storefront", model: "Opus 5.6", action: "Edit PaymentStep.tsx",
    turnStarted: Int(now.timeIntervalSince1970) - 116)
  static func command(_ i: Int, _ text: String, _ ago: Double, _ took: Double?, failed: Bool = false) -> AgentCommand {
    AgentCommand(id: "\(i)", text: text, started: now.addingTimeInterval(-ago), ended: took.map { now.addingTimeInterval($0 - ago) }, failed: failed)
  }
  static let one = [command(4, "npm run typecheck", 12, nil)]
  static let four = [command(1, "git status --short", 88, 1), command(2, "npm install", 80, 29), command(3, "npm run lint", 40, 9, failed: true)] + one
  static let long = Array(four.dropLast()) + [command(5, "cd Packages/ClipCore && swift test --filter Retention --parallel 2>&1 | tee retention.log | tail -40 && git diff --stat", 19, nil)]
  static let done = [command(1, "git status --short", 88, 1), command(2, "npm install --workspaces --include-workspace-root --no-audit --no-fund", 80, 29)]

  static func world(_ details: AgentDetails?, _ commands: [AgentCommand], provider: String = "Claude", state: AgentSession.State = .working) -> OrbitWorkspace {
    let report = AgentReport(provider: provider, key: NativeKey(provider: provider, digest: "1"),
      state: Fact(value: state, source: .herdr, at: now.addingTimeInterval(-116)),
      started: Fact(value: now.addingTimeInterval(-900), source: .herdr, at: now), project: Fact(value: "storefront", source: .herdr, at: now),
      said: AgentSaid(place: "t2", name: "checkout", title: nil, words: "Edit PaymentStep.tsx", ask: nil, progress: nil, jobs: 0, job: nil, since: now.addingTimeInterval(-116)))
    let source = Source([report])
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [source] }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-loading-" + UUID().uuidString)!)
    hub.startDiscovery(pageOpen: { true }, paused: { false })
    hub.pollDiscovery(idle: false)
    check(wait { hub.pollDiscovery(idle: false); return hub.data.sessions.count == 1 }, "one agent")
    guard let s = hub.data.sessions.first else { return hub }
    if let details { hub.agents.record(s, details, at: now) }
    if !commands.isEmpty { _ = hub.agents.record(s.id, commands) }
    return hub
  }

  static let sizes = [NSSize(width: 560, height: 250), NSSize(width: 700, height: 278), NSSize(width: 960, height: 420)]
  static func list(_ hub: OrbitWorkspace, _ size: NSSize) -> AgentDashboardSessions {
    let list = AgentDashboardSessions(hub: hub)
    list.frame = NSRect(origin: .zero, size: size)
    list.update()
    list.layoutSubtreeIfNeeded()
    return list
  }
  static func kept(_ list: AgentCommandList) -> Int { Mirror(reflecting: list).children.first { $0.label == "kept" }?.value as? Int ?? -1 }

  /// The columns with ink in a band of a view, at 1x.
  static func columns(_ view: NSView, _ width: CGFloat, _ band: ClosedRange<Int>) -> [Bool] {
    let was = view.frame
    view.setFrameSize(NSSize(width: width, height: was.height))
    defer { view.frame = was }
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width), pixelsHigh: Int(was.height), bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    view.cacheDisplay(in: view.bounds, to: rep)
    return (0..<Int(width)).map { x in band.contains { y in (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 } }
  }
  /// The widest gap between the first and the last ink.
  static func gap(_ ink: [Bool]) -> Int {
    var best = 0, run = 0
    for i in ink.drop(while: { !$0 }).reversed().drop(while: { !$0 }) { run = i ? 0 : run + 1; best = max(best, run) }
    return best
  }

  static func card() throws {
    AgentConnectSheet.home = .init()
    var table: [String] = []
    for size in sizes {
      for (kind, details) in [("numbers", numbers), ("words", few)] {
        for (label, commands) in [("0", []), ("1", one), ("4", four), ("long", long), ("done", done)] {
          let what = "\(Int(size.width))x\(Int(size.height)) \(kind), commands \(label)"
          let hub = world(details, commands), list = list(hub, size), square = list.square
          let inside = list.inspector.bounds, foot = list.composer?.frame.minY ?? inside.maxY
          let side = square.isHidden ? 0 : square.frame.width
          table.append("\(what): \(Int(side)) pt")
          check(side == 0 || (44...104).contains(side) && square.frame.height == side, "\(what): 44 to 104 pt, or not there", square.frame)
          if side > 0 {
            check(inside.contains(square.frame) && square.frame.maxY <= foot - 6 && square.frame.minY >= 56, "\(what): inside the card, over the reply field", square.frame)
            check(!square.frame.intersects(list.stats.frame) && (list.commands.isHidden || !square.frame.intersects(list.commands.frame)), "\(what): it covers no number, word or command",
                  (square.frame, list.stats.frame, list.commands.frame))
          }
          check(list.commands.isHidden || inside.contains(list.commands.frame) && list.commands.frame.maxY <= foot - 6, "\(what): commands inside the card", list.commands.frame)
          check(list.composer.map { $0.frame == NSRect(x: 15, y: inside.height - 44, width: inside.width - 31, height: 31) } == true, "\(what): the reply field where it was")
          // The same commands with the card's whole width.
          let wide = AgentCommandList(), whole = inside.width - 32
          wide.show(commands, at: now, activity: 0)
          wide.frame = NSRect(x: 0, y: 0, width: whole, height: max(0, inside.height - 52 - list.commands.frame.minY))
          wide.layoutSubtreeIfNeeded()
          if !commands.isEmpty {
            check(list.commands.unseen <= wide.unseen && kept(list.commands) >= kept(wide) && kept(wide) >= 0, "\(what): as much of the commands as without it",
                  (list.commands.unseen, wide.unseen, kept(list.commands), kept(wide)))
            for c in commands where c.ended != nil {
              let needs = (c.text as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)]).width
                + Study.width((c.failed ? "failed" : "ok") + "  " + WatchSession.span(c.ended!.timeIntervalSince(c.started)), .study(10, 500, tabular: true)) + 10
              check(list.commands.frame.width == whole || needs <= list.commands.frame.width, "\(what): \(c.text.prefix(20)) isn't cut for it", (needs, list.commands.frame.width))
            }
          }
          // Words may take a second line, numbers have only one.
          let bands = kind == "numbers" ? [2...45, 64...84] : []
          for band in bands {
            let before = columns(list.stats, whole, band), needs = Int(whole) - gap(before), after = columns(list.stats, list.stats.frame.width, band)
            check(needs + 4 <= Int(list.stats.frame.width), "\(what): room for the row at \(band)", (needs, list.stats.frame.width))
            check(before.count(where: { $0 }) == after.count(where: { $0 }), "\(what): the row at \(band) is whole", (before.count(where: { $0 }), after.count(where: { $0 })))
          }
          list.layoutSubtreeIfNeeded()
          if label != "done" { try save(list, "card-\(kind)-\(label)-\(Int(size.width))") }
          hub.stopDiscovery()
        }
      }
    }
    table.forEach { print("SIDE " + $0) }
    let plain = table.first { $0.hasPrefix("700x278 words, commands 0") }
    check(plain?.hasSuffix(" 104 pt") == true, "with only words the square is 104 pt", plain ?? "")
    check(table.filter { $0.hasPrefix("700x278 numbers") }.allSatisfy { !$0.hasSuffix(" 0 pt") }, "beside numbers at the notch's size there is room", table.filter { $0.hasPrefix("700x278 numbers") })
    check(table.filter { $0.contains("numbers, commands 4") }.allSatisfy { !$0.hasSuffix(" 104 pt") || $0.hasPrefix("960") }, "smaller beside numbers")

    // Beside each other in every card, also with longer numbers.
    for size in sizes {
      for (label, cache, input) in [("17.3M", 17_300_000, 59_000), ("117.3M", 117_300_000, 159_000)] {
        var more = numbers
        (more.cache, more.input) = (cache, input)
        let hub = world(more, []), list = list(hub, size), width = list.stats.frame.width
        let last = Study.width("Context", .study(11.25, 500)) + 5 + Study.width("252K", .study(11.25, 600))
        let ink = columns(list.stats, width, 64...84), from = Int(width - last)
        check(!ink[(from - 9)...(from - 2)].contains(true) && ink[..<(from - 9)].contains(true), "\(Int(size.width)), cache \(label): clear of Context",
              ink[(from - 20)...from].map { $0 ? "x" : "." }.joined())
        try save(list, "row-\(label)-\(Int(size.width))")
        hub.stopDiscovery()
      }
    }

    // Where it has no place.
    var steps = few
    (steps.plan, steps.completed) = (["Read", "Write", "Check"], 1)
    let planned = world(steps, []), page = list(planned, sizes[1])
    check(!page.square.isHidden, "a plan leaves it beside the words")
    page.toggle.run?()
    page.layoutSubtreeIfNeeded()
    check(page.square.isHidden && !page.plan.isHidden, "under the open plan it isn't there")
    planned.stopDiscovery()
    for state in [AgentSession.State.waiting, .yourTurn, .running] {
      let hub = world(nil, [], state: state), page = list(hub, sizes[1])
      check(page.square.isHidden && page.stats.frame.width == page.inspector.frame.width - 32, "\(state): no square, and the words have the whole width")
      hub.stopDiscovery()
    }
    // A rate that comes and goes doesn't make it breathe.
    let hub = world(numbers, four), calm = list(hub, sizes[1]), s = hub.data.sessions[0]
    var seen: [CGFloat] = []
    for rate in [9, 117, 9, nil, 14, 2, nil] as [Double?] {
      var next = numbers
      next.rate = rate
      hub.agents.record(s, next, at: Date())
      calm.update()
      calm.layoutSubtreeIfNeeded()
      seen.append(calm.square.frame.width)
    }
    check(Set(seen.dropFirst()).count == 1, "its size stays while a number changes", seen)
    hub.stopDiscovery()
  }

  /// The settings: every square and icon by name, moving, and one click away from the open card.
  static func choice() throws {
    AgentConnectSheet.home = .init()
    AgentMotionView.reduceMotion = { false }
    AgentMotionView.isSeen = { _ in true }
    let hub = world(few, []), page = list(hub, sizes[1])
    var told = 0
    hub.onChange = { _ in told += 1; page.update(); page.layoutSubtreeIfNeeded() }
    check(hub.agentEffect == .halftone && page.square.kind == .square(.halftone), "Halftone for everyone who hasn't chosen")
    let panel = OrbitPanel.shellWindow(frame: NSRect(x: -30000, y: -30000, width: 728, height: 700))
    panel.orderFrontRegardless() // under the guard, out of sight: Core Animation drops what plays in a window that isn\'t in
    defer { panel.orderOut(nil) }
    for width in [728.0, 480] as [CGFloat] {
      let card = AgentLookSettings(hub: hub, width: width), group = card.groups[1], what = "settings \(Int(width)) pt"
      panel.contentView?.addSubview(card)
      card.layoutSubtreeIfNeeded()
      check(group.tiles.map(\.title) == ["Halftone", "ASCII", "Blocks", "Dither", "Letters", "Rain", "Build", "Ripple", "Orbits", "Moon", "Drape"], "\(what): eleven by name", group.tiles.map(\.title))
      check(card.groups[2].tiles.map(\.title) == ["Orbit", "Two moons", "System"], "\(what): three icons by name")
      for group in card.groups {
        for (i, tile) in group.tiles.enumerated() {
          tile.layoutSubtreeIfNeeded()
          check(group.bounds.contains(tile.frame) && !group.tiles.dropFirst(i + 1).contains { $0.frame.intersects(tile.frame) }, "\(what): \(tile.title) has a place of its own", tile.frame)
          for part in descendants(tile).compactMap({ $0 as? AgentMotionView }) {
            check(part.superview?.bounds.contains(part.frame) == true && part.frame.height >= 21, "\(what): \(tile.title)'s picture is whole", part.frame)
            check(part.isMoving && wait { moving(part) > 0 }, "\(what): \(tile.title)'s picture moves")
          }
        }
      }
      let groups = card.groups.map(\.frame)
      check(zip(groups, groups.dropFirst()).allSatisfy { $0.maxY < $1.minY } && card.bounds.contains(groups.last!), "\(what): the groups stand under each other", groups)
      check(!card.square.frame.intersects(card.icon.frame) && card.session.bounds.contains(card.square.frame), "\(what): the sample card has room for both")
      // The last one first, so that each press changes something.
      for (i, effect) in AgentEffect.allCases.enumerated().reversed() {
        let before = told, tile = group.tiles[i]
        _ = tile.sendAction(tile.action, to: tile.target)
        check(told == before + 1, "\(what): \(effect.rawValue) is told once", told - before)
        check(page.square.kind == .square(effect) && card.square.kind == .square(effect) && !page.square.isHidden, "\(what): a click on \(effect.rawValue) changes the open card at once")
        check(group.tiles.filter(\.chosen).map(\.title) == [effect.rawValue], "\(what): only \(effect.rawValue) is marked")
        let next = OrbitWorkspace()
        next.connect(defaults: hub.defaults!)
        check(next.agentEffect == effect, "\(what): \(effect.rawValue) stays after a restart")
      }
      // Down is the row below, right the next one.
      group.tiles[0].keyDown(with: key(125))
      check(hub.agentEffect == .dither, "\(what): down", hub.agentEffect)
      group.tiles[3].keyDown(with: key(124))
      check(hub.agentEffect == .letters, "\(what): right", hub.agentEffect)
      group.tiles[4].keyDown(with: key(126))
      check(hub.agentEffect == .ascii, "\(what): up", hub.agentEffect)
      card.removeFromSuperview()
      check(descendants(card).compactMap { $0 as? AgentMotionView }.allSatisfy { !$0.isMoving && moving($0) == 0 }, "\(what): closed, nothing moves")
      let ground = NotchDrawing { rect in LibraryPalette.settingsCard.setFill(); rect.fill() }
      ground.frame = card.bounds.insetBy(dx: -16, dy: -16)
      ground.setBoundsOrigin(.zero)
      card.setFrameOrigin(NSPoint(x: 16, y: 16))
      ground.addSubview(card)
      try save(ground, "settings-\(Int(width))")
      card.removeFromSuperview()
    }
    // In the Settings window the card lies in a scroll view: only the samples in view move, and others when they come.
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 200)), long = AgentLookSettings(hub: hub, width: 480)
    scroll.documentView = long
    panel.contentView?.addSubview(scroll)
    panel.contentView?.layoutSubtreeIfNeeded()
    let samples = descendants(long).compactMap { $0 as? AgentMotionView }
    func right() -> Bool { samples.allSatisfy { $0.isMoving == !$0.visibleRect.isEmpty } }
    check(samples.count == 16 && wait(right) && samples.contains(where: \.isMoving) && samples.contains { !$0.isMoving }, "settings: only the samples in view move", samples.count(where: \.isMoving))
    let first = Set(samples.filter(\.isMoving).map(ObjectIdentifier.init))
    long.scroll(NSPoint(x: 0, y: long.bounds.maxY - 200))
    scroll.reflectScrolledClipView(scroll.contentView)
    check(wait(right) && samples.contains(where: \.isMoving) && first != Set(samples.filter(\.isMoving).map(ObjectIdentifier.init)), "settings: after scrolling, the others do", samples.count(where: \.isMoving))
    scroll.removeFromSuperview()
    // An older Orbit left its name behind.
    for old in ["Dots", "Wave", "Lanes"] {
      hub.defaults?.set(old, forKey: "OrbitAgentEffect")
      let card = AgentLookSettings(hub: hub, width: 728)
      page.update()
      check(card.groups[1].tiles.filter(\.chosen).map(\.title) == ["Halftone"] && page.square.kind == .square(.halftone), "\(old) was saved: Halftone, on the card and in the settings")
    }
    hub.stopDiscovery()
  }
  static func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
  static func key(_ code: UInt16) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                     characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
  }

  static func look() throws {
    AgentConnectSheet.home = .init()
    let hub = world(few, [one[0], done[0]]), page = list(hub, sizes[1])
    for effect in AgentEffect.allCases {
      hub.agentEffect = effect
      for (i, phase) in [0.1, 0.45, 0.75].enumerated() {
        AgentMotionView.stillPhase = phase
        hub.agentThinking = AgentThinking.allCases[i]
        // Another kind first: the same one is not drawn again.
        page.square.kind = .square(effect == .ascii ? .blocks : .ascii)
        page.update()
        page.layoutSubtreeIfNeeded()
        try save(page.inspector, "in-card-\(effect.rawValue)-\(i + 1)")
        for (kind, side) in [(Kind.square(effect), 104.0), (.icon(AgentThinking.allCases[i]), 18.0)] as [(Kind, CGFloat)] {
          let view = AgentMotionView(kind)
          view.frame = NSRect(x: 0, y: 0, width: side, height: side)
          view.layoutSubtreeIfNeeded()
          view.running = true
          try save(view, "\(name(kind))-\(phase)")
        }
      }
    }
    for icon in AgentThinking.allCases {
      for phase in [0.1, 0.45, 0.75] {
        AgentMotionView.stillPhase = phase
        let view = AgentMotionView(.icon(icon))
        view.frame = NSRect(x: 0, y: 0, width: 18, height: 18)
        view.layoutSubtreeIfNeeded()
        view.running = true
        try save(view, "icon \(icon.rawValue)-\(phase)")
      }
    }
    AgentMotionView.stillPhase = 0.3
    hub.stopDiscovery()
  }

  static func save(_ view: NSView, _ name: String) throws {
    let folder = FileManager.default.currentDirectoryPath + "/pictures", size = view.bounds.size
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw CocoaError(.fileWriteUnknown) }
    rep.size = size
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    NSColor.black.setFill()
    NSRect(origin: .zero, size: size).fill()
    NSGraphicsContext.restoreGraphicsState()
    view.cacheDisplay(in: view.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try png.write(to: URL(fileURLWithPath: folder + "/\(name).png"))
  }

  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    NSApp.appearance = NSAppearance(named: .darkAqua)
    LibraryWindow.benchOffscreen = true
    setvbuf(stdout, nil, _IOLBF, 0)
    guard let folder = ProcessInfo.processInfo.environment["TMPDIR"], chdir(folder) == 0 else { throw CocoaError(.fileNoSuchFile) }
    for (name, run) in [("memory", memory), ("pictures", pictures), ("played", played), ("rests", rests), ("card", card), ("choice", choice), ("look", look)] as [(String, () throws -> Void)] {
      let (p, m) = (passed, missed)
      try run()
      print("PART \(name): \(passed - p) passed, \(missed - m) missed")
    }
    print("PICTURES " + FileManager.default.currentDirectoryPath + "/pictures")
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS Loading animations of the Agents page")
  }
}

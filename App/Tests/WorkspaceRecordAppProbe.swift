import Foundation

@main
@MainActor
enum WorkspaceRecordAppProbe {
  static func main() throws {
    var record = WorkspaceRecord()
    record.add("a", to: record.current!.id)
    record.add("a", to: record.current!.id)
    record.add("a", to: nil)
    record.add("b", to: nil)
    record.advance("a", delivered: false)
    record.advance("b", delivered: true)
    precondition(record.queue == ["a", "b"] && record.current!.ids == ["a"])
    record.advance("a", delivered: true)
    precondition(record.queue == ["b"])
    record.forget(["a", "b"])
    precondition(record.current!.ids.isEmpty && record.queue.isEmpty)
    var edits = record
    edits.queue = ["first", "second", "third"]
    edits.moveQueueItem(from: 0, before: 3)
    precondition(edits.queue == ["second", "third", "first"])
    edits.moveQueueItem(from: 2, before: 0)
    precondition(edits.queue == ["first", "second", "third"])
    let a = edits.current!.id, b = UUID()
    edits.add("item", to: a)
    edits.moveItem("item", from: a, to: b)
    precondition(edits.current?.ids == ["item"])
    edits.shelves.append(Shelf(id: b, group: "Work", name: "Review"))
    edits.moveItem("item", from: a, to: b)
    precondition(edits.current?.ids == [] && edits.shelves.last?.ids == ["item"])
    edits.widgetOrder = Array(WorkspaceWidget.allCases.reversed())
    let saved = try JSONEncoder().encode(edits)
    let decoded = try JSONDecoder().decode(WorkspaceRecord.self, from: saved)
    precondition(decoded.widgetOrder == edits.widgetOrder)
    let now = Date()
    var task = WatchSession(app: "Test", bundle: "test", agent: "Agent", started: now, resumed: now)
    task.change(to: .paused, at: now + 4)
    task.change(to: .running, at: now + 24)
    task.percent = 100
    record.sessions = [task]
    precondition(record.featured?.id == task.id && task.finished == nil)
    task.change(to: .success, at: now + 26)
    record.sessions[0] = task
    precondition(task.elapsed(at: now + 100) == 6 && record.featured == nil)
    let restored = try JSONDecoder().decode(WorkspaceRecord.self, from: JSONEncoder().encode(record))
    precondition(restored.sessions.first?.id == task.id)
    try verifyLastSection(running: [
      WatchSession(app: "Test", bundle: "test", agent: "Agent", started: now, resumed: now),
      WatchSession(app: "Timer", bundle: "test", agent: nil, started: now, resumed: now),
    ])
    func shakes(_ points: [Int], level: ShakeLevel = .firm, interval: Double = 0.08) -> Int {
      var shake = ShelfShake()
      return points.enumerated().filter { i, x in
        shake.moved(CGPoint(x: x, y: 100), at: Double(i) * interval, level: level)
      }.count
    }
    let zig = [0,25,110,15,110,15,110,15,110]
    precondition(shakes(zig) == 1 && shakes(zig, level: .off) == 0)
    precondition(shakes(zig, interval: 0.4) == 0)
    precondition(shakes([0,100,200,300,400,500,600,700]) == 0)
    precondition(shakes([0,25,60,25,60,25,60,25]) == 0)
    print("Workspace references, delivery, watch timing, last section, persistence and shake checks passed")
  }

  /// Hovering opens the section the person last opened: `OrbitWorkspace.lastSection`.
  private static func verifyLastSection(running: [WatchSession]) throws {
    typealias Section = WorkspaceNotch.Destination
    let suite = "OrbitLastSection." + UUID().uuidString, key = "OrbitNotchSection"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    func launch() -> OrbitWorkspace {
      let hub = OrbitWorkspace()
      hub.connect(defaults: defaults)
      return hub
    }
    // Workspace until the person opens something, whatever runs.
    let hub = launch()
    precondition(hub.lastSection == .home && defaults.object(forKey: key) == nil)
    hub.update(activity: true) { $0.sessions = running }
    precondition(hub.lastSection == .home && defaults.object(forKey: key) == nil)
    // Every section comes back after a relaunch, by its name alone.
    precondition(Section.all.count == 7 && Set(Section.all.map(\.saved)).count == 7)
    for section in Section.all.reversed() {
      hub.openedSection(section)
      precondition(hub.lastSection == section && launch().lastSection == section)
      precondition(defaults.string(forKey: key) == section.saved)
    }
    // It stays out of the workspace record, which an older Orbit reads.
    let bytes = defaults.data(forKey: "OrbitWorkspace.v1")!
    let fields = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
    precondition(Set(fields.keys).isSubset(of: ["widgetOrder", "shelves", "selected", "queue", "sessions", "shake"]))
    // A name this Orbit doesn't know, or a value of another kind.
    for value in ["", "Agents", "later-section", 7, ["agents"]] as [Any] {
      defaults.set(value, forKey: key)
      precondition(launch().lastSection == .home)
    }
  }
}

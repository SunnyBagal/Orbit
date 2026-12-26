import AppKit
import ClipCore

/// The saved record of shelves, queue and watches, when a part of it can't be read: a name that only a
/// newer version knows, or something broken. Opened, then changed once, as any click does.
/// Made-up records in made-up defaults.
@main @MainActor
enum UnreadableRecordAppProbe {
  static let key = "OrbitWorkspace.v1"
  static var checks = 0, failed = 0
  static func check(_ ok: Bool, _ name: String) {
    checks += 1
    if !ok { failed += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)")
  }

  typealias Fields = [String: Any]

  static func withDefaults(_ body: (UserDefaults, String) throws -> Void) rethrows {
    let suite = "orbit-unreadable-record-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    try body(defaults, suite)
  }

  static func open(_ defaults: UserDefaults) -> OrbitWorkspace {
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [] }, usage: nil)
    hub.connect(defaults: defaults)
    return hub
  }

  /// How often these bytes are in the defaults, under any key but the record's own.
  static func copies(of bytes: Data, _ defaults: UserDefaults, _ suite: String) -> Int {
    (defaults.persistentDomain(forName: suite) ?? [:]).count { $0.key != key && $0.value as? Data == bytes }
  }

  /// Two shelves with clips, a queue, a finished watch with two marks, an order and a shake level.
  static func record() throws -> Fields {
    var record = WorkspaceRecord()
    record.widgetOrder = [.agents, .shelf]
    record.shelves = [Shelf(id: UUID(), tint: .mint, group: "Personal", name: "One", ids: ["a", "b"]),
                      Shelf(id: UUID(), tint: .pink, group: "Work", name: "Two", ids: ["c"])]
    record.selected = record.shelves[1].id
    record.queue = ["d", "e"]
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var watch = WatchSession(app: "Example", bundle: "com.example.app", agent: nil, started: start, resumed: start)
    watch.change(to: .paused, at: start + 5)
    watch.change(to: .success, at: start + 9)
    record.sessions = [watch]
    record.shake = .firm
    return try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as! Fields
  }

  static func changed(_ list: String, _ index: Int, _ edit: @escaping (inout Fields) -> Void) -> (inout Fields) -> Void {
    { fields in
      var all = fields[list] as! [Any], one = all[index] as! Fields
      edit(&one)
      all[index] = one
      fields[list] = all
    }
  }

  static func verify() throws {
    // One part can't be read. Everything else stays, also after a change and in the next launch.
    let parts: [(String, shelves: [[String]], (inout Fields) -> Void)] = [
      ("a widget with an unknown name", [["a", "b"], ["c"]], { $0["widgetOrder"] = ["Agents", "Later", "Shelf"] }),
      ("a widget order that isn't a list", [["a", "b"], ["c"]], { $0["widgetOrder"] = 7 }),
      ("an unknown shake level", [["a", "b"], ["c"]], { $0["shake"] = "Later" }),
      ("a broken selection", [["a", "b"], ["c"]], { $0["selected"] = "not an id" }),
      ("a shelf of an unknown colour", [["a", "b"], ["c"]], changed("shelves", 0) { $0["tint"] = "Later" }),
      ("a shelf without a name", [["a", "b"], ["c"]], changed("shelves", 0) { $0["name"] = nil }),
      ("a shelf without its list of clips", [[], ["c"]], changed("shelves", 0) { $0["ids"] = nil }),
      ("a shelf with one broken clip", [["a"], ["c"]], changed("shelves", 0) { $0["ids"] = ["a", 7] }),
      ("a shelf that isn't one", [["c"]], { $0["shelves"] = [7, ($0["shelves"] as! [Any])[1]] }),
      ("a watch in an unknown state", [["a", "b"], ["c"]], changed("sessions", 0) { $0["state"] = "Later" }),
      ("a watch without a start", [["a", "b"], ["c"]], changed("sessions", 0) { $0["started"] = nil }),
      ("a mark in an unknown state", [["a", "b"], ["c"]], changed("sessions", 0) { $0["log"] = [["state": "Later", "date": 1.0], ["state": "Paused", "date": 2.0]] }),
    ]
    for (name, shelves, edit) in parts {
      try withDefaults { defaults, suite in
        var fields = try record()
        edit(&fields)
        let bytes = try JSONSerialization.data(withJSONObject: fields)
        defaults.set(bytes, forKey: key)
        let hub = open(defaults)
        check(hub.data.shelves.map(\.ids) == shelves && hub.data.queue == ["d", "e"], "\(name): the shelves and the queue are there")
        hub.update { $0.queue.append("f") }
        let next = open(defaults).data
        check(next.shelves.map(\.ids) == shelves && next.queue == ["d", "e", "f"], "\(name): and after a change and a new start")
        check(copies(of: bytes, defaults, suite) == 1, "\(name): what was there before is kept, once")
        if name.hasPrefix("a mark") {
          check(next.sessions.first?.log?.map(\.state) == [.paused], "\(name): the watch stays, with its other mark")
        }
        if name.hasPrefix("a widget with") { check(next.widgetOrder == [.agents, .shelf], "\(name): the others keep their order") }
      }
    }

    // Nothing can be read. The old bytes stay, and those of an earlier time too.
    withDefaults { defaults, suite in
      let first = Data("not a record".utf8), second = Data("[\"another\"]".utf8)
      for bytes in [first, second, first] {
        defaults.set(bytes, forKey: key)
        let hub = open(defaults)
        check(copies(of: bytes, defaults, suite) == 1, "an unreadable record is kept before anything is saved")
        hub.update { $0.queue = ["f"] }
        check(open(defaults).data.queue == ["f"], "and a new one begins")
      }
      check(copies(of: first, defaults, suite) == 1 && copies(of: second, defaults, suite) == 1, "both are kept, each once")
    }

    // Control: a whole record comes back as it was, and nothing is kept beside it.
    try withDefaults { defaults, suite in
      let bytes = try JSONSerialization.data(withJSONObject: record())
      defaults.set(bytes, forKey: key)
      let data = open(defaults).data
      check(data.shelves.map(\.ids) == [["a", "b"], ["c"]] && data.shelves.map(\.tint) == [.mint, .pink] && data.shelves.map(\.name) == ["One", "Two"]
        && data.current?.name == "Two" && data.queue == ["d", "e"] && data.shake == .firm && data.widgetOrder == [.agents, .shelf]
        && data.sessions.first?.state == .success && data.sessions.first?.accumulated == 5 && data.sessions.first?.log?.count == 2,
        "control: a whole record is read whole")
      check(copies(of: bytes, defaults, suite) == 0, "control: and not kept twice")
    }
  }

  static func main() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try verify() } catch { print("FAIL UnreadableRecordAppProbe \(type(of: error))"); exit(1) }
    guard failed == 0 else { print("FAIL UnreadableRecordAppProbe: \(failed) of \(checks) checks"); exit(1) }
    print("PASS UnreadableRecordAppProbe: \(checks) checks")
  }
}

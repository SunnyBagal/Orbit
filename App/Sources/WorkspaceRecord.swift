import CoreGraphics
import Foundation

enum WorkspaceTool: String, CaseIterable {
  case shelves = "Collections", queue = "Pins & Queue", activity = "Live Activity", agents = "Agents", calendar = "Calendar"

  var symbol: String {
    switch self {
    case .shelves: "tray.2"
    case .queue: "list.number"
    case .activity: "waveform.path.ecg"
    case .agents: "terminal"
    case .calendar: "calendar"
    }
  }
}

enum ShakeLevel: String, CaseIterable, Codable {
  case off = "Off", gentle = "Gentle", normal = "Normal", firm = "Firm"
}

/// Ignore the initial pickup. Count alternating, substantial strokes on a single axis.
struct ShelfShake {
  private var pickup: CGPoint?
  private var armed = false
  private var origin = CGPoint.zero
  private var extreme = CGPoint.zero
  private var horizontal = true
  private var direction: CGFloat = 0
  private var turns = 0
  private var began = 0.0
  private var last = 0.0
  private var fired = false

  mutating func moved(_ p: CGPoint, at t: Double, level: ShakeLevel) -> Bool {
    guard !fired, level != .off else { return false }
    let distance: CGFloat = level == .firm ? 65 : (level == .gentle ? 23 : 40)
    if pickup == nil || t - last > 0.32 || t - began > 1.15 {
      self = ShelfShake()
      pickup = p
      began = t
    }
    last = t
    if !armed, let start = pickup {
      guard hypot(p.x - start.x, p.y - start.y) >= 18 else { return false }
      armed = true
      origin = p
      extreme = p
      return false
    }
    if direction == 0 {
      let dx = p.x - origin.x, dy = p.y - origin.y
      guard max(abs(dx), abs(dy)) >= distance else { return false }
      horizontal = abs(dx) > abs(dy)
      direction = (horizontal ? dx : dy) > 0 ? 1 : -1
      extreme = p
      return false
    }
    let delta = horizontal ? p.x - extreme.x : p.y - extreme.y
    if delta * direction > 0 { extreme = p }
    if delta * direction <= -distance {
      direction = -direction
      extreme = p
      turns += 1
    }
    let drift = horizontal ? p.y - origin.y : p.x - origin.x
    if abs(drift) > distance * 2.5 { self = ShelfShake(); return false }
    fired = turns >= (level == .firm ? 4 : 3) && t - began >= 0.20
    return fired
  }
}

enum ShelfTint: String, CaseIterable, Codable {
  case blue = "Blue", mint = "Mint", orange = "Orange", pink = "Pink", purple = "Purple", lemon = "Lemon"
}

struct Shelf: Codable, Identifiable {
  let id: UUID
  var tint: ShelfTint?
  /// How the shelf looks when it floats: a small pile, or its clips side by side.
  var asGrid: Bool?
  var group: String
  var name: String
  var ids: [String] = []
  var label: String { "\(group) / \(name)" }
}

struct WatchSession: Codable, Identifiable {
  enum State: String, Codable {
    case running = "Watching", paused = "Paused", attention = "Needs attention"
    case stopped = "Stopped", ended = "App closed", success = "Succeeded", failure = "Failed"
  }
  /// One state change, with no detail beyond the state itself.
  struct Mark: Codable {
    /// Nil stands for the start of the session.
    let state: State?
    let date: Date
    var title: String {
      switch state {
      case nil: "Started watching"
      case .running: "Resumed"
      case .paused: "Paused"
      case .attention: "Asked for review"
      case .stopped: "Stopped"
      case .ended: "App closed"
      case .success: "Completed"
      case .failure: "Failed"
      }
    }
  }
  var log: [Mark]?
  var id = UUID()
  let app: String
  let bundle: String
  let agent: String?
  let started: Date
  var resumed: Date?
  var accumulated: TimeInterval = 0
  var finished: Date?
  var state: State = .running
  var signalUnavailable: Bool?
  var percent: Int?
  var lastSignal: Date?

  func elapsed(at now: Date) -> TimeInterval {
    accumulated + (resumed.map { max(0, now.timeIntervalSince($0)) } ?? 0)
  }

  mutating func change(to next: State, at now: Date) {
    guard finished == nil else { return }
    accumulated = elapsed(at: now)
    if next != state { log = Array(((log ?? []) + [Mark(state: next, date: now)]).suffix(24)) }
    state = next
    switch next {
    case .paused: resumed = nil
    case .running, .attention: resumed = now
    default: finished = now; resumed = nil
    }
  }

  var duration: String {
    let n = Int(elapsed(at: Date()))
    return String(format: "%02d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
  }
}

/// Only references to history items live here. No titles, representations or file paths.
struct WorkspaceRecord: Codable {
  var widgetOrder: [WorkspaceWidget]?
  var shelves = [Shelf(id: UUID(), group: "Personal", name: "Inbox")]
  var selected: UUID?
  var queue: [String] = []
  var sessions: [WatchSession] = []
  var shake = ShakeLevel.normal

  /// Collections in the order they were first used.
  var groups: [String] {
    var seen = Set<String>()
    return shelves.map(\.group).filter { seen.insert($0).inserted }
  }

  var current: Shelf? { shelves.first { $0.id == selected } ?? shelves.first }
  var featured: WatchSession? {
    sessions.first { $0.state == .attention } ?? sessions.first { $0.state == .running }
  }

  mutating func add(_ id: String, to shelf: UUID?) {
    if let shelf {
      guard let i = shelves.firstIndex(where: { $0.id == shelf }), !shelves[i].ids.contains(id) else { return }
      shelves[i].ids.append(id)
    } else if !queue.contains(id) {
      queue.append(id)
    }
  }

  mutating func moveQueueItem(from index: Int, before target: Int) {
    guard queue.indices.contains(index), (0...queue.count).contains(target) else { return }
    let item = queue.remove(at: index)
    queue.insert(item, at: target > index ? target - 1 : target)
  }

  mutating func moveItem(_ id: String, from source: UUID, to destination: UUID) {
    guard source != destination, shelves.contains(where: { $0.id == destination }),
          let i = shelves.firstIndex(where: { $0.id == source }), shelves[i].ids.contains(id) else { return }
    add(id, to: destination)
    shelves[i].ids.removeAll { $0 == id }
  }

  mutating func forget(_ ids: Set<String>) {
    queue.removeAll { ids.contains($0) }
    for i in shelves.indices { shelves[i].ids.removeAll { ids.contains($0) } }
  }

  /// Clips that became another clip leave their places to it. It keeps its own place where it has one.
  mutating func join(_ clips: [String: String]) {
    queue = Self.joined(queue, clips)
    for i in shelves.indices { shelves[i].ids = Self.joined(shelves[i].ids, clips) }
  }

  static func joined(_ ids: [String], _ clips: [String: String]) -> [String] {
    var seen = Set<String>()
    return ids.filter { clips[$0].map { !ids.contains($0) } ?? true }.map { clips[$0] ?? $0 }.filter { seen.insert($0).inserted }
  }

  mutating func advance(_ id: String, delivered: Bool) {
    if delivered && queue.first == id { queue.removeFirst() }
  }
}

enum WorkspaceWidget: String, Codable, CaseIterable {
  case calendar = "Calendar", clipboard = "Clipboard", shelf = "Shelf", agents = "Agents"
}

// MARK: Reading a saved record

/// What couldn't be read of a saved record: how many of each kind, never what they held.
/// Used by one decoder, on one thread.
final class UnreadParts: @unchecked Sendable {
  static let key = CodingUserInfoKey(rawValue: "OrbitUnreadParts")!
  private(set) var kinds: [String: Int] = [:]
  func add(_ kind: String) { kinds[kind, default: 0] += 1 }
}

private extension Decoder {
  func missed(_ kind: String) { (userInfo[UnreadParts.key] as? UnreadParts)?.add(kind) }
}

/// Reads a value, or notes that it can't be read. A name that only a newer version knows counts as that.
private struct Part<Value: Decodable>: Decodable {
  let value: Value?
  init(from decoder: any Decoder) throws {
    value = try? Value(from: decoder)
    if value == nil { decoder.missed("\(Value.self)") }
  }
}

/// A list without the elements that can't be read.
private struct Parts<Value: Decodable>: Decodable {
  var values: [Value] = []
  init(from decoder: any Decoder) throws {
    if let list = try? [Part<Value>](from: decoder) {
      values = list.compactMap(\.value)
    } else {
      decoder.missed("list of \(Value.self)")
    }
  }
}

// Each part is read by itself, so that one that can't be read never costs the shelves and the queue.
extension WorkspaceRecord {
  init(from decoder: any Decoder) throws {
    let box = try decoder.container(keyedBy: CodingKeys.self)
    widgetOrder = try box.decodeIfPresent(Parts<WorkspaceWidget>.self, forKey: .widgetOrder)?.values
    if let saved = try box.decodeIfPresent(Parts<Shelf>.self, forKey: .shelves)?.values {
      if !saved.isEmpty { shelves = saved }
    } else {
      decoder.missed("shelves")
    }
    selected = try box.decodeIfPresent(Part<UUID>.self, forKey: .selected)?.value
    if let saved = try box.decodeIfPresent(Parts<String>.self, forKey: .queue)?.values { queue = saved } else { decoder.missed("queue") }
    sessions = try box.decodeIfPresent(Parts<WatchSession>.self, forKey: .sessions)?.values ?? []
    shake = try box.decodeIfPresent(Part<ShakeLevel>.self, forKey: .shake)?.value ?? .normal
  }
}

extension Shelf {
  /// Its clips matter most: a shelf without a name or a colour that can be read still holds them.
  init(from decoder: any Decoder) throws {
    let box = try decoder.container(keyedBy: CodingKeys.self)
    func part<Value: Decodable>(_ key: CodingKeys, _: Value.Type = Value.self) throws -> Value? {
      guard let part = try box.decodeIfPresent(Part<Value>.self, forKey: key) else {
        decoder.missed("shelf without \(key.stringValue)")
        return nil
      }
      return part.value
    }
    id = try part(.id) ?? UUID()
    tint = try box.decodeIfPresent(Part<ShelfTint>.self, forKey: .tint)?.value
    asGrid = try box.decodeIfPresent(Part<Bool>.self, forKey: .asGrid)?.value
    group = try part(.group) ?? "Personal"
    name = try part(.name) ?? "Shelf"
    let clips = try box.decodeIfPresent(Parts<String>.self, forKey: .ids)
    if clips == nil { decoder.missed("shelf without ids") }
    ids = clips?.values ?? []
  }
}

extension WatchSession {
  /// Only its marks can be left out one by one. A watch without its app, times or state isn't one.
  init(from decoder: any Decoder) throws {
    let box = try decoder.container(keyedBy: CodingKeys.self)
    id = try box.decode(UUID.self, forKey: .id)
    app = try box.decode(String.self, forKey: .app)
    bundle = try box.decode(String.self, forKey: .bundle)
    agent = try box.decodeIfPresent(String.self, forKey: .agent)
    started = try box.decode(Date.self, forKey: .started)
    resumed = try box.decodeIfPresent(Date.self, forKey: .resumed)
    accumulated = try box.decode(TimeInterval.self, forKey: .accumulated)
    finished = try box.decodeIfPresent(Date.self, forKey: .finished)
    state = try box.decode(State.self, forKey: .state)
    signalUnavailable = try box.decodeIfPresent(Bool.self, forKey: .signalUnavailable)
    percent = try box.decodeIfPresent(Int.self, forKey: .percent)
    lastSignal = try box.decodeIfPresent(Date.self, forKey: .lastSignal)
    // Last, so that a watch that is left out isn't counted with its marks too.
    log = try box.decodeIfPresent(Parts<Mark>.self, forKey: .log)?.values
  }
}

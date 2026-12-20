/// A decision only. No path resolution, store, log or process access.
public struct Start: Sendable {
  public enum Action: String, Sendable { case refuse, help, summarize, record }
  public private(set) var action: Action = .refuse
  public private(set) var orbitStore: String?
  public private(set) var maccyStore: String?
  public private(set) var log: String?
  public private(set) var interval = 5
  public private(set) var once = false
  public private(set) var since = 300
  public private(set) var maxLogBytes = 5_000_000
  public private(set) var keepLogs = 5

  public static func parse(_ arguments: [String]) -> Start {
    var result = Start()
    var args = arguments[...]
    let summary = args.first == "summarize"
    if summary { args = args.dropFirst() }
    var seen = Set<String>()
    func value() -> String? {
      guard let next = args.popFirst(), !next.isEmpty, !next.hasPrefix("-") else { return nil }
      return next
    }
    func number(upTo maximum: Int) -> Int? {
      guard let text = value(), text.utf8.allSatisfy({ (48...57).contains($0) }),
            let n = Int(text), (1...maximum).contains(n) else { return nil }
      return n
    }
    while let flag = args.popFirst() {
      guard seen.insert(flag).inserted else { return Start() }
      switch flag {
      case "-h", "--help":
        result.action = .help
        return result
      case "--log":
        guard let path = value() else { return Start() }
        result.log = path
      case _ where summary: return Start()
      case "--owner-run": break
      case "--once": result.once = true
      case "--orbit-store":
        guard let path = value() else { return Start() }
        result.orbitStore = path
      case "--maccy-store":
        guard let path = value() else { return Start() }
        result.maccyStore = path
      case "--interval":
        guard let n = number(upTo: 86_400) else { return Start() }
        result.interval = n
      case "--since":
        guard let n = number(upTo: 31_536_000) else { return Start() }
        result.since = n
      case "--max-log-bytes":
        guard let n = number(upTo: 1_000_000_000) else { return Start() }
        result.maxLogBytes = n
      case "--keep-logs":
        guard let n = number(upTo: 100) else { return Start() }
        result.keepLogs = n
      default: return Start()
      }
    }
    if summary { result.action = .summarize }
    else if seen.contains("--owner-run") { result.action = .record }
    return result
  }
}

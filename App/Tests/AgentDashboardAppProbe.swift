import AppKit

/// Synthetic only. No real host, pasteboard, status stream or reply endpoint.
@main
@MainActor
enum AgentDashboardAppProbe {
  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    func read(_ json: String) throws -> WatchSignal? {
      try Data(json.utf8).write(to: url)
      return WatchSignal.read(url)
    }
    let old = try read(#"{"state":"Watching","progress":40}"#)
    precondition(old?.progress == 40 && old?.details == nil)
    for invalid in [#"{"remaining":101}"#, #"{"input":-1}"#, #"{"rate":-5}"#,
                    #"{"plan":["a"],"completed":2}"#, #"{"context":0}"#] {
      let signal = try read(#"{"state":"Watching","details":\#(invalid)}"#)
      precondition(signal == nil)
    }
    let badWindow = try read(#"{"state":"Watching","details":{"periodStarted":104,"resets":102}}"#)
    precondition(badWindow == nil)
    let partial = try read(#"{"state":"Watching","details":{"input":120,"remaining":0}}"#)
    precondition(partial?.details?.tokens == nil && partial?.details?.remaining == 0)
    let oversized = try read(String(repeating: " ", count: 4097))
    precondition(oversized == nil)
    let status = try read(#"{"state":"Watching","details":{"title":"Synthetic task","input":120,"output":80,"estimatedCostUSD":1.25,"cache":500,"context":400,"remaining":60,"plan":["one","two"],"completed":1}}"#)
    guard let details = status?.details else { throw CocoaError(.fileReadCorruptFile) }
    precondition(details.tokens == 200 && details.completed == 1)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let s = WatchSession(app: "Fixture", bundle: "example.fixture", agent: "Codex", started: now, resumed: now)
    var ledger = AgentLedger()
    ledger.record(s, details, at: now)
    ledger.record(s, details, at: now)
    var missing = AgentLedger()
    missing.record(s, partial?.details, at: now)
    precondition(missing.chart([s], span: .month, now: now).series.isEmpty)
    precondition(missing.costChart([s], span: .week, now: now).series.isEmpty)
    var zero = details
    zero.input = 0
    zero.output = 0
    missing.record(s, zero, at: now)
    let measured = missing.chart([s], span: .month, now: now)
    precondition(measured.series.count == 1 && measured.total == 0)
    let next = try read(#"{"state":"Watching","details":{"input":120,"output":90}}"#)
    ledger.record(s, next?.details, at: now)
    for span in AgentSpan.allCases {
      let chart = ledger.chart([s], span: span, now: now)
      precondition(chart.total == 210 && chart.bars.reduce(0, +) == 210)
    }
    var other = s
    other.id = UUID()
    ledger.record(other, details, at: now)
    let combined = ledger.chart([s, other, s], span: .month, now: now)
    precondition(combined.series.count == 1 && combined.total == 410)
    ledger.record(s, details, at: now)
    precondition(ledger.chart([s], span: .week, now: now).total == 210)
    precondition(ledger.costChart([s, s], span: .month, now: now).total == 1_250_000)
    let later = Calendar.current.date(byAdding: .day, value: 7, to: now)!
    let laterWeek = ledger.chart([s], span: .week, now: later)
    precondition(laterWeek.series.isEmpty && laterWeek.hasPrevious && laterWeek.previous == 210)
    ledger.record(s, nil, at: now)
    precondition(ledger.details[s.id] == nil)
    ledger.keep([])
    precondition(ledger.chart([s], span: .week, now: now).total == 0)

    let hub = OrbitWorkspace.shared
    let original = hub.data
    defer { hub.update(activity: true) { $0 = original } }
    var done = s
    done.id = UUID()
    done.change(to: .success, at: now)
    hub.update(activity: true) { $0.sessions = [s, done] }
    var readOnly = details
    readOnly.session = UUID()
    readOnly.open = true
    readOnly.reply = UUID()
    hub.agents.record(s, readOnly, at: now)
    precondition(!hub.canContact(s.id) && hub.replyID(s.id) == nil)
    let payload = try JSONEncoder().encode(hub.data)
    precondition(!String(decoding: payload, as: UTF8.self).contains("Synthetic task"))
    hub.update(activity: true) { $0.sessions = [] }
    precondition(hub.agents.details.isEmpty && hub.agents.updated.isEmpty)
    print("PASS Agent dashboard signals, accounting, read-only access and cleanup")
    #else
    throw CocoaError(.userCancelled)
    #endif
  }
}

import AppKit
import ClipCore
import os

/// The adapters from one switching on to the next switching off. An answer to an earlier one is dropped.
private final class AgentRound: Sendable {
  let adapters: [any AgentAdapter]
  /// The sources at work, and whether each has called for another look meanwhile.
  private let busy = OSAllocatedUnfairLock(initialState: [AgentSource: Bool]())
  init(_ adapters: [any AgentAdapter]) { self.adapters = adapters }
  /// False while that adapter still works on its last call. One that called itself is then asked again after it.
  func begin(_ source: AgentSource, called: Bool) -> Bool {
    busy.withLock {
      if $0[source] == nil { $0[source] = false; return true }
      if called { $0[source] = true }
      return false
    }
  }
  /// True when it has to be asked again.
  func end(_ source: AgentSource) -> Bool { busy.withLock { $0.removeValue(forKey: source) ?? false } }
}

@MainActor
final class OrbitWorkspace {
  /// Only probes replace it, before anything uses it.
  #if ORBIT_GUARDED_PROBE
  // Never the agents and token counts of this Mac. Their folder doesn't follow a probe's own home.
  static var shared = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [] }, usage: nil)
  #else
  static var shared = OrbitWorkspace()
  #endif
  private let key = "OrbitWorkspace.v1"
  private(set) var defaults: UserDefaults?
  private(set) var data = WorkspaceRecord()
  /// The notch section the person last opened. Hovering the closed notch opens it again.
  /// Only its name is saved, apart from the record, so an older Orbit never reads it.
  private(set) var lastSection = WorkspaceNotch.Destination.home
  private let sectionKey = "OrbitNotchSection"
  /// When Orbit last ran with a watch open. After a crash a watch ends there, not at the next start.
  private let seenKey = "OrbitWatchesSeen"
  private var seen = Date.distantPast
  var agents = AgentLedger()
  private let discovery: AgentDiscovery
  /// Everything about agents is in memory only: the store, its rows here and the two links to watches.
  private var agentStore = AgentStore()
  private(set) var detected: [UUID: AgentSession] = [:]
  /// The agent whose process a watch's status file names. The watch's row stands for both.
  private var linked: [UUID: AgentSession] = [:]
  /// Watches that need you only because their agent's report says so. Never saved that way.
  private var lent: Set<UUID> = []
  /// The rows with a process, as a scan names them.
  var automatic: [UUID: AgentSnapshot.Session] {
    detected.compactMapValues { row in
      row.process.map { .init(id: $0, agent: row.provider, host: row.host, project: row.project?.value) }
    }
  }
  private let makeAdapters: @MainActor (@escaping @Sendable () -> Bool) -> [any AgentAdapter]
  private var round: AgentRound?
  /// The switch for folder names as adapters read it, off the main thread.
  private let folderNames = OSAllocatedUnfairLock(initialState: true)
  private(set) var agentPresence: [AgentSnapshot.Presence] = []
  private var pageOpen: (() -> Bool)?
  private var discoveryPaused: () -> Bool = { false }
  private let liveStore: AgentLiveStore
  private var newsAt: [AgentSource: Date] = [:]
  /// Sources that haven't answered since the screen came back. What they asked before may be over, so none of it shows.
  private var unheard: Set<AgentSource> = []
  /// How often it came back. An answer to a call from before the last time doesn't count as one.
  private var returns = 0
  private var connections: [UUID: AgentChannel] = [:]
  private var consumed: [UUID: UUID] = [:]
  var agentCompleted: ((WatchSession) -> Void)?
  var onTelemetry: (() -> Void)?
  /// Requests, usage and limits from the agents themselves. Nil until something can answer.
  weak var live: AgentLiveSource?
  let desk = AgentRequestDesk()
  /// The requests changed.
  var onLive: (() -> Void)?
  /// Open couldn't show the agent itself.
  var onOpenFailed: ((PasteNotice) -> Void)?
  private var sources: [UUID: NSRunningApplication] = [:]
  /// File watches whose app has quit since they started.
  private var quit: Set<UUID> = []
  /// Only probes replace these, so nothing real is looked up or opened.
  var findApp: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
  var openApp: (URL) -> Void = { NSWorkspace.shared.openApplication(at: $0, configuration: .init()) }
  private var pruning: Task<Void, Never>?
  private var readers: [UUID: Task<Void, Never>] = [:]
  private var observers: [UUID: DispatchSourceFileSystemObject] = [:]
  private var statusURLs: [UUID: URL] = [:]
  /// The last queue edit by hand, for Undo: the list before it and the list it made. In memory only.
  private var queueEdit: (before: [String], after: [String])?
  var canUndoQueue: Bool { queueEdit != nil }
  var onChange: ((Bool) -> Void)?
  var onLibraryChange: ((Bool) -> Void)?
  var open: ((WorkspaceTool) -> Void)?
  var openClipboard: (() -> Void)?
  var openLibrary: (() -> Void)?
  /// Calendar in the Library, on the day the notch shows.
  var openCalendar: ((Date) -> Void)?
  /// "Paste with ⌘V". Set by the app; nil until history is open.
  var pasteMode: PasteQueueMode?
  private(set) lazy var collector = QueueCollector(self)
  var copyNext: (() -> Void)?
  var pasteNext: (() -> Void)?
  /// Pastes this clip of the queue, whatever its place.
  var pasteQueued: ((String) -> Void)?
  var floatShelf: ((Shelf, NSPoint) -> Void)?
  /// The notch shelf's Copy and Save, for the clips it names.
  var copyClips: (([ItemID]) -> Void)?
  var saveClips: (([ItemID]) -> Void)?

  /// Only probes pass these, to stay off the real process list and the real Herdr.
  init(discovery: AgentDiscovery = AgentDiscovery(),
       adapters: @escaping @MainActor (@escaping @Sendable () -> Bool) -> [any AgentAdapter] = OrbitWorkspace.adapters,
       usage: URL? = ClaudeChannel.folder.map { URL(fileURLWithPath: $0 + "/usage.json") }) {
    liveStore = AgentLiveStore(usage)
    self.discovery = discovery
    makeAdapters = adapters
    live = liveStore
    liveStore.locked = { [weak self] in self?.discoveryPaused() ?? true }
    liveStore.row = { [weak self] in self?.row(of: $0) }
    liveStore.isHeld = { [weak self] in self?.unheard.contains($0) == true }
    liveStore.onRequests = { [weak self] in self?.onLive?() }
  }

  /// Every source beside the scan, one line each. `projects` is the switch for folder names.
  static func adapters(projects: @escaping @Sendable () -> Bool) -> [any AgentAdapter] {
    let all: [(any AgentAdapter)?] = [
      HerdrAdapter(projects: projects),
      T3CodeSetup.shared.adapter, // only while its own switch is on
      ClaudeConnect.shared.adapter(projects: projects), // only while a folder is connected
      CodexConnect.shared.adapter(projects: projects), // only while its switch is on
    ]
    return all.compactMap { $0 }
  }

  func connect(defaults: UserDefaults) {
    self.defaults = defaults
    lastSection = WorkspaceNotch.Destination(saved: defaults.string(forKey: sectionKey)) ?? .home
    if let bytes = defaults.data(forKey: key) {
      let unread = UnreadParts(), decoder = JSONDecoder()
      decoder.userInfo[UnreadParts.key] = unread
      let saved = try? decoder.decode(WorkspaceRecord.self, from: bytes)
      if saved == nil { unread.add("record") }
      // Before anything is saved over it.
      if !unread.kinds.isEmpty { keep(bytes, unread, in: defaults) }
      if let saved {
        data = saved
        let now = Date(), last = min(now, defaults.object(forKey: seenKey) as? Date ?? now)
        for session in saved.sessions where session.finished == nil {
          change(session.id, to: .stopped, at: max(last, session.resumed ?? session.started))
        }
      }
    }
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(terminated(_:)),
      name: NSWorkspace.didTerminateApplicationNotification, object: nil)
  }

  /// Keeps a record that can't be read whole under a key of its own, once, and never over an earlier one.
  /// Nothing reads it back yet. The log says kinds and sizes only.
  private func keep(_ bytes: Data, _ unread: UnreadParts, in defaults: UserDefaults) {
    var place = key + ".unread", number = 1
    while let earlier = defaults.object(forKey: place) {
      if earlier as? Data == bytes { break }
      number += 1
      place = "\(key).unread.\(number)"
    }
    defaults.set(bytes, forKey: place)
    let kinds = unread.kinds.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
    Logger(subsystem: "com.sunnybagal.orbit", category: "workspace")
      .error("saved record not read whole, kept: \(bytes.count, privacy: .public) bytes, unread: \(kinds, privacy: .public)")
  }

  /// Call when the person opens a notch section, never for a hover or anything automatic.
  func openedSection(_ section: WorkspaceNotch.Destination) {
    guard section != lastSection else { return }
    lastSection = section
    defaults?.set(section.saved, forKey: sectionKey)
  }

  /// Retention and history clears can remove clips without a single-item delete callback.
  func reconcile(_ store: ClipStore) {
    pruning?.cancel()
    let ids = Set(data.queue + data.shelves.flatMap(\.ids) + (queueEdit?.before ?? []) + ClipDrag.ids)
    guard !ids.isEmpty else { return }
    pruning = Task { [weak self] in
      let missing = await Task.detached(priority: .utility) { (try? store.clipsToForget(ids)) ?? [] }.value
      // A half that has just joined an older clip leaves its places to it: `join` is on its way.
      let gone = missing.filter { store.ownClip(ItemID($0)).rawValue == $0 }
      guard !Task.isCancelled, !gone.isEmpty else { return }
      self?.forget(gone)
    }
  }

  /// A clip left the history for good, so it leaves the shelves, the queue and the queue's Undo.
  func forget(_ ids: Set<String>) {
    queueEdit?.before.removeAll { ids.contains($0) }
    queueEdit?.after.removeAll { ids.contains($0) }
    let lost = data.queue.filter(ids.contains), skipped = lost.isEmpty ? 0 : pasteMode?.losing(lost) ?? 0
    ClipDrag.forget(ids)
    update { $0.forget(ids) }
    if skipped > 0 { pasteMode?.lostClips(skipped) }
  }

  /// Undo in the Library, or a copy that was read half written, made one clip of two.
  func join(_ clips: [ItemID: ItemID]) {
    let clips = Dictionary(uniqueKeysWithValues: clips.map { ($0.key.rawValue, $0.value.rawValue) })
    if let edit = queueEdit {
      queueEdit = (WorkspaceRecord.joined(edit.before, clips), WorkspaceRecord.joined(edit.after, clips))
    }
    ClipDrag.join(clips)
    collector.join(clips)
    update { $0.join(clips) }
  }

  /// A copy that was read half written got the rest and kept its ID, so what was read of it before is only
  /// its first half. Whoever keeps clips by ID forgets these: `userInfo["clips"]`, a set of ID strings.
  static let clipsCompleted = Notification.Name("OrbitClipsCompleted")

  func completed(_ clips: Set<ItemID>) {
    let ids = Set(clips.map(\.rawValue))
    pasteMode?.completed(ids)
    NotificationCenter.default.post(name: Self.clipsCompleted, object: self, userInfo: ["clips": ids])
  }

  /// Every queue edit made by hand can be taken back once.
  func editQueue(_ edit: (inout [String]) -> Void) {
    let before = data.queue
    var after = before
    edit(&after)
    guard after != before else { return }
    queueEdit = (before, after)
    update { $0.queue = after }
  }

  /// Puts clips at the end in this order, as one edit. One already queued keeps its place. Answers how many are new.
  func addToQueue(_ ids: [String]) -> Int {
    var known = Set(data.queue)
    let new = ids.filter { known.insert($0).inserted }
    editQueue { $0 += new }
    return new.count
  }

  /// Takes back the edit, not everything since: clips pasted meanwhile stay out, and clips queued
  /// meanwhile stay in, at the end.
  func undoQueueEdit() {
    guard let queueEdit else { return }
    self.queueEdit = nil
    let left = Set(queueEdit.after).subtracting(data.queue), known = Set(queueEdit.before)
    let added = data.queue.filter { !known.contains($0) && !queueEdit.after.contains($0) }
    update { $0.queue = queueEdit.before.filter { !left.contains($0) } + added }
  }

  /// An app took this clip, or the copy that Collect queued is secret. Taking back a Clear made meanwhile
  /// leaves it out too.
  func pasted(_ id: String) {
    queueEdit?.before.removeAll { $0 == id }
    update { $0.queue.removeAll { $0 == id } }
  }

  /// Another clip takes this one's place in the queue and in its Undo, unless it has one there. Shelves stay.
  func replaceInQueue(_ id: String, with clip: String) {
    if let edit = queueEdit {
      queueEdit = (WorkspaceRecord.joined(edit.before, [id: clip]), WorkspaceRecord.joined(edit.after, [id: clip]))
    }
    update { $0.queue = WorkspaceRecord.joined($0.queue, [id: clip]) }
  }

  /// In the queue or out of it, from any clip's queue button.
  func toggleQueued(_ id: String) {
    editQueue { queue in if queue.contains(id) { queue.removeAll { $0 == id } } else { queue.append(id) } }
  }

  /// The ⌘V mode went on or off, or an item was pasted: every page that shows the queue follows.
  func pasteModeChanged() {
    onChange?(false)
    onLibraryChange?(false)
  }

  func update(activity: Bool = false, _ edit: (inout WorkspaceRecord) -> Void) {
    let queued = data.queue
    edit(&data)
    if data.queue != queued { pasteMode?.queueChanged() }
    if activity {
      let ids = Set(data.sessions.map(\.id))
      agents.keep(ids)
      // A removed watch takes its agent's ended row with it.
      let twins = linked.filter { !ids.contains($0.key) && $0.value.ended != nil }.map(\.value.id)
      agentStore.remove(Set(detected.keys).subtracting(ids).union(twins))
      arrangeAgents()
    }
    if let defaults {
      var saved = data
      saved.sessions.removeAll { detected[$0.id] != nil }
      for i in saved.sessions.indices where isLent(saved.sessions[i]) { saved.sessions[i].state = .running }
      if let bytes = try? JSONEncoder().encode(saved) { defaults.set(bytes, forKey: key) }
      sawWatches(at: Date())
    }
    onChange?(activity)
    onLibraryChange?(activity)
  }

  /// A name no shelf of the collection has yet: "Shelf 4".
  func freshShelfName(in group: String) -> String {
    let taken = Set(data.shelves.filter { $0.group == group }.map(\.name))
    var n = data.shelves.count + 1
    while taken.contains("Shelf \(n)") { n += 1 }
    return "Shelf \(n)"
  }

  func editShelf(_ existing: Shelf? = nil, adding clip: String? = nil, in collection: String? = nil, newCollection: Bool = false) {
    let group = existing?.group ?? collection ?? data.current?.group ?? "Personal"
    let tint = existing?.tint ?? (existing != nil ? .blue : ShelfTint.allCases[data.shelves.count % ShelfTint.allCases.count])
    var draft = ShelfDraft(name: existing?.name ?? "", group: newCollection ? "" : group, tint: tint, asGrid: existing?.asGrid ?? false, shake: data.shake)
    if newCollection { draft.name = "Inbox" }
    let kind: ShelfSheet.Kind = existing != nil ? .edit : newCollection ? .collection : .create
    guard let result = ShelfSheet.ask(kind, draft, groups: data.groups, canDelete: data.shelves.count > 1, taken: { [data] draft in
      draft.name.isEmpty || draft.group.isEmpty
        || data.shelves.contains { $0.id != existing?.id && $0.name == draft.name && $0.group == draft.group }
        || (kind == .collection && data.groups.contains { $0.caseInsensitiveCompare(draft.group) == .orderedSame })
    }) else { return }
    switch result {
    case .delete:
      guard let existing, data.shelves.count > 1 else { return }
      update { record in
        record.shelves.removeAll { $0.id == existing.id }
        record.selected = record.shelves.first { $0.group == existing.group }?.id
      }
    case .save(let next):
      update { record in
        let id = existing?.id ?? UUID()
        if !record.shelves.contains(where: { $0.id == id }) { record.shelves.append(Shelf(id: id, group: next.group, name: next.name)) }
        if let i = record.shelves.firstIndex(where: { $0.id == id }) {
          record.shelves[i].name = next.name
          record.shelves[i].group = next.group
          record.shelves[i].tint = next.tint
          record.shelves[i].asGrid = next.asGrid
        }
        record.shake = next.shake
        record.selected = id
        if let clip { record.add(clip, to: id) }
      }
    }
  }

  func start(_ app: NSRunningApplication, agent: String?, status: URL? = nil, channel: AgentChannel? = nil) {
    guard !app.isTerminated, let title = app.localizedName, let bundle = app.bundleIdentifier else { return }
    let now = Date()
    let session = WatchSession(app: title, bundle: bundle, agent: agent, started: now, resumed: now)
    sources[session.id] = app
    if let channel, channel.file == status, agent != nil { connections[session.id] = channel }
    insertManual(session)
    if let status { readStatus(status, for: session.id) }
  }

  func insertManual(_ session: WatchSession) {
    let manual = data.sessions.filter { detected[$0.id] == nil }
    let drop = manual.count >= 100 ? (manual.last { $0.finished != nil } ?? manual.last)?.id : nil
    if let drop { endObservation(drop) }
    update(activity: true) {
      if let drop { $0.sessions.removeAll { $0.id == drop } }
      $0.sessions.insert(session, at: 0)
    }
  }

  var showsRunningAgents: Bool {
    get { defaults?.object(forKey: "OrbitShowRunningAgents") as? Bool ?? true }
    set {
      defaults?.set(newValue, forKey: "OrbitShowRunningAgents")
      configureDiscovery()
      onChange?(true)
      onLibraryChange?(true)
    }
  }

  var showsAgentProjects: Bool {
    get { defaults?.object(forKey: "OrbitShowAgentProjects") as? Bool ?? true }
    set {
      defaults?.set(newValue, forKey: "OrbitShowAgentProjects")
      if !newValue {
        agentStore.forgetProjects()
        arrangeAgents()
      }
      newsAt = [:] // titles can be folder names
      configureDiscovery()
      onChange?(true)
      onLibraryChange?(true)
    }
  }

  func startDiscovery(pageOpen: @escaping () -> Bool, paused: @escaping () -> Bool) {
    self.pageOpen = pageOpen
    discoveryPaused = paused
    configureDiscovery()
  }

  var sweepsAgents: Bool { round != nil }

  private func configureDiscovery() {
    if !showsRunningAgents {
      let ran = round != nil
      clearDiscovery()
      if ran { T3CodeSetup.shared.renew() }
    } else if let pageOpen {
      let names = folderNames, shows = showsAgentProjects
      names.withLock { $0 = shows }
      if round == nil { round = AgentRound(makeAdapters { names.withLock { $0 } }) }
      discovery.start(projects: showsAgentProjects, pageOpen: pageOpen, paused: discoveryPaused) { [weak self] in
        self?.applyDiscovery($0, at: Date())
      }
    }
  }

  /// The only thing that starts a sweep or asks an adapter. It runs on the clipboard check's own wake.
  func pollDiscovery(idle: Bool, at now: Date = Date()) {
    discovery.poll(idle: idle)
    ask()
    if now >= seen + 60 || now < seen { sawWatches(at: now) } // a crash can cost a watch its last minute
  }

  /// One date in the preferences, and only while a watch is open.
  private func sawWatches(at now: Date) {
    guard let defaults, data.sessions.contains(where: { $0.finished == nil && detected[$0.id] == nil }) else { return }
    seen = now
    defaults.set(now, forKey: seenKey)
  }

  /// The screen is back after a lock or sleep. Calls that came meanwhile were dropped, so every adapter is asked for its
  /// news now, each by itself.
  func resumeDiscovery() {
    returns += 1
    newsAt = [:]
    unheard = Set(round?.adapters.map(\.source) ?? [])
    if unheard.contains(where: asks) { redrawRequests() }
    discovery.poll(idle: false)
    ask(again: true)
  }

  /// Whether what that source said last would show as a card or a hint.
  private func asks(_ source: AgentSource) -> Bool {
    liveStore.asks(source) || detected.values.contains { $0.state.value == .waiting && $0.state.source == source }
  }

  func isUnheard(_ source: AgentSource) -> Bool { unheard.contains(source) }

  private func redrawRequests() {
    // The store tells of its own changes. A hint isn't one of them.
    if !liveStore.arrange() { onLive?() }
  }

  /// Asks every adapter, or only the one that has just said it has news. `again`: one that's still at work is asked once more after it.
  func ask(only source: AgentSource? = nil, again: Bool = false) {
    guard let round, !discoveryPaused() else { return }
    let now = Date(), isOpen = pageOpen?() ?? false
    for adapter in round.adapters where (source == nil || adapter.source == source) && round.begin(adapter.source, called: source != nil || again) {
      // Titles, actions and numbers matter only on a page. Without one they come with a request, or once a minute.
      let last = newsAt[adapter.source] ?? .distantPast, wantsNews = isOpen || source != nil || now >= last + 60 || now < last
      if wantsNews { newsAt[adapter.source] = now }
      let isUnheard = unheard.contains(adapter.source), returns = returns
      Task.detached(priority: .utility) { [weak self] in
        let reports = await adapter.changes()
        // Most answers are empty, and those never wake the main thread.
        // One that waits says why at once: the row would have the wrong words until a page asks.
        let teller = wantsNews || reports.contains { $0.state?.value == .waiting } ? adapter as? any AgentNewsAdapter : nil, news = await teller?.news(commands: isOpen)
        if !reports.isEmpty || news != nil { await self?.take(reports, news, from: teller, in: round) }
        if isUnheard { await self?.heard(adapter.source, returns, in: round) }
        if round.end(adapter.source) { await self?.ask(only: adapter.source) }
      }
    }
  }

  /// Both in one go, so the main thread wakes once.
  private func take(_ reports: [AgentReport], _ news: AgentNews?, from adapter: (any AgentNewsAdapter)?, in round: AgentRound) {
    if !reports.isEmpty { received(reports, in: round) }
    if let news, let adapter { learned(news, from: adapter, in: round) }
  }

  /// It answered since the screen came back, and what it said is in.
  private func heard(_ source: AgentSource, _ returns: Int, in asked: AgentRound) {
    guard asked === round, returns == self.returns, unheard.remove(source) != nil, asks(source) else { return }
    redrawRequests()
  }

  private func received(_ reports: [AgentReport], in asked: AgentRound) {
    guard asked === round else { return }
    var reports = reports
    if !showsAgentProjects {
      for i in reports.indices { reports[i].project = nil }
    }
    show(agentStore.apply(reports, at: Date()))
  }

  /// What an adapter knows beyond its rows. The reports it belongs to are already in.
  private func learned(_ news: AgentNews, from adapter: any AgentNewsAdapter, in asked: AgentRound) {
    guard asked === round else { return }
    var changed = false
    for (id, row) in detected {
      if let key = row.key, row.ended == nil, news.details[key] != nil, agents.record(id, news.commands[key] ?? []) { changed = true }
      var details = row.key.flatMap { news.details[$0] }
      if row.ended != nil { // it keeps its name and numbers, but does nothing any more
        details = agents.details[id]
        details?.action = nil
        details?.turnStarted = nil
        details?.rate = nil
      }
      guard let details, agents.details[id] != details else { continue }
      if let watch = data.sessions.first(where: { $0.id == id }) { agents.record(watch, details, at: Date()) }
      changed = true
    }
    let limits = liveStore.limits
    liveStore.take(news, from: adapter)
    guard changed || news.spent > 0 || limits != liveStore.limits else { return }
    onTelemetry?()
    onLibraryChange?(true)
  }

  /// The row that stands for a session: its own, or that of the watch that names its process.
  private func row(of key: NativeKey) -> UUID? {
    (detected.first { $0.value.key == key } ?? linked.first { $0.value.key == key })?.key
  }

  /// A source came or went. All start over, so nothing a source said stays without it.
  func sourcesChanged() {
    guard let old = round else { return }
    close(old)
    round = nil
    agentStore.remove(Set(agentStore.sessions.filter { $0.reporter != nil && ($0.ended == nil || $0.reporter == .t3code) }.map(\.id)))
    arrangeAgents()
    configureDiscovery()
    onChange?(true)
    onLibraryChange?(true)
  }

  private func close(_ round: AgentRound) {
    liveStore.clear()
    newsAt = [:]
    unheard = []
    Task.detached { for adapter in round.adapters { await adapter.close() } }
  }

  func stopDiscovery() {
    pageOpen = nil
    clearDiscovery()
  }

  private func clearDiscovery() {
    discovery.stop()
    if let round { close(round) }
    round = nil
    agentStore = AgentStore()
    arrangeAgents()
    agentPresence.removeAll()
  }

  /// What a sweep found. Only a manual watch can open a channel or report an outcome.
  func applyDiscovery(_ snapshot: AgentSnapshot, at now: Date) {
    guard showsRunningAgents else { return }
    let change = agentStore.apply(snapshot, projects: showsAgentProjects, at: now)
    let grouped = snapshot.presence != agentPresence || CodexClients.shared.changed()
    agentPresence = snapshot.presence
    if change == .none, !grouped {
      onTelemetry?() // Same agents, but the closed notch may have been blocked since.
    } else {
      show(grouped ? .rows : change)
    }
  }

  /// Nothing is saved here. The closed notch only hears about rows, ends and requests.
  private func show(_ change: AgentStore.Change) {
    guard change != .none else { return }
    arrangeAgents()
    if change == .rows { onChange?(true) } else { onTelemetry?() }
    onLibraryChange?(true)
  }

  /// Puts the agents below the person's own watches, one row for each session.
  private func arrangeAgents() {
    data.sessions.removeAll { detected[$0.id] != nil }
    linked.removeAll()
    for i in data.sessions.indices {
      let watch = data.sessions[i]
      linked[watch.id] = agentNamed(by: watch)
      let waits = linked[watch.id]?.state.value == .waiting
      if waits, watch.state == .running {
        data.sessions[i].state = .attention
        lent.insert(watch.id)
      } else if !waits || watch.state != .attention {
        if isLent(watch) { data.sessions[i].state = .running }
        lent.remove(watch.id)
      }
    }
    lent.formIntersection(linked.keys)
    let hidden = Set(linked.values.map(\.id))
    let rows = CodexClients.shared.once(agentStore.sessions.filter { !hidden.contains($0.id) })
    detected = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    data.sessions += rows.map(Self.row)
    agents.keep(Set(data.sessions.map(\.id)))
    liveStore.arrange()
  }

  private func isLent(_ watch: WatchSession) -> Bool { watch.state == .attention && lent.contains(watch.id) }

  /// Only the same agent, process ID and start time. An agent that outlives the watch gets its own row back.
  private func agentNamed(by watch: WatchSession) -> AgentSession? {
    guard let agent = watch.agent, let details = agents.details[watch.id],
          let pid = details.process, let started = details.processStarted else { return nil }
    return agentStore.sessions.first { row in
      guard row.provider == agent, let process = row.process, watch.finished == nil || row.ended != nil else { return false }
      return Int(process.pid) == pid && Int(process.birth / 1_000_000) == started
    }
  }

  private static func row(_ agent: AgentSession) -> WatchSession {
    let start = agent.started.value
    var row = WatchSession(id: agent.id, app: agent.app?.name ?? "Host unknown", bundle: agent.app?.bundle ?? "",
                           agent: agent.provider, started: start, resumed: start)
    if let ended = agent.ended {
      row.change(to: .ended, at: ended.value)
    } else if agent.state.value == .waiting {
      row.state = .attention
    }
    return row
  }

  /// What a report says about the agent behind a row. Nil leaves the row its own words.
  func word(_ s: WatchSession) -> String? {
    if let found = detected[s.id] { return found.word }
    guard s.state == .running || isLent(s), let found = linked[s.id], found.ended == nil, found.state.value != .running else { return nil }
    return found.word
  }

  /// The agent a row stands for: its own, or the one a watch's status file names.
  func agent(_ id: UUID) -> AgentSession? { detected[id] ?? linked[id] }

  /// Elapsed time, with "~" when it rests on an end that nobody saw.
  func clock(_ s: WatchSession, at now: Date = Date()) -> String { about(s) + WatchSession.clock(s.elapsed(at: now)) }
  /// What a row's corner says: a watch's own clock, or how long an agent's turn or state has lasted. Never a process's age.
  func time(_ s: WatchSession, at now: Date = Date()) -> String {
    detected[s.id] == nil ? clock(s, at: now) : AgentWords(s.id, hub: self)?.corner(at: now) ?? ""
  }
  func about(_ s: WatchSession) -> String { detected[s.id]?.ended?.estimated == true ? "~" : "" }

  /// The button that shows a session where it runs, or nil when Orbit can't.
  func openTitle(_ id: UUID) -> String? {
    guard let found = detected[id] ?? linked[id], found.ended == nil else { return nil }
    return jumper(for: found) != nil ? "Open " + found.place : found.host != nil ? "Open app" : nil
  }

  /// The live agent behind a row and the adapter that can show it.
  private func pane(_ id: UUID) -> (AgentSession, any AgentJumping)? {
    guard let found = detected[id] ?? linked[id], found.ended == nil, let adapter = jumper(for: found) else { return nil }
    return (found, adapter)
  }

  /// A session that can have a reply now, as its row shows it, and the adapter that can hand it over.
  private func replier(_ id: UUID) -> (AgentSession, any AgentReplying)? {
    guard var found = detected[id] ?? linked[id], found.ended == nil, found.state.value == .yourTurn, found.process != nil,
          AgentReply.refusal("a", for: found) == nil, let since = found.said?.since,
          let adapter = round?.adapters.first(where: { $0 is any AgentReplying }) as? any AgentReplying else { return nil }
    // Another source can have said that the turn is over. The turn itself is the one Herdr reported.
    found.state = Fact(value: .yourTurn, source: .herdr, at: since)
    return (found, adapter)
  }

  /// Since when the turn that a reply would answer is over. Nil when there is no way to reply.
  func replyTurn(_ id: UUID) -> Date? { replier(id)?.0.state.at }

  /// It works now, and can have a reply once its turn is over.
  func repliesLater(_ id: UUID) -> Bool {
    guard let found = detected[id] ?? linked[id], found.ended == nil, found.state.value == .working, found.process != nil else { return false }
    return AgentReply.refusal("a", for: found) == nil && found.said != nil && round?.adapters.contains { $0 is any AgentReplying } == true
  }

  /// Sends one text for one press, to the turn the person saw.
  func reply(_ id: UUID, _ text: String, turn: Date) async -> AgentReply {
    guard let (session, adapter) = replier(id) else { return .refused(.notYourTurn) }
    guard session.state.at == turn else { return .refused(.moved) }
    return await adapter.reply(text, to: session)
  }

  private func jumper(for session: AgentSession) -> (any AgentJumping)? {
    round?.adapters.first { $0.source == session.reporter } as? any AgentJumping
  }

  /// Opens that are at work, by press. `until` is how long a later one waits for it, set once there is a later one.
  private var opening: [Int: (task: Task<Void, Never>, source: AgentSource?, until: ContinuousClock.Instant?)] = [:]
  private var presses = 0

  /// The last press wins: every earlier Open stops at its next step and says nothing.
  private func stopOpening() {
    for (press, open) in opening where open.until == nil {
      open.task.cancel()
      opening[press]!.until = .now + .seconds(3)
    }
  }

  private func startOpening(_ source: AgentSource?, _ run: @escaping @MainActor () async -> Void) {
    stopOpening()
    presses += 1
    let press = presses
    let task = Task { [weak self] in
      // A step under way can't be taken back: Herdr still moves to that pane, and T3 Code comes to the front with its link.
      // So this one comes after it, but doesn't wait for an app that hangs.
      while self?.opening.contains(where: { earlier, open in
        earlier < press && (open.source == source || open.source == .t3code) && open.until.map { $0 > .now } == true
      }) == true, (try? await Task.sleep(for: .milliseconds(20))) != nil {}
      if !Task.isCancelled { await run() }
      self?.opening[press] = nil
    }
    opening[press] = (task, source, nil)
  }

  private func jump(to session: AgentSession, by adapter: any AgentJumping) {
    let app = session.app?.name ?? session.provider
    startOpening(session.reporter) { [weak self] in
      let windowed = adapter as? any AgentWindowed
      if let windowed {
        let shown = await windowed.show(session)
        guard !Task.isCancelled else { return }
        switch shown {
        case .front: return
        case .behind:
          if !(await windowed.nudge()), !Task.isCancelled { self?.onOpenFailed?(.stayedBehind(app)) }
          return
        case .missing: break
        }
      } else if await adapter.open(session) { return }
      guard !Task.isCancelled else { return }
      let front = await adapter.bringForward(), stayed = !front ? await windowed?.hasWindow() == true : false
      guard !Task.isCancelled else { return }
      if stayed {
        self?.onOpenFailed?(.stayedBehind(app))
        return
      }
      self?.onOpenFailed?(front
        ? PasteNotice(title: "Couldn’t open that \(session.place).", detail: "\(app) is in front instead.")
        : PasteNotice(title: "\(app) has no window.", detail: "Open \(app), then try again."))
    }
  }

  func openHost(_ host: AgentHost) {
    guard let app = NSRunningApplication(processIdentifier: host.id.pid), app.identity?.bundle == host.bundle,
          host.id.isCurrent, !app.isTerminated else {
      onOpenFailed?(.quit(host.name))
      return
    }
    bring(host.id.pid, host.name)
  }

  /// Only probes replace this.
  var front = AppFront()

  private func bring(_ pid: pid_t, _ name: String) {
    startOpening(nil) { [weak self, front] in
      guard !(await front.bring(pid)), !Task.isCancelled else { return }
      self?.onOpenFailed?(front.runs(pid) ? .stayedBehind(name) : .quit(name))
    }
  }

  // Watch the parent for atomic replacement and the selected file for in-place
  // writes. Only read the selected status file. No directory enumeration.
  private var fileObservers: [UUID: DispatchSourceFileSystemObject] = [:]

  private func observe(_ url: URL, id: UUID) -> DispatchSourceFileSystemObject? {
    let fd = Darwin.open(url.path, O_EVTONLY | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
      eventMask: [.write, .extend, .rename, .delete, .revoke], queue: .main)
    source.setCancelHandler { Darwin.close(fd) }
    source.setEventHandler { [weak self] in
      MainActor.assumeIsolated { self?.scheduleRead(id) }
    }
    source.resume()
    return source
  }

  private func readStatus(_ url: URL, for id: UUID) {
    statusURLs[id] = url
    observers[id] = observe(url.deletingLastPathComponent(), id: id)
    scheduleRead(id)
  }

  private var needsRead: Set<UUID> = []

  private func scheduleRead(_ id: UUID) {
    if readers[id] != nil { needsRead.insert(id); return }
    guard let url = statusURLs[id], readers[id] == nil,
          data.sessions.contains(where: { $0.id == id && $0.finished == nil && $0.state != .paused }) else { return }
    readers[id] = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(80))
      guard let self, !Task.isCancelled else { return }
      self.needsRead.remove(id)
      self.fileObservers.removeValue(forKey: id)?.cancel()
      self.fileObservers[id] = self.observe(url, id: id)
      let expected = self.connections[id]?.session
      let signal = await Task.detached(priority: .utility) { () -> WatchSignal? in
        guard let value = WatchSignal.read(url), expected == nil || value.session == expected else { return nil }
        return value
      }.value
      guard !Task.isCancelled else { return }
      self.readers[id] = nil
      if self.needsRead.remove(id) != nil { self.scheduleRead(id) }
      if signal == nil { self.lostSignal(id); return }
      guard let session = self.data.sessions.first(where: { $0.id == id && $0.finished == nil && $0.state != .paused }) else { return }
      let own = self.isLent(session) ? .running : session.state
      let stateChanged = session.signalUnavailable != (signal == nil) || session.percent != signal?.progress ||
        own != (signal?.state ?? .running)
      let detailChanged = session.agent != nil && self.agents.details[id] != signal?.details
      guard stateChanged || detailChanged else { return }
      self.agents.record(session, signal?.details, at: Date())
      // Token ticks should not rewrite defaults or recreate the closed notch. A file that starts or
      // stops naming an agent's process moves a row.
      guard stateChanged || self.linked[id]?.id != self.agentNamed(by: session)?.id else { self.onTelemetry?(); return }
      self.lent.remove(id)
      self.update(activity: true) { record in
        guard let i = record.sessions.firstIndex(where: { $0.id == id }) else { return }
        record.sessions[i].state = own
        record.sessions[i].signalUnavailable = signal == nil
        record.sessions[i].percent = signal?.progress
        if signal != nil { record.sessions[i].lastSignal = Date() }
        record.sessions[i].change(to: signal?.state ?? .running, at: Date())
      }
      if let done = self.data.sessions.first(where: { $0.id == id && $0.finished != nil }) {
        self.endObservation(id)
        if done.agent != nil && (done.state == .success || done.state == .failure) { self.agentCompleted?(done) }
      }
    }
  }

  /// A failed read says nothing about the task. The last good state and progress stay.
  private func lostSignal(_ id: UUID) {
    guard let i = data.sessions.firstIndex(where: { $0.id == id && $0.finished == nil && $0.state != .paused }),
          data.sessions[i].signalUnavailable != true else { return }
    update(activity: true) { $0.sessions[i].signalUnavailable = true }
  }

  private func endObservation(_ id: UUID) {
    readers.removeValue(forKey: id)?.cancel()
    observers.removeValue(forKey: id)?.cancel()
    fileObservers.removeValue(forKey: id)?.cancel()
    needsRead.remove(id)
    connections[id] = nil
    consumed[id] = nil
    statusURLs[id] = nil
    sources[id] = nil
    quit.remove(id)
  }

  func change(_ id: UUID, to state: WatchSession.State, at now: Date = Date()) {
    guard detected[id] == nil, let i = data.sessions.firstIndex(where: { $0.id == id && $0.finished == nil }) else { return }
    update(activity: true) { $0.sessions[i].change(to: state, at: now) }
    if data.sessions[i].finished != nil { endObservation(id) }
    else if state == .running { scheduleRead(id) }
  }

  func refreshAgents() {
    discovery.refresh()
    for session in data.sessions where session.agent != nil { scheduleRead(session.id) }
  }

  func canContact(_ id: UUID) -> Bool {
    guard let channel = connections[id], let s = data.sessions.first(where: { $0.id == id }),
          s.state == .running || s.state == .attention else { return false }
    return agents.details[id]?.session == channel.session
  }

  func replyID(_ id: UUID) -> UUID? {
    guard canContact(id), data.sessions.first(where: { $0.id == id })?.state == .running,
          let nonce = agents.details[id]?.reply, consumed[id] != nonce else { return nil }
    return nonce
  }

  func contact(_ id: UUID, text: String?, nonce: UUID?) async -> Bool {
    guard canContact(id), let channel = connections[id] else { return false }
    if text != nil {
      guard let nonce, replyID(id) == nonce else { return false }
      consumed[id] = nonce
    } else if agents.details[id]?.open != true || nonce != nil { return false }
    let sent = await Task.detached(priority: .userInitiated) { channel.send(text: text, nonce: nonce) }.value
    if !sent, let nonce, consumed[id] == nonce { consumed[id] = nil }
    return sent
  }

  func stopAll() {
    for session in data.sessions where session.finished == nil {
      change(session.id, to: .stopped)
    }
  }

  func returnToSource(_ id: UUID) {
    if let (found, adapter) = pane(id) { jump(to: found, by: adapter); return }
    if let host = detected[id]?.host { openHost(host); return }
    guard quit.contains(id) else { if let app = sources[id] { bring(app.processIdentifier, app.localizedName ?? app.identity?.name ?? "The app") }; return }
    // Opening an app the person has opened again since only brings it forward.
    if let session = data.sessions.first(where: { $0.id == id }), let url = findApp(session.bundle) {
      stopOpening()
      openApp(url)
    }
  }

  /// Why `returnToSource` can't work: the app has quit and macOS can't find it to open it again.
  func sourceTrouble(_ id: UUID) -> String? {
    guard quit.contains(id), pane(id) == nil, let session = data.sessions.first(where: { $0.id == id }),
          findApp(session.bundle) == nil else { return nil }
    return "Can’t find \(session.app) on this Mac"
  }

  @objc private func terminated(_ notification: Notification) {
    guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
    // The writer of a status file can outlive its host. Only the file or the person ends that watch.
    var left = false
    for (id, source) in sources where source == app {
      if statusURLs[id] == nil { change(id, to: .ended) } else if quit.insert(id).inserted { left = true }
    }
    guard left else { return }
    onChange?(true)
    onLibraryChange?(true)
  }
}

struct WatchSignal: Decodable, Equatable {
  let state: WatchSession.State
  let progress: Int?
  let details: AgentDetails?
  /// Whose file this is. It is still known when a label drops `details`.
  var session: UUID?

  static func read(_ url: URL) -> Self? {
    guard url.isFileURL else { return nil }
    let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
          info.st_size <= 4096 else { return nil }
    guard let bytes = try? file.read(upToCount: 4097), bytes.count <= 4096,
          let signal = try? JSONDecoder().decode(Self.self, from: bytes),
          (0...100).contains(signal.progress ?? 0),
          [.running, .attention, .success, .failure, .stopped].contains(signal.state) else { return nil }
    return signal
  }
}

extension WatchSignal {
  private enum CodingKeys: CodingKey { case state, progress, details }
  private struct Owner: Decodable { let session: UUID? }

  /// One bad label drops all of them, never the state they came with.
  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    state = try values.decode(WatchSession.State.self, forKey: .state)
    progress = try values.decodeIfPresent(Int.self, forKey: .progress)
    let labels = try? values.decodeIfPresent(AgentDetails.self, forKey: .details)
    details = labels?.valid == true ? labels : nil
    session = (try? values.decodeIfPresent(Owner.self, forKey: .details))?.session
  }
}

import AppKit
import ClipCore
import CoreGraphics
import Security
import os

private final class InitialCaptureTracker: @unchecked Sendable {
  private let lock = NSLock()
  private var armedChangeCount: Int?

  func arm(changeCount: Int) {
    lock.withLock { armedChangeCount = changeCount }
  }

  func consume(changeCount: Int) -> Bool {
    lock.withLock {
      guard armedChangeCount == changeCount else { return false }
      armedChangeCount = nil
      return true
    }
  }
}

/// The newest copy that the next launch leaves alone, because it was saved or isn't to be. A copy that
/// is lost to a crash or a failed save isn't one, so that launch takes it if it is still there.
private final class HandledCopies: @unchecked Sendable {
  private let lock = NSLock()
  private let defaults: UserDefaults
  private let isKept: Bool
  private var newest = Int.min
  /// The copy whose app is in the preferences now.
  private var waiting = Int.min

  init(_ defaults: UserDefaults, isKept: Bool) { self.defaults = defaults; self.isKept = isKept }

  var saved: Int? { defaults.object(forKey: CaptureService.lastHandledChangeCountKey) as? Int }

  /// An older copy can finish after a newer one that had nothing to save.
  func add(_ changeCount: Int) {
    lock.withLock {
      guard isKept, changeCount > newest else { return }
      newest = changeCount
      defaults.set(changeCount, forKey: CaptureService.lastHandledChangeCountKey)
      if waiting <= changeCount { defaults.removeObject(forKey: CaptureService.unsavedCopySourceKey) }
    }
  }

  /// A copy that is to be saved isn't yet. Its app is kept until it is, for the next launch.
  func willSave(_ changeCount: Int, from app: String?) {
    lock.withLock {
      guard isKept, changeCount > newest else { return }
      waiting = changeCount
      // Pressed Pause and still waiting for the copies before it: this one isn't to be saved.
      guard let app, let session = Self.session, !CapturePauseController.isHoldingBack(defaults) else {
        return defaults.removeObject(forKey: CaptureService.unsavedCopySourceKey)
      }
      defaults.set(["count": changeCount, "app": app, "session": session], forKey: CaptureService.unsavedCopySourceKey)
    }
  }

  /// The app of a copy that an earlier launch saw and didn't get to save.
  func source(of changeCount: Int) -> String? {
    guard let note = defaults.dictionary(forKey: CaptureService.unsavedCopySourceKey),
          note["count"] as? Int == changeCount, let session = Self.session,
          note["session"] as? String == session else { return nil }
    return note["app"] as? String
  }

  /// This start of the Mac and this login. In another one the change count starts again, so the same
  /// number can be another copy.
  private static let session: String? = {
    var login = SecuritySessionId(), attributes = SessionAttributeBits(), size = 0
    guard SessionGetInfo(callerSecuritySession, &login, &attributes) == errSecSuccess,
          sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0 else { return nil }
    var boot = [UInt8](repeating: 0, count: size)
    guard sysctlbyname("kern.bootsessionuuid", &boot, &size, nil, 0) == 0 else { return nil }
    return String(decoding: boot.prefix { $0 != 0 }, as: UTF8.self) + "/\(login)"
  }()
}

/// The newest copy as it was read. An app can still be writing it then: the change count goes up when
/// it empties the clipboard, not when it is done.
private final class ReadCopy: @unchecked Sendable {
  struct Copy {
    var polled: PolledCapture
    let types: Set<String>
    /// The clip it became, or nil when there was nothing to save yet.
    let clip: ItemID?
    let isNewClip: Bool
    /// What its app had named and not given yet. The list of types stays the same when it does.
    let missing: Set<NamedFormat>
    /// It was there when Orbit started, and an equal clip isn't copied again by that.
    var isInitial = false
    /// The history had it already, so without anything new it isn't read again.
    var isKnown = false
    var read = ContinuousClock.now
    /// The look at it that is under way is the last one.
    var isLast = false
    /// A write by Orbit has asked for what is missing. It does so once, or it could wait for ever.
    var isAsked = false
    /// The user has already put the clip on a shelf or in the queue.
    var isPlaced = false
    /// The settings that it was read and judged by. Nil if only its types were noted, as while Orbit is paused.
    var judgedBy: Settings?
    /// What a rule in force has nothing new to say about.
    func known(_ settings: Settings) -> Set<String> { judgedBy == settings ? types.subtracting(missing.map(\.type)) : [] }
  }
  private let lock = NSLock()
  private var copy: Copy?
  private var second: Copy?
  /// The newest copy after its last look, for a write by Orbit: nobody can see a late mark after that.
  private var ended: Copy?
  private var clearedUpTo = Int.min
  private var isRemoved = false
  private var joined: [ItemID: ItemID] = [:]
  private var completed: Set<ItemID> = []
  private var news: [(copy: Int, clip: ItemID?)] = []

  /// What became of a copy, for `CaptureService.onCopy`.
  func note(_ copy: Int, _ clip: ItemID?) { lock.withLock { news.append((copy, clip)) } }
  func takeNews() -> [(copy: Int, clip: ItemID?)] { lock.withLock { defer { news = [] }; return news } }
  var newest: Copy? { lock.withLock { copy } }
  var last: Copy? { lock.withLock { ended } }
  /// The history was cleared, so nothing more of the copies up to this one is saved.
  func clear(_ changeCount: Int) { lock.withLock { clearedUpTo = max(clearedUpTo, changeCount) } }
  func isCleared(_ copy: Copy) -> Bool { lock.withLock { copy.polled.changeCount <= clearedUpTo } }
  /// Copies that weren't to be saved are left alone. `first`: the look before this one.
  func set(_ polled: PolledCapture, _ types: Set<String>, _ outcome: IngestOutcome?, missing: Set<NamedFormat>, by settings: Settings?, after first: Copy? = nil,
           isInitial: Bool = false) {
    func copy(_ clip: ItemID?, isNew: Bool) -> Copy {
      Copy(polled: polled, types: types, clip: clip, isNewClip: isNew, missing: missing, isInitial: isInitial)
    }
    var copy: Copy? = switch outcome {
    case .stored(let id)?: copy(id, isNew: true)
    case .merged(let id)?: copy(id, isNew: first?.clip == id && first?.isNewClip == true)
    case .skipped(.noUsableRepresentation)?: copy(nil, isNew: false)
    case nil where isInitial: copy(nil, isNew: false) // The history has it already. The rest can make it another one.
    // Orbit takes nothing more of it, but its app can still say that the saved clip has to go.
    case .skipped(.paused)? where first?.clip != nil, .skipped(.ignoreNext)? where first?.clip != nil:
      copy(first?.clip, isNew: first?.isNewClip == true)
    default: nil
    }
    copy?.isKnown = outcome == nil
    if case .skipped? = outcome {} else { copy?.judgedBy = settings }
    lock.withLock {
      if let first {
        copy?.read = first.read
        copy?.isAsked = first.isAsked && !asksAgain
      }
      if first?.isLast == true { ended = copy } else { (self.copy, ended) = (copy, nil) }
    }
  }
  /// `again`: it is about to be read once more.
  func finish(_ seen: Copy, again: Bool, isLast: Bool, isPlaced: Bool, isAsked: Bool) {
    lock.withLock {
      second = again ? seen : nil
      second?.isLast = isLast
      second?.isPlaced = isPlaced
      second?.isAsked = isAsked
      ended = again ? nil : seen
      copy = nil
      asksAgain = false
    }
  }
  /// `askAgain` came while the copy was being read.
  private var asksAgain = false
  /// Another write is about to come.
  func askAgain() {
    lock.withLock {
      asksAgain = true
      copy?.isAsked = false
      ended?.isAsked = false
    }
  }
  /// Its app didn't answer in time: the copy is as it was.
  func putBack(_ seen: Copy) {
    var copy = seen
    lock.withLock {
      copy.isAsked = seen.isAsked && !asksAgain
      if seen.isLast { ended = copy } else { (self.copy, ended) = (copy, nil) }
    }
  }
  /// The half became a part of an older clip that equals the whole copy.
  func join(_ half: ItemID, into clip: ItemID) { lock.withLock { joined[half] = clip } }
  func takeJoined() -> [ItemID: ItemID] { lock.withLock { defer { joined = [:] }; return joined } }
  /// The clip got the rest of its copy and kept its ID.
  func complete(_ clip: ItemID) { lock.withLock { _ = completed.insert(clip) } }
  func takeCompleted() -> Set<ItemID> { lock.withLock { defer { completed = [] }; return completed } }
  func removed() { lock.withLock { isRemoved = true } }
  func takeRemoved() -> Bool { lock.withLock { defer { isRemoved = false }; return isRemoved } }
  /// The look at the rest of a copy was refused and is made again.
  func resume(_ half: Copy, as polled: PolledCapture) {
    var half = half
    half.polled = polled
    lock.withLock { second = half }
  }
  func takeSecond(of polled: PolledCapture) -> Copy? {
    lock.withLock {
      guard let second, second.polled == polled else { return nil }
      self.second = nil
      return second
    }
  }
}

/// How long to leave a store alone that refused a write. Each pause is twice as long as the one before,
/// up to a minute.
private func pauseAfter(tries: Int) -> Duration { .seconds(min(60, 1 << min(tries, 6))) }

/// The newest copy while the store refuses it. It is still on the clipboard, so it can be tried again.
private final class RefusedCopy: @unchecked Sendable {
  struct Copy {
    let polled: PolledCapture
    /// It was the look at launch.
    let isInitial: Bool
    /// The first half of it, which is saved.
    let half: ReadCopy.Copy?
    var tries = 0
    /// How often it couldn't be read. That says nothing about the store, and the next look reads it anew.
    var unread = 0
    /// The last try couldn't read it, so no rule has judged what is new.
    var isUnread = false
    /// What it had when the rules passed it and only the write was refused.
    var judged: Set<String> = []
    /// What its app had named and not given at that try.
    var missing: Set<String> = []
    var next = ContinuousClock.now
    /// It was tried, and is still not saved.
    var isWaiting: Bool { tries + unread > 0 }
  }
  private let lock = NSLock()
  private var copy: Copy?
  /// The newest copy that isn't to be tried again.
  private var settled = Int.min
  /// After that many looks a copy that can't be read counts as refused, and the user is told.
  private static let unreadLimit = 3

  var newest: Copy? { lock.withLock { copy } }
  /// A copy is about to be saved. Until `end` it counts as refused.
  func begin(_ polled: PolledCapture, isInitial: Bool, half: ReadCopy.Copy?) {
    lock.withLock {
      guard polled.changeCount > settled else { return copy = nil }
      let before = copy?.polled.changeCount == polled.changeCount ? copy : nil
      copy = Copy(polled: polled, isInitial: isInitial, half: half, tries: before?.tries ?? 0, unread: before?.unread ?? 0,
                  judged: before?.judged ?? [], missing: before?.missing ?? [])
    }
  }
  /// The store refused the copy after its rules had passed it with these types. What is `missing` counts as judged only
  /// if it was missing at the try before too, or an app that never gives it would hold the half for ever.
  func judge(_ types: Set<String>, missing: Set<String>) {
    lock.withLock {
      let before = copy?.missing ?? []
      copy?.judged = types.subtracting(missing.subtracting(before))
      copy?.missing = missing
    }
  }
  /// Saved, or not to be.
  func end() { lock.withLock { copy = nil } }
  /// How often it was refused by now, or nil if it isn't to be tried again. 0: it couldn't be read, and the next
  /// look tries that again at once.
  func refused(isUnread: Bool) -> Int? {
    lock.withLock {
      guard var refused = copy else { return nil }
      refused.isUnread = isUnread
      if isUnread, refused.unread < Self.unreadLimit {
        refused.unread += 1
        copy = refused
        return 0
      }
      refused.next = .now + pauseAfter(tries: refused.tries)
      refused.tries += 1
      copy = refused
      return refused.tries
    }
  }
  /// Nothing up to `changeCount` is tried again. Answers whether a copy was waiting. Its half goes back to `read`, as
  /// that can still be marked as secret.
  @discardableResult func settle(_ changeCount: Int, _ read: ReadCopy) -> Bool {
    let copy = lock.withLock {
      settled = max(settled, changeCount)
      defer { copy = nil }
      return copy
    }
    if let copy, copy.isWaiting, let half = copy.half { read.putBack(half) }
    return copy != nil
  }
}

/// Polls `changeCount` adaptively (SPEC capture pipeline 1, DD-26, F043) and hands changes
/// to ClipCore off the main thread.
///
/// Uses `PollScheduler` to run one timer at 0.5 s while active (HID idle < 60 s) and 2 s
/// after 60 s idle, with ~20 % tolerance. Stops polling while the screen is locked or the
/// display/system is asleep, and performs one immediate poll when resuming on unlock or wake.
@MainActor
final class CaptureService {
  nonisolated static let lastHandledChangeCountKey = "OrbitLastHandledPasteboardChangeCount"
  nonisolated static let unsavedCopySourceKey = "OrbitUnsavedCopySource"

  /// This app instance's one serial queue for history writes. Captures and their retention run
  /// here; `HistoryWriters` puts drops and confirmed clears on it too.
  let workQueue = DispatchQueue(label: "com.sunnybagal.orbit.capture", qos: .utility)
  private let scheduler: PollScheduler
  private let coordinator: CaptureRetentionCoordinator
  private let captureCurrentOnStart: Bool
  private let handled: HandledCopies
  /// The look at launch passes over a copy that no earlier launch saw: a pause ran, or Ignore Next Copy
  /// was on, when Orbit stopped.
  var skipsUnseenAtStart = false
  private let read = ReadCopy()
  private let refused = RefusedCopy()
  /// The tries to delete the clips that the store refused to delete.
  private var removal = (isRunning: false, tries: 0, next: ContinuousClock.now)
  /// The copy whose refusal has already held up a write by Orbit.
  private var heldUp: Int?
  private let pasteboard: NSPasteboard
  private let store: ClipStore
  let sealBudget = SealedSnapshotBudget()
  /// Reads each polled pasteboard in poll order, right away, ahead of any work queued on `workQueue`.
  private let sealQueue = DispatchQueue(label: "com.sunnybagal.orbit.capture-seal", qos: .userInitiated)
  private let initialTracker = InitialCaptureTracker()
  private var timer: Timer?
  private var scheduledInterval: TimeInterval?
  private var workspaceObservers: [NSObjectProtocol] = []
  private var distributedObservers: [NSObjectProtocol] = []
  private var lastChangeCount: Int
  /// The app in front since the last look or change of apps.
  private var front: String?
  /// Where the newest copy can have been made.
  private var newestApps: [String?] = []
  /// Orbit's own last write. Nothing on the clipboard is lost by writing over it.
  private var ownChangeCount: Int?
  /// The last text Orbit wrote that was new to the history.
  private var newTextCount: Int?
  /// Orbit's last writes, also the texts it wrote that are new to the history.
  private var written: [Int] = []
  /// The change count of the clipboard now.
  var clipboard: Int { pasteboard.changeCount }
  /// Copies taken since nothing was in flight, without those that aren't to be saved.
  private var unsaved: Set<Int> = []
  /// How many copies couldn't be saved.
  private(set) var failures = 0
  /// The timed poll runs, so `onTick` is being called.
  var isPolling: Bool { timer != nil }
  /// Called on the main thread at each timed poll, so other light work can share its wake.
  /// True while the poll runs at its idle rate.
  var onTick: ((_ idle: Bool) -> Void)?
  /// Called on the main thread when polling resumes after a lock or sleep.
  var onResume: (() -> Void)?
  /// The screen is locked or asleep, or another user's session is in front.
  var isPaused: Bool { scheduler.isPaused }
  /// Called on the main thread after an item was stored, merged, or touched.
  var onChange: (() -> Void)?
  /// Called on the main thread when a copy was saved (stored or merged).
  var onSaved: (() -> Void)?
  /// Called on the main thread with the change count of a copy and the clip it became, at every look at it, or
  /// with nil when it turned out not to be for the history. Never for what Orbit itself wrote.
  var onCopy: ((_ changeCount: Int, _ clip: ItemID?) -> Void)?
  /// Called on the main thread when a copy couldn't be saved, once per copy. It is tried again while it
  /// is still on the clipboard.
  var onSaveFailed: ((StorageFailure) -> Void)?
  /// Called on the main thread after background retention evicted one or more items.
  var onEviction: (() -> Void)?
  /// Captures in flight, for Return to wait on (user story 28).
  var gate: PasteGate { coordinator.gate }
  /// Called on the main thread when a failed capture dropped a waiting Return.
  var onWaitingReturnDropped: (() -> Void)?
  var onRegexTimeout: (() -> Void)?
  /// Called on the main thread when pause or Ignore Next Copy changed late, behind a copy being saved.
  var onLateChange: (() -> Void)?
  /// Called on the main thread after Ignore Next Copy skipped a copy.
  var onIgnoreNextSkipped: (() -> Void)?

  // Privacy: log outcomes, counts, and per-type read timings (UTI + ms) only; never content (CLAUDE.md).
  private let log: Logger

  /// Only probes pass `pasteboard` (they must stay off the real clipboard) and `beforeIngest`
  /// (it throws to stand in for a full disk).
  init(store: ClipStore, captureCurrentOnStart: Bool = false, defaults: UserDefaults = .standard,
       pasteboard: NSPasteboard = .general, beforeIngest: (@Sendable () throws -> Void)? = nil) {
    let captureLog = Logger(subsystem: "com.sunnybagal.orbit", category: "capture")
    self.log = captureLog
    self.captureCurrentOnStart = captureCurrentOnStart
    let handled = HandledCopies(defaults, isKept: captureCurrentOnStart)
    self.handled = handled
    PasteboardData.isSetUp()
    self.pasteboard = pasteboard
    self.store = store
    self.scheduler = PollScheduler(idleSeconds: Self.hidIdleSeconds)
    let tracker = self.initialTracker, read = self.read, refused = self.refused
    self.coordinator = CaptureRetentionCoordinator(
      store: store,
      workQueue: workQueue,
      ingest: { snapshot, polled in
        let isInitial = tracker.consume(changeCount: polled.changeCount)
        let first = isInitial ? nil : read.takeSecond(of: polled)
        if snapshot is UnansweredCopy {
          if let first { read.putBack(first) }
          if first?.isLast == true { store.endLook() }
          return nil
        }
        refused.begin(polled, isInitial: isInitial, half: first)
        var isDone = false
        // It isn't to be tried again, but its half can still be marked as secret.
        defer { if !isDone, let first, refused.newest == nil { read.putBack(first) } }
        try beforeIngest?()
        let outcome: IngestOutcome?, settings = polled.applying(store.settings)
        // A copy that couldn't be read is neither empty nor judged. What its types alone decide is asked as always.
        var asked = settings
        if first != nil { (asked.paused, asked.ignoreNextCopy) = (false, false) } // the rest of a saved copy is judged then too
        let needsData = SealedCapture.mayRead(types: snapshot.allTypes, settings: asked)
        func requireRead() throws {
          if needsData, polled.matches(snapshot), (snapshot as? any TimedPasteboardSnapshot)?.hasFailed == true { throw UnreadCopy() }
        }
        try requireRead()
        if isInitial || first?.isInitial == true && first?.clip == nil {
          guard polled.matches(snapshot) else { refused.end(); isDone = true; return nil }
          outcome = try store.ingestInitial(snapshot, context: polled.context)
          try requireRead()
          read.set(polled, snapshot.allTypes, outcome, missing: store.lastMissing, by: settings, after: first, isInitial: true)
        } else if let first {
          do {
            outcome = try store.ingest(snapshot, polled: polled, completing: first.clip, halfWasOlder: !first.isNewClip,
                                       missing: first.types == snapshot.allTypes ? first.missing : [])
          } catch { refused.judge(snapshot.allTypes, missing: Set(store.lastMissing.map(\.type))); throw error }
          try requireRead()
          let missing = store.lastMissing
          if first.isNewClip, let clip = first.clip {
            if case .merged(let whole)? = outcome, whole != clip { read.join(clip, into: whole) }
            // Only what came after it was read says that it isn't to be saved.
            if case .skipped(let reason)? = outcome, CaptureService.takesBack(clip, reason, isPlaced: first.isPlaced, in: store) {
              store.removeSecret(clip)
              read.removed()
            }
          } else if first.clip != nil, case .skipped(let reason)? = outcome, reason.isSecret {
            read.removed() // The older clip gave the copy back, so the lists read it again.
          }
          if let clip = first.clip, snapshot is MarkedCopy { store.endMark(on: clip) }
          if let clip = first.clip, outcome == .merged(clip) { read.complete(clip) }
          var seen = outcome, judgedBy: Settings? = settings
          if outcome == nil, let clip = first.clip, !missing.isEmpty, missing == first.missing {
            (seen, judgedBy) = (.merged(clip), first.judgedBy) // Nothing came, so nothing was judged or written.
          } else if outcome == nil, first.isNewClip, let clip = first.clip, store.pendingDeleteIDs.contains(clip) {
            // Deleted in the Library meanwhile, and Undo can bring it back: it gets the rest too, from another look as well.
            seen = .merged(clip)
            DispatchQueue.main.async { OrbitWorkspace.shared.completed([clip]) }
          }
          read.set(polled, snapshot.allTypes, seen, missing: missing, by: judgedBy, after: first)
          if first.isLast { store.endLook() }
        } else {
          outcome = try store.ingest(snapshot, polled: polled)
          try requireRead()
          read.set(polled, snapshot.allTypes, outcome, missing: store.lastMissing, by: settings)
        }
        refused.end()
        isDone = true
        switch outcome {
        case .stored(let clip)?, .merged(let clip)?: read.note(polled.changeCount, clip)
        case .skipped(let reason)? where reason.isSecret: read.note(polled.changeCount, nil)
        default: break
        }
        // Without an outcome the poll was late, unless this was the look at launch: it is stored already.
        if polled.matches(snapshot), outcome != .skipped(.changedDuringCapture) { handled.add(polled.changeCount) }
        // Persisted at notice level so a silent capture stop can be diagnosed later.
        if let notice = CaptureService.skipNotice(for: outcome) {
          captureLog.notice("\(notice, privacy: .public)")
        }
        if PasteboardReadTimingPolicy.shouldLog(outcome: outcome),
           let live = snapshot as? any TimedPasteboardSnapshot {
          for timing in live.drainReadTimings() {
            let ms = String(format: "%.2f", timing.durationMilliseconds)
            captureLog.debug("read type=\(timing.type, privacy: .public) ms=\(ms, privacy: .public)")
          }
        }
        return outcome
      }
    )
    lastChangeCount = pasteboard.changeCount
    wireCoordinator()
  }

  /// Whether the first half of a copy goes, now that the whole of it was skipped. If only a rule for
  /// texts says so, a half that the user has pinned, put on a shelf or queued by then stays.
  nonisolated private static func takesBack(_ half: ItemID, _ reason: SkipReason, isPlaced: Bool, in store: ClipStore) -> Bool {
    switch reason {
    case .concealed, .transient, .autoGenerated, .ignoredType, .ignoredApp: true
    // A rule that ran out of time counts as a match.
    case .regexMatch, .regexTimeout: !isPlaced && (try? store.summary(half).isPinned) != true
    default: false
    }
  }

  /// The public notice for a copy that wasn't stored: the reason only. Never content, and no app
  /// bundle ID: the frontmost app isn't necessarily the one an app rule matched (the source
  /// marker wins), and which apps the user works in isn't Orbit's to log.
  nonisolated static func skipNotice(for outcome: IngestOutcome?) -> String? {
    guard case .skipped(let reason)? = outcome else { return nil }
    return "skipped reason=\(reason.rawValue)"
  }

  func start() {
    guard !scheduler.isStarted else { return }
    installObservers()
    ClipboardDoor.watch(pasteboard, with: self)
    front = Self.frontmostApp
    store.setCaptureChangeOrder { [weak self] change in
      MainActor.assumeIsolated { if let self { self.afterCopies(change) } else { change() } }
    }
    apply(scheduler.start())
    coordinator.scheduleLaunchRetention()
    if captureCurrentOnStart {
      let current = pasteboard.changeCount
      lastChangeCount = current
      if StartupCaptureDecision.shouldCapture(savedChangeCount: handled.saved, currentChangeCount: current) {
        captureInitialClipboard(changeCount: current)
      } else {
        handled.add(current)
      }
    }
  }

  /// Persists the `changeCount` produced by an own write without advancing `lastChangeCount`,
  /// so the running poll still touches the item while a quick quit/relaunch won't re-ingest it.
  /// Only `ClipboardDoor` calls this, which knows which write was Orbit's.
  func wrote(_ changeCount: Int) {
    ownChangeCount = changeCount
    handled.add(changeCount)
  }

  /// Orbit wrote a text that isn't in the history yet: the poll takes it, whatever Ignore Next Copy says.
  func wroteNew(_ changeCount: Int) { newTextCount = changeCount }

  /// Every write by Orbit, before a poll can see it. One write follows another faster than it is saved.
  func noteWrite(_ changeCount: Int) { written = written.suffix(15) + [changeCount] }

  private func tellCopies() {
    for (copy, clip) in read.takeNews() where !written.contains(copy) { onCopy?(copy, clip) }
  }

  /// The history was cleared: a copy from before that isn't taken at the next launch, saved or not.
  func passOver() { handled.add(lastChangeCount) }

  /// The person has just confirmed a clear: a copy from before that isn't tried again, or it would come
  /// back behind the clear. One that is being saved now is ahead of it.
  func giveUp() {
    refused.settle(lastChangeCount, read)
    read.clear(lastChangeCount)
  }

  /// A copy that is to be saved isn't yet.
  var isSaving: Bool { gate.capturesInFlight > 0 && !unsaved.isEmpty }
  /// A copy is being read or saved, also one that isn't to be kept.
  var isJudging: Bool { gate.capturesInFlight > 0 || isUnjudged }
  /// A saved half got something that a rule can judge, and it couldn't be read, or it came after the store refused the
  /// rest. Until a rule has judged it, the half goes nowhere. What was judged and only not saved holds up nothing.
  private var isUnjudged: Bool {
    guard let copy = refused.newest, let half = copy.half, half.clip != nil else { return false }
    let (types, count) = LivePasteboardSnapshot.look(at: pasteboard)
    return count == copy.polled.changeCount
      && Self.isNewToRules(copy.isUnread ? types : types.subtracting(copy.judged), half, copy.polled.applying(store.settings))
  }

  /// Takes a copy that the poll hasn't seen, and what was added since to one that it has: a mark as
  /// secret can come late, and after a write by Orbit nobody could see it any more.
  /// The change count, or `nil` while a copy is being saved.
  func look() -> Int? {
    let count = pasteboard.changeCount
    if count == lastChangeCount {
      // Orbit is about to write over it. If the store still refuses it, only the first such write waits.
      if count != ownChangeCount, let copy = refused.newest, copy.isWaiting, heldUp != count || isUnjudged, tryAgain(atOnce: true) {
        heldUp = count
      } else { lookAgain(beforeWrite: true) }
    } else if count != ownChangeCount { captureNow() }
    return isSaving || isUnjudged ? nil : count
  }

  /// The next `look` asks once more for what the copy named and didn't give.
  func askAgain() { read.askAgain() }

  /// Takes what `look` would take, for a clip that is leaving Orbit another way. The copy stays on the
  /// clipboard, so this is never the last look at it.
  func glance() {
    let count = pasteboard.changeCount
    if count == lastChangeCount { lookAgain(mayEnd: false) } else if count != ownChangeCount { captureNow() }
  }

  /// Takes a copy that the poll hasn't seen, and runs `change` once every copy so far has been judged.
  /// The queue keeps the order, so a copy made after `change` was asked for is judged by the new setting.
  private func afterCopies(_ edit: @escaping @Sendable () -> Void) {
    poll()
    let count = lastChangeCount
    let change: @Sendable () -> Void = { [store, refused, read, handled] in
      edit()
      let settings = refused.newest?.polled.applying(store.settings) ?? store.settings
      // Nothing is saved from here on, so a copy that the store still refuses stays out for good.
      if settings.paused || settings.ignoreNextCopy, refused.settle(count, read) { handled.add(count) }
    }
    guard gate.capturesInFlight > 0 else { return change() }
    workQueue.async { [weak self] in
      change()
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.onLateChange?() } }
    }
  }

  func stop() {
    ClipboardDoor.unwatch(pasteboard, self)
    removeObservers()
    apply(scheduler.stop())
  }

  func drain() async { await coordinator.drain() }

  /// Enqueues an off-main retention pass after an out-of-band save such as drop-to-notch.
  func scheduleRetention(at date: Date = Date()) {
    finishRemovals(atOnce: true)
    coordinator.scheduleRetention(at: date)
  }

  /// Opening the panel: capture a pending change now instead of waiting for the timer.
  /// Also clears any stuck sleep/lock pause state if macOS dropped a wake/unlock pair.
  func captureNow() {
    if scheduler.isPaused {
      clearPauseReasons([.screenLocked, .displayAsleep, .systemAsleep, .sessionInactive])
    }
    poll()
  }

  private static func hidIdleSeconds() -> TimeInterval {
    guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
    return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
  }

  private func installObservers() {
    let workspace = NSWorkspace.shared.notificationCenter
    let workspaceEvents: [(Notification.Name, Bool, [PollScheduler.PauseReasons])] = [
      (NSWorkspace.screensDidSleepNotification, true, [.displayAsleep]),
      (NSWorkspace.screensDidWakeNotification, false, [.displayAsleep, .systemAsleep]),
      (NSWorkspace.willSleepNotification, true, [.systemAsleep]),
      (NSWorkspace.didWakeNotification, false, [.systemAsleep]),
      (NSWorkspace.sessionDidResignActiveNotification, true, [.sessionInactive]),
      (NSWorkspace.sessionDidBecomeActiveNotification, false, [.sessionInactive]),
    ]
    workspaceObservers = workspaceEvents.map { name, shouldPause, reasons in
      workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          if shouldPause, let reason = reasons.first {
            self.apply(self.scheduler.pause(reason: reason))
          } else {
            self.clearPauseReasons(reasons)
          }
        }
      }
    }

    workspaceObservers.append(workspace.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] note in
      let app = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
      MainActor.assumeIsolated { self?.appChanged(to: app) }
    })

    let distributed = DistributedNotificationCenter.default()
    let lockEvents: [(Notification.Name, Bool)] = [
      (Notification.Name("com.apple.screenIsLocked"), true),
      (Notification.Name("com.apple.screenIsUnlocked"), false),
    ]
    distributedObservers = lockEvents.map { name, shouldPause in
      distributed.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          if shouldPause {
            self.apply(self.scheduler.pause(reason: .screenLocked))
          } else {
            self.clearPauseReasons([.screenLocked, .sessionInactive, .displayAsleep, .systemAsleep])
          }
        }
      }
    }
  }

  /// What is new on the clipboard now was copied in the app before this one. If Orbit was too busy to
  /// look for longer than a poll takes, it can be from either.
  private func appChanged(to app: String?) {
    let wasBusy = timer.map { $0.fireDate.timeIntervalSinceNow < -$0.tolerance } ?? false
    poll(copiedIn: wasBusy ? [front, app] : [front])
    front = app
  }

  private static var frontmostApp: String? { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }

  private func clearPauseReasons(_ reasons: [PollScheduler.PauseReasons]) {
    var pollNow = false
    var schedule: PollScheduler.Schedule = .paused
    for reason in reasons {
      let action = scheduler.resume(reason: reason)
      pollNow = pollNow || action.pollNow
      schedule = action.schedule
    }
    apply(PollScheduler.Action(pollNow: pollNow, schedule: schedule))
    if pollNow { onResume?() }
  }

  private func removeObservers() {
    let workspace = NSWorkspace.shared.notificationCenter
    workspaceObservers.forEach(workspace.removeObserver)
    workspaceObservers.removeAll()
    let distributed = DistributedNotificationCenter.default()
    distributedObservers.forEach(distributed.removeObserver)
    distributedObservers.removeAll()
  }

  private func apply(_ action: PollScheduler.Action) {
    if action.pollNow { poll() }
    switch action.schedule {
    case .paused:
      invalidateTimer()
    case .poll(let spec):
      guard timer == nil || scheduledInterval != spec.interval else { return }
      invalidateTimer()
      let timer = Timer(timeInterval: spec.interval, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.apply(self.scheduler.tick())
          guard !self.isPaused else { return }
          self.onTick?(self.scheduler.currentInterval == self.scheduler.config.idleInterval)
        }
      }
      timer.tolerance = spec.tolerance
      RunLoop.main.add(timer, forMode: .common)
      self.timer = timer
      self.scheduledInterval = spec.interval
    }
  }

  private func invalidateTimer() {
    timer?.invalidate()
    timer = nil
    scheduledInterval = nil
  }

  private func wireCoordinator() {
    coordinator.onChange = { [weak self] in
      MainActor.assumeIsolated { self?.onChange?() }
    }
    coordinator.onSaved = { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.tellCopies() // before the join, which moves places in the queue
        let joined = self.read.takeJoined()
        if !joined.isEmpty { OrbitWorkspace.shared.join(joined) }
        let completed = self.read.takeCompleted()
        if !completed.isEmpty { OrbitWorkspace.shared.completed(completed) }
        self.onSaved?()
        self.finishRemovals(atOnce: true)
      }
    }
    coordinator.onEviction = { [weak self] _ in
      MainActor.assumeIsolated { self?.onEviction?() }
    }
    coordinator.onWaitingReturnDropped = { [weak self] in
      MainActor.assumeIsolated { self?.onWaitingReturnDropped?() }
    }
    coordinator.onStaleCapture = { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        // Only log and re-poll when the pasteboard actually advanced; an initial launch
        // check returning nil for already-stored content leaves changeCount unchanged.
        guard self.pasteboard.changeCount != self.lastChangeCount else { return }
        self.log.debug("dropped: pasteboard changed during capture")
        self.poll()
      }
    }
    // Privacy (SPEC required tests / issue 122): nothing about a skipped copy is logged.
    coordinator.onSkipped = { [weak self] reason in
      MainActor.assumeIsolated { self?.tellCopies() }
      MainActor.assumeIsolated { if let self, self.read.takeRemoved() { self.onEviction?(); self.finishRemovals(atOnce: true) } }
      if reason == .ignoreNext { MainActor.assumeIsolated { self?.onIgnoreNextSkipped?() } }
      guard reason == .regexTimeout else { return }
      MainActor.assumeIsolated { self?.onRegexTimeout?() }
    }
    coordinator.onIngestError = { [weak self] error in
      MainActor.assumeIsolated {
        let failure = StorageFailure(error)
        self?.failures += 1
        guard let self, (self.refused.refused(isUnread: error is UnreadCopy) ?? (error is UnreadCopy ? 0 : 1)) == 1 else { return }
        self.log.error("ingest failed: \(failure.rawValue, privacy: .public)")
        self.onSaveFailed?(failure)
      }
    }
    coordinator.onRetentionError = { [weak self] error in
      MainActor.assumeIsolated {
        self?.log.error("retention failed: \(String(describing: type(of: error)), privacy: .public)")
      }
    }
  }

  /// How long a write waits for an app that is asked once more for a copy that is saved already.
  static let answerLimit: TimeInterval = 0.1
  /// The copy whose app was asked so and is still answering. It isn't asked so again meanwhile, and no other app is
  /// asked this way, or questions could pile up behind an app that never answers.
  private var openQuestion: Int?

  /// Every clipboard capture enters here. Not private so a probe can submit one without polling.
  /// The copy is listed here, on the main thread, which asks its app for nothing. Its data is read at the
  /// poll, on `sealQueue`, not later on `workQueue`: a held capture queue (a long index rewrite) would
  /// otherwise read it seconds later and keep only the newest copy. Not on the main thread: a source that
  /// renders its data lazily would stall the UI.
  /// `isRest`: a look at what came later. A write by Orbit waits for it, whatever comes of it: until then
  /// the clip that it can take back is still there. `marked`: the types, if they say already that it is secret.
  /// `isAsked`: the copy is saved already, and its app has `answerLimit` for the rest, as the person waits for a paste.
  func submit(_ polled: PolledCapture, isRest: Bool = false, marked: Set<String>? = nil, isAsked: Bool = false) {
    let sealed = SealedSnapshotFuture()
    // Such a question takes no room from the next copies.
    let store = store, budget = isAsked ? SealedSnapshotBudget() : sealBudget, count = polled.changeCount
    // Ignore Next Copy covers one copy, so with others in line it isn't known yet which.
    let isFirst = gate.capturesInFlight == 0
    if isFirst { unsaved = [] }
    if count != ownChangeCount { unsaved.insert(count) }
    if let marked {
      let copy = MarkedCopy(changeCount: count, types: marked)
      return coordinator.submitCapture(polled: polled) { copy }
    }
    let first = LivePasteboardSnapshot(pasteboard), listed = ContinuousClock.now
    // Its app can still be answering long after the paste. The next copies are read meanwhile.
    let queue = isAsked ? DispatchQueue(label: "com.sunnybagal.orbit.capture-ask", qos: .userInitiated) : sealQueue
    if isAsked { openQuestion = count }
    queue.async { [weak self] in
      // It waited for the copy before. A mark can have come since, and the next copy can be here before anyone looks.
      // A mark that is listed already says all, and a new list could be the next copy's.
      let settings = polled.applying(store.settings), isMarked = Self.canTakeBack(first.allTypes, settings, byName: false)
      let waited = !isMarked && ContinuousClock.now - listed > .milliseconds(5)
      let copy = waited ? DispatchQueue.main.sync { MainActor.assumeIsolated { self.map { LivePasteboardSnapshot($0.pasteboard) } } } ?? first : first
      var isSkipped = false
      var snapshot = SealedPasteboardSnapshot.take(
        copy, polledChangeCount: count, settings: settings,
        frontmostApp: polled.context.frontmostAppBundleID, budget: budget, onSkip: {
          isSkipped = true
          guard !isRest, isFirst || !settings.ignoreNextCopy else { return }
          DispatchQueue.main.async { MainActor.assumeIsolated { _ = self?.unsaved.remove(count) } }
        })
      // A picture is read only when it is saved, which has no limit. So its app has to give it here. Never a newer copy's.
      if isAsked, !isSkipped, snapshot.changeCount == count, snapshot.currentChangeCount == count, let type = SealedCapture.chosenImage(types: snapshot.allTypes) {
        _ = snapshot.items.first { $0.types.contains(type) }?.data(forType: type)
      }
      // Reading it took a while too. If the next copy is here already, nobody can tell, and it counts as it was read.
      if !isSkipped, snapshot.changeCount == count {
        let now = DispatchQueue.main.sync { MainActor.assumeIsolated { self.map { LivePasteboardSnapshot.look(at: $0.pasteboard) } } }
        if let now, now.changeCount == count, Self.canTakeBack(now.types, settings, byName: false) {
          snapshot = MarkedCopy(changeCount: count, types: now.types)
        }
      }
      sealed.set(snapshot)
      if isAsked { DispatchQueue.main.async { MainActor.assumeIsolated { self?.openQuestion = nil } } }
    }
    if isAsked { sealed.set(UnansweredCopy(changeCount: count), after: Self.answerLimit) }
    coordinator.submitCapture(polled: polled) { sealed.value }
  }

  /// The app in front now isn't where the copy was made, so it says nothing about it.
  private func captureInitialClipboard(changeCount count: Int, at date: Date = Date()) {
    let source = handled.source(of: count)
    if skipsUnseenAtStart, source == nil { return handled.add(count) }
    initialTracker.arm(changeCount: count)
    let polled = PolledCapture(
      changeCount: count,
      context: CaptureContext(
        frontmostAppBundleID: source ?? Self.unknownApp(in: store.settings), now: date))
    submit(polled)
  }

  /// What a copy counts as when nobody knows its app: made in an app that the user chose to ignore, so
  /// it stays out unless it names its app itself. Nil if they chose none; it is then saved without an
  /// app. An allowlist keeps nil out by itself.
  private static func unknownApp(in settings: Settings) -> String? {
    guard !settings.ignoreAllAppsExceptListed else { return nil }
    let ownEntries = Settings().ignoredApps
    return settings.ignoredApps.first { !ownEntries.contains($0) }
  }

  /// Reads the newest copy once more if its app has added to it since. Costs one look at the list of
  /// types per copy, at a poll that runs anyway. A look in the first 100 ms isn't the last one.
  /// Not `mayEnd`: a clip is leaving Orbit another way, so the copy is looked at after its last look too.
  /// `beforeWrite`: Orbit is about to write over it. The same, and it is asked for what is missing whenever
  /// that is.
  /// If the rest of a copy was refused, `tryAgain` sees to that. A mark isn't kept waiting for it: it is all in the types.
  private func lookAgain(mayEnd: Bool = true, beforeWrite: Bool = false) {
    let newest = read.newest, waiting = refused.newest.flatMap { $0.isWaiting && gate.capturesInFlight == 0 ? $0.half : nil }
    let isRefused = newest == nil && waiting != nil
    guard scheduler.isStarted, let copy = newest ?? waiting ?? (beforeWrite || !mayEnd ? read.last : nil), copy.polled.changeCount == lastChangeCount else { return }
    let isLast = mayEnd && ContinuousClock.now - copy.read > .milliseconds(100)
    let (types, count) = LivePasteboardSnapshot.look(at: pasteboard), settings = copy.polled.applying(store.settings)
    // The next copy came just now, and these can be its types. The next poll takes it.
    guard count == copy.polled.changeCount else { return }
    // Its types may have been there and their data not.
    let lacksData = (copy.clip == nil && !copy.isKnown || !copy.missing.isEmpty) && !types.isEmpty
    let isMore = types != copy.types || lacksData && (newest != nil && isLast || beforeWrite && !copy.isAsked)
    // While Orbit saves nothing, only what can take the saved clip back is worth a look. After a clear only
    // a mark is: the name of an app that isn't ignored would bring the copy back.
    let isCleared = read.isCleared(copy), isOff = settings.paused || settings.ignoreNextCopy || isCleared
    let isMarked = copy.clip != nil && Self.canTakeBack(types, settings, byName: false)
    // A rule could judge what is new. That goes first: it is read however long it takes, also while a question is open.
    let isJudged = Self.isNewToRules(types, copy, settings)
    let again = isRefused ? isMarked : isMore && (isMarked || isJudged || openQuestion != copy.polled.changeCount) && (!isOff || copy.clip != nil && Self.canTakeBack(types, settings, byName: !isCleared))
    guard again || isLast && !isRefused else { return }
    read.finish(copy, again: again, isLast: isLast, isPlaced: again && Self.isPlaced(copy.clip), isAsked: copy.isAsked || beforeWrite && again)
    guard again else { return store.endLook() }
    // Orbit can end while the capture queue is stuck, and the next launch doesn't look at this copy again.
    if isMarked, copy.isNewClip, let clip = copy.clip { store.noteMark(on: clip) }
    // The write waits as long as it takes if it could lose the copy.
    submit(copy.polled, isRest: true, marked: isMarked ? types : nil, isAsked: beforeWrite && copy.clip != nil && !isJudged && openQuestion == nil)
  }

  /// Tries again to delete the clips that the store refused to delete. One try at a time, so that
  /// no copy waits behind many. `atOnce`: a write has just worked, or a clip is new among them.
  private func finishRemovals(atOnce: Bool = false) {
    guard store.hasUnfinishedRemovals else { return }
    if atOnce { (removal.tries, removal.next) = (0, .now) }
    guard !removal.isRunning, ContinuousClock.now >= removal.next else { return }
    removal.isRunning = true
    workQueue.async { [weak self, store] in
      store.finishRemovals()
      let isDone = !store.hasUnfinishedRemovals
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self else { return }
          self.removal = isDone ? (false, 0, .now) : (false, self.removal.tries + 1, .now + pauseAfter(tries: self.removal.tries))
        }
      }
    }
  }

  /// Tries to save the newest copy once more if the store refused it, at a poll that runs anyway. All
  /// that can keep a copy out is asked again. Answers whether it is being tried.
  private func tryAgain(atOnce: Bool = false) -> Bool {
    guard scheduler.isStarted, gate.capturesInFlight == 0, let copy = refused.newest else { return false }
    let count = copy.polled.changeCount, settings = copy.polled.applying(store.settings)
    guard count == lastChangeCount else { refused.end(); return false }
    guard !settings.paused, !settings.ignoreNextCopy else {
      if refused.settle(count, read) { handled.add(count) }
      return false
    }
    guard atOnce || ContinuousClock.now >= copy.next else { return false }
    if copy.isInitial {
      captureInitialClipboard(changeCount: count, at: copy.polled.context.now)
      return true
    }
    var polled = copy.polled
    if let ignored = newestApps.first(where: { !settings.permitsCapture(from: $0) }) { polled.context.frontmostAppBundleID = ignored }
    if let half = copy.half { read.resume(half, as: polled) }
    submit(polled, isRest: copy.half != nil)
    return true
  }

  /// Whether these types can say that a copy isn't to be saved: a mark, or a name of its app.
  nonisolated private static func canTakeBack(_ types: Set<String>, _ settings: Settings, byName: Bool) -> Bool {
    let marks: Set = [PasteboardTypes.concealed, PasteboardTypes.transient, PasteboardTypes.autoGenerated]
    return !types.isDisjoint(with: marks.union(settings.ignoredTypes)) || byName && types.contains(PasteboardTypes.source)
  }

  /// Whether the copy has a text, or a name of its app, that a rule in force hasn't judged.
  private static func isNewToRules(_ types: Set<String>, _ copy: ReadCopy.Copy, _ settings: Settings) -> Bool {
    var judged: Set<String> = settings.regexRules.isEmpty ? [] : [PasteboardTypes.plainText]
    if settings.ignoreAllAppsExceptListed || !settings.ignoredApps.isEmpty { judged.insert(PasteboardTypes.source) }
    return !judged.intersection(types).isSubset(of: copy.known(settings))
  }

  private static func isPlaced(_ clip: ItemID?) -> Bool {
    guard let id = clip?.rawValue else { return false }
    let data = OrbitWorkspace.shared.data
    // Collect isn't the user: what it queued by itself goes like any other half.
    return data.queue.contains(id) && !OrbitWorkspace.shared.collector.hasAdded(id) || data.shelves.contains { $0.ids.contains(id) }
  }

  /// `apps`: where a new copy can have been made. Without it, the app in front, and the one before it
  /// if its notification isn't here yet.
  private func poll(copiedIn apps: [String?]? = nil) {
    guard scheduler.isStarted else { return }
    finishRemovals()
    let count = pasteboard.changeCount
    guard count != lastChangeCount else {
      if !tryAgain() { lookAgain() }
      return
    }
    lastChangeCount = count
    // One ignored app among them is enough to skip the copy.
    let settings = store.settings, now = Self.frontmostApp, apps = apps ?? [now, front]
    front = now
    newestApps = apps
    let app = apps.first { !settings.permitsCapture(from: $0) } ?? apps[0]
    // The app is only true for this changeCount. Text is read at the poll (on `sealQueue`);
    // an image, or a copy too large to hold, is read later on the queue. If the pasteboard changed
    // by then, ClipStore drops it and the next poll captures the newer copy with its own frontmost app.
    let polled = PolledCapture(
      changeCount: count,
      context: CaptureContext(frontmostAppBundleID: app, now: Date()), isOrbitText: count == newTextCount)
    // Not to be saved: the next launch couldn't tell, so it is settled now.
    if settings.paused || polled.applying(settings).ignoreNextCopy || !settings.permitsCapture(from: app) {
      handled.add(count)
    } else {
      handled.willSave(count, from: app)
    }
    submit(polled)
  }
}

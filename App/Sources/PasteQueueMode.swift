import AppKit
import Carbon.HIToolbox
import ClipCore

/// "Paste with ⌘V": while it is on, each ⌘V in another app pastes the first clip in the queue.
///
/// The clip goes on the clipboard when ⌘V is pressed, never before, and the same key press then
/// goes on to the app, so nothing is typed for the person. It leaves the queue once an app has
/// read it. The next ⌘V waits for that: an app reads the clipboard only when it gets to the key,
/// and writing the second clip too early would paste it for the first press as well.
///
/// Off at launch, and nothing about it is saved.
@MainActor
final class PasteQueueMode {
  /// What the mode touches outside the queue. Probes replace these.
  struct Environment {
    var pasteboard = NSPasteboard.general
    var files = FileLinkChecker(deadline: 0.25)
    var isTrusted: @MainActor () -> Bool = { AXIsProcessTrusted() }
    var pasteKey: @MainActor () -> CGKeyCode = { Paster.currentPasteKeyCode() }
    /// ⌘V would go to one of Orbit's own windows.
    var ownsKeyboard: @MainActor () -> Bool = { NSApp.keyWindow != nil }
    var now: @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var sleep: @MainActor (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    /// How long macOS waits before a held key repeats.
    var repeatDelay: @MainActor () -> TimeInterval = { NSEvent.keyRepeatDelay }
    /// And then between one repeat and the next.
    var repeatInterval: @MainActor () -> TimeInterval = { NSEvent.keyRepeatInterval }
    /// A probe has no real tap, so it says here whether one would have started.
    var startTap: @MainActor (PasteQueueTap) -> Bool = { $0.start() }
  }

  /// Why these: docs/research/paste-queue-timing.md, which also says what wasn't measured.
  enum Timing {
    /// An app can read several formats of one clip, one after another.
    static let settle: TimeInterval = 0.06
    /// This much time passes anyway. Only the first read of each format is told, so an app that asks
    /// again would get the next clip. Another clipboard manager may also read before the app does.
    static let gap: TimeInterval = 0.35
    /// Nothing says when another paste of Orbit's is read, so it only has time.
    static let otherPaste: TimeInterval = 0.4
    /// A press waits this long, then it is taken away with a note. macOS drops a slow event tap.
    static let hold: TimeInterval = 0.45
    /// Nothing read the clip in this time: it wasn't pasted, so the next ⌘V offers it again.
    static let unread: TimeInterval = 1.5
  }

  private struct Ready {
    let id: String
    let mode: WriteMode
    let plan: WritePlan
    let links: Set<Data>
    let notice: PasteNotice?
    /// `ClipStore.withdrawals` when it was read. After another one it can hold a secret copy.
    let withdrawals: Int
  }
  /// A clip that one ⌘V put on the clipboard. It outlives the mode: an app can still read it.
  private struct Offer {
    let number: Int
    let id: String
    let changeCount: Int
    let at: TimeInterval
    let notice: PasteNotice?
    let types: [Set<String>]
    var lastRead: TimeInterval?
    var left = false
    /// `false` when the app never got the press, so nothing will read the clip for it.
    var reached = true
  }

  private(set) var isOn = false
  /// How many clips ⌘V still pastes, 0 while the mode is off.
  var remaining: Int { isOn ? hub.data.queue.count : 0 }
  var hasTap: Bool { tap != nil }

  /// Shows a short note.
  var tell: ((PasteNotice) -> Void)?
  /// The switch was used without Accessibility access.
  var explainAccess: (() -> Void)?
  /// Reads a copy that capture hasn't seen yet, before the queue replaces it on the clipboard.
  var captureNow: (() -> Void)?
  var isCapturing: (() -> Bool)?
  /// Paste next, or another paste of Orbit's, is on its way.
  var isDelivering: (() -> Bool)?
  /// For probes: the change count of each write.
  var wrote: ((Int) -> Void)?
  var defaultMode: () -> WriteMode = { .normal }

  private let hub: OrbitWorkspace
  private let store: ClipStore
  private let environment: Environment
  private(set) var tap: PasteQueueTap?
  private var ready: Ready?
  private var preparing: Task<Void, Never>?
  private var preparingID: String?
  /// How often a clip got the rest of its copy, for a ⌘V that already holds what was read of it.
  private var completions = 0
  private var preparingMode = WriteMode.normal
  /// Deleted, but Undo can still bring it back. It is passed over only when its turn comes.
  private var stagedID: String?
  private var offer: Offer?
  private var offers = 0
  /// When a ⌘V last reached the queue, or was still waiting for its clip.
  private var lastKey: TimeInterval = 0
  /// The mode went off because the last clip was pasted.
  private var isPasted = false
  /// Counts the notes that say why the mode went off, for a ⌘V that was waiting then.
  private var endings = 0
  /// Until then the app may still have to read something else that Orbit pasted.
  private var busyUntil: TimeInterval = 0
  private var closing: Task<Void, Never>?
  private var layoutObserver: (any NSObjectProtocol)?

  init(hub: OrbitWorkspace, store: ClipStore, environment: Environment = Environment()) {
    self.hub = hub
    self.store = store
    self.environment = environment
  }

  // MARK: On and off

  func toggle() { if isOn { turnOff() } else { turnOn() } }

  func turnOn() {
    guard !isOn, !hub.data.queue.isEmpty else { return }
    closeTap()
    guard environment.isTrusted() else { explainAccess?(); return }
    let tap = PasteQueueTap(onLost: { [weak self] in
      self?.turnOff(PasteNotice(title: "⌘V is normal again.", detail: "macOS stopped Soltro from seeing it."))
      self?.closeTap()
    }, onMissed: { [weak self] in self?.missed($0) }, decide: { [weak self] turn in
      await self?.pressed(claim: turn.claim) ?? .normal
    })
    tap.use(environment.pasteKey())
    guard environment.startTap(tap) else { explainAccess?(); return }
    self.tap = tap
    layoutObserver = DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { if let self { self.tap?.use(self.environment.pasteKey()) } }
    }
    isOn = true
    isPasted = false
    lastKey = 0
    prepare()
    hub.collector.turnOff()
    hub.openedSection(.tool(.queue)) // hovering the notch shows the queue, with its switch
    hub.pasteModeChanged()
  }

  func turnOff(_ notice: PasteNotice? = nil) {
    guard isOn else { return }
    end()
    closeTapAfterRepeats()
    if let notice {
      endings += 1
      tell?(notice)
    }
    hub.pasteModeChanged()
  }

  private func end() {
    isOn = false
    preparing?.cancel()
    preparing = nil
    preparingID = nil
    stagedID = nil
    ready = nil
    settleOffer()
  }

  /// No ⌘V of the queue follows, so a clip that was read no longer has to be a promise, which would
  /// be lost if Orbit crashed. One that wasn't read stays a promise: that is how a read is seen.
  private func settleOffer() {
    guard !isOn, let taken = offer, taken.left else { return }
    offer = nil
    if environment.pasteboard.changeCount == taken.changeCount { Paster.keepPromises(taken.types, on: environment.pasteboard) }
  }

  private func closeTap() {
    closing?.cancel()
    closing = nil
    tap?.stop()
    tap = nil
    layoutObserver.map(DistributedNotificationCenter.default().removeObserver)
    layoutObserver = nil
  }

  /// The last clip is pasted.
  private func finish() {
    end()
    isPasted = true
    closeTapAfterRepeats()
    hub.pasteModeChanged()
  }

  /// A key still held would now paste what is on the clipboard again and again, so the tap stays
  /// until no repeat can come, and takes only repeats. Without a recent ⌘V it closes at once.
  private func closeTapAfterRepeats() {
    guard repeatsFor > 0 else { closeTap(); return }
    // Holds on to the mode, which may be replaced meanwhile: the tap has to be closed.
    closing = Task { [self] in
      while !Task.isCancelled {
        guard repeatsFor > 0 else { closeTap(); return }
        await environment.sleep(repeatsFor)
      }
    }
  }

  /// How long a key that is still held can take to repeat, for the first time or again. Never more than 2 s, which also
  /// stands for a value that can't be true.
  private var repeatsFor: TimeInterval {
    let pauses = [environment.repeatDelay(), environment.repeatInterval()].map { $0 > 0 ? min($0, 2) : 2 }
    return max(pauses[0], pauses[1]) + 0.15 - (environment.now() - max(lastKey, tap?.lastDrop ?? 0))
  }

  // MARK: The queue

  /// Called for every change to the queue, by hand or by a paste.
  func queueChanged() {
    guard isOn else { return }
    if hub.data.queue.isEmpty { turnOff() } else { prepare() }
  }

  /// Clips are about to leave the history and the queue. Returns how many of them ⌘V passes over:
  /// not the one it has just put on the clipboard, which its app still gets.
  func losing(_ ids: [String]) -> Int {
    guard isOn else { return 0 }
    guard let offer, !offer.left, ids.contains(offer.id), !isClear(at: environment.now()) else { return ids.count }
    // It was the last one, so a key still held would paste it again.
    if hub.data.queue.allSatisfy(ids.contains) { finish() }
    return ids.count - 1
  }

  /// Clips left the history while the mode is on, so ⌘V passes them over.
  func lostClips(_ count: Int) {
    skipped(count == 1 ? "a deleted clip" : "\(count) deleted clips")
  }

  private func skipped(_ what: String) {
    let left = hub.data.queue.count
    if left == 0 { endings += 1 }
    tell?(PasteNotice(title: "Skipped \(what).", detail: left == 0 ? "The queue is empty. ⌘V is normal again." : "\(left) left in the queue."))
  }

  /// These clips got the rest of their copy, so one that was read before is read again.
  func completed(_ ids: Set<String>) {
    completions += 1
    if let id = ready?.id, ids.contains(id) { ready = nil }
    if let id = preparingID, ids.contains(id) { preparingID = nil }
    prepare()
  }

  private enum Found { case ready(Ready), gone, staged, noFiles(PasteNotice), failed }

  /// Reads the first clip now, so a press only has to write it. Reads it again if the setting for
  /// plain text has changed since.
  private func prepare() {
    let mode = defaultMode()
    guard isOn, let id = hub.data.queue.first, ready?.id != id || ready?.mode != mode || ready?.withdrawals != store.withdrawals,
          preparingID != id || preparingMode != mode else { return }
    ready = nil
    stagedID = nil
    preparing?.cancel()
    preparingID = id
    preparingMode = mode
    let store = self.store, files = environment.files, withdrawals = store.withdrawals
    preparing = Task { [weak self] in
      let read = await Task.detached(priority: .userInitiated) { () -> Result<WritePlan, any Error> in
        Result { try store.writePlan(for: ItemID(id), mode: mode, remember: false) }
      }.value
      var found: Found
      switch read {
      case .success(let plan):
        let links = FileLinkFilter.links(in: plan)
        if links.isEmpty { found = .ready(Ready(id: id, mode: mode, plan: plan, links: [], notice: nil, withdrawals: withdrawals)); break }
        let statuses = await withCheckedContinuation { done in files.check(links) { done.resume(returning: $0) } }
        let filtered = FileLinkFilter(plan, statuses: statuses, mode: mode, pastes: true)
        found = filtered.plan.map {
          .ready(Ready(id: id, mode: mode, plan: $0, links: FileLinkFilter.links(in: $0), notice: filtered.notice, withdrawals: withdrawals))
        }
          ?? .noFiles(filtered.notice ?? .noFiles(1, unavailable: false))
      case .failure(ClipCoreError.unknownItem):
        // Staged for deletion, it can still come back with Undo, so it keeps its place.
        found = (try? store.clipsToForget([id]))?.isEmpty == true ? .staged : .gone
      case .failure: found = .failed
      }
      guard let self, !Task.isCancelled, isOn, preparingID == id else { return }
      preparingID = nil
      use(found, id)
    }
  }

  private func use(_ found: Found, _ id: String) {
    switch found {
    case .ready(let next): ready = next
    case .staged: stagedID = id
    case .failed: turnOff(PasteNotice(title: "Couldn’t read the next clip.", detail: "⌘V is normal again. Queue unchanged."))
    case .gone:
      drop(id)
      skipped("a deleted clip")
    case .noFiles(let notice):
      drop(id)
      let left = hub.data.queue.count
      if left == 0 { endings += 1 }
      tell?(PasteNotice(title: "Skipped a clip. \(notice.title)", detail: left == 0 ? "The queue is empty. ⌘V is normal again." : "\(left) left in the queue."))
    }
  }

  private func drop(_ id: String) { hub.update { $0.queue.removeAll { $0 == id } } }

  // MARK: ⌘V

  /// Decides one ⌘V. `claim` is `false` once it is too late to paste for it.
  func pressed(claim: () -> Bool) async -> PasteQueueTap.Answer {
    guard isOn, !environment.ownsKeyboard() else { return .normal }
    let start = environment.now(), told = endings
    var late = false
    if environment.pasteboard.changeCount != offer?.changeCount { captureNow?() }
    prepare() // again, if a delete was undone, a setting changed or a read is still missing
    while isOn {
      let now = environment.now()
      lastKey = now
      if let stagedID, stagedID == hub.data.queue.first {
        drop(stagedID)
        skipped("a deleted clip")
        continue
      }
      if let ready, ready.withdrawals != store.withdrawals { prepare() }
      if isClear(at: now), isCapturing?() != true, isDelivering?() != true, let ready, ready.id == hub.data.queue.first {
        let whole = completions
        guard await isStillThere(ready) else { continue }
        // The check above can take a moment, and the queue may have changed in it.
        guard isOn, whole == completions, self.ready?.id == ready.id, hub.data.queue.first == ready.id else { continue }
        // The person may have gone to one of Orbit's windows during the wait. The clip isn't for it.
        guard !environment.ownsKeyboard() else { notPasted("A Soltro window came to the front."); return .take }
        // Something copied during the wait is saved first, too.
        guard let pass = ClipboardDoor.pass(environment.pasteboard) else {
          guard now - start < Timing.hold else { break }
          await environment.sleep(0.004)
          continue
        }
        guard ready.withdrawals == store.withdrawals else { continue }
        guard claim() else { late = true; break }
        return write(ready, pass) ? .paste : .take
      }
      guard now - start < Timing.hold else { break }
      await environment.sleep(0.004)
    }
    // After the last clip ⌘V is normal again. Stopped for any other reason, this press was meant
    // for a clip that is gone, so it must not paste what was on the clipboard before.
    guard isOn else {
      guard !isPasted else { return .normal }
      if endings == told { notPasted("The queue stopped while ⌘V was waiting.") }
      return .take
    }
    notPasted(late ? Self.busy : waitingFor)
    return .take
  }

  private static let busy = "Soltro was busy."

  /// The tap took a press before it was answered. Orbit was too busy, and the app never got it.
  private func missed(_ answer: PasteQueueTap.Answer) {
    if answer == .paste { offer?.reached = false }
    notPasted(Self.busy)
  }

  /// Every ⌘V taken away from the app ends here, or in a note that says why the mode went off.
  private func notPasted(_ why: String) {
    tell?(isOn ? PasteNotice(title: "Not pasted yet. Press ⌘V again.", detail: why)
      : PasteNotice(title: "Nothing pasted. ⌘V is normal again.", detail: why))
  }

  /// Paste next, or a paste from the panel, just posted its own ⌘V.
  func otherPaste() { busyUntil = environment.now() + Timing.otherPaste }

  private var waitingFor: String {
    if isCapturing?() == true { return "Soltro is still saving your last copy." }
    return ready == nil ? "The next clip isn’t ready." : "The app hasn’t taken the last clip."
  }

  /// Whether the clip from the press before can be replaced on the clipboard.
  private func isClear(at now: TimeInterval) -> Bool { now >= busyUntil && !isOnItsWay(at: now) }

  /// ⌘V has put a clip on the clipboard and its app may still have to read it, also after Stop.
  var isHandingOver: Bool { isOnItsWay(at: environment.now()) }

  private func isOnItsWay(at now: TimeInterval) -> Bool {
    guard let offer, offer.reached, offer.changeCount == environment.pasteboard.changeCount else { return false }
    if let read = offer.lastRead { return !offer.left || now - read < Timing.settle || now - offer.at < Timing.gap }
    return now - offer.at < Timing.unread
  }

  /// The clip can have been deleted, or its files moved, since it was read.
  private func isStillThere(_ ready: Ready) async -> Bool {
    guard !skipDeleted(ready) else { return false }
    guard !ready.links.isEmpty else { return true }
    let statuses = await withCheckedContinuation { done in environment.files.check(ready.links) { done.resume(returning: $0) } }
    // The look can take a moment, and the clip may have been deleted in it. Without its place in the queue
    // it is passed over already, with a note.
    guard isOn, hub.data.queue.first == ready.id else { return false }
    // A clip that a copy has just made part of another one isn't deleted. Once it is saved, its place says so.
    guard isCapturing?() != true else { return false }
    guard !skipDeleted(ready) else { return false }
    guard statuses.values.contains(where: { $0 != .present }) else { return true }
    self.ready = nil
    prepare() // which skips it, with a note, or keeps what is left of it
    return false
  }

  /// Takes a deleted clip out of the queue, with a note, also while Undo can still bring it back.
  private func skipDeleted(_ ready: Ready) -> Bool {
    func isGone(_ id: ItemID) -> Bool {
      if case .failure(ClipCoreError.unknownItem) = Result(catching: { try store.summary(id) }) { true } else { false }
    }
    if isGone(ItemID(ready.id)) {
      drop(ready.id)
      skipped("a deleted clip")
      return true
    }
    // The first half of a copy pastes as the whole of it, which can come after the half was read, or be deleted by itself.
    guard store.current(ItemID(ready.id)) != ready.plan.itemID else { return false }
    self.ready = nil
    prepare()
    return true
  }

  private func write(_ ready: Ready, _ pass: ClipboardDoor.Pass) -> Bool {
    offers += 1
    let number = offers
    let read: @Sendable () -> Void = { [weak self] in
      // The app is waiting for its data: note it, and do the rest later.
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.wasRead(number) } }
    }
    guard let items = try? Paster.pasteboardItems(for: ready.plan, onRead: read), let first = items.first else {
      turnOff(PasteNotice(title: "Couldn’t paste the next clip.", detail: "⌘V is normal again. Queue unchanged."))
      return false
    }
    // Clipboard managers that follow nspasteboard.org leave these alone, so a read is the app's.
    first.setString("", forType: NSPasteboard.PasteboardType(PasteboardTypes.transient))
    guard let own = ClipboardDoor.write(pass, { $0.writeObjects(items) }) else {
      turnOff(PasteNotice(title: "Couldn’t paste the next clip.", detail: "⌘V is normal again. Queue unchanged."))
      return false
    }
    try? store.recordOwnWrite(itemID: ItemID(ready.id), changeCount: own)
    offer = Offer(number: number, id: ready.id, changeCount: own, at: environment.now(), notice: ready.notice, types: Paster.plainTypes(ready.plan))
    wrote?(own)
    return true
  }

  /// An app took the clip: it leaves the queue, once however many formats are read, also when the
  /// mode was stopped in between.
  private func wasRead(_ number: Int) {
    guard var taken = offer, taken.number == number else { return }
    taken.lastRead = environment.now()
    let first = !taken.left
    taken.left = true
    offer = taken
    guard first else { return }
    if let notice = taken.notice { tell?(notice) }
    ready = nil
    let left = hub.data.queue.filter { $0 != taken.id }
    if isOn, left.isEmpty {
      finish()
      if taken.notice == nil { tell?(PasteNotice(title: "Queue pasted.", detail: "⌘V is normal again.")) }
    }
    hub.pasted(taken.id)
    settleOffer()
  }
}

extension StudyButton {
  /// The switch itself, worded the same in the notch and the Library.
  func showPasteMode(_ mode: PasteQueueMode?, queued: Int, ink: NSColor) {
    let on = mode?.isOn == true
    title = on ? "Stop ⌘V queue" : "Paste with ⌘V"
    glyph = on ? .close : .stack
    textColor = on ? ink : nil
    isEnabled = on || queued > 0 && mode != nil
    isOn = on
    toolTip = on ? "⌘V pastes the queue, \(queued) left. Click to stop." : "Each ⌘V pastes the next clip in the queue"
    setAccessibilityLabel("Paste with ⌘V")
    setAccessibilityHelp(toolTip)
  }

  /// The small round button on a clip in the notch.
  static func queueToggle(on: Bool, run: @escaping () -> Void) -> StudyButton {
    let button = StudyButton("", look: .notchCircle, palette: .night, run: run)
    button.solid = true
    button.glyphSide = 12
    button.showQueued(on)
    return button
  }

  func showQueued(_ on: Bool) {
    isOn = on
    glyph = on ? .check : .stack
    textColor = on ? NotchInk.mint : nil
    toolTip = on ? "Remove from queue" : "Add to queue"
    setAccessibilityLabel(toolTip)
  }
}

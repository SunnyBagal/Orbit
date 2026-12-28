import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ClipCore
import ImageIO
import os

/// Own writes and auto-paste (SPEC: Pasteboard writes, Paste, DD-14, DD-25).
@MainActor
enum Paster {
  private static let log = Logger(subsystem: "com.sunnybagal.orbit", category: "paste")

  struct Destination: Sendable {
    let pid: pid_t?
  }

  enum Result: Equatable {
    case pasted
    case copiedOnly
    case copiedOnlyWithHint(String)
    /// Nothing was written: the clip's files aren't there.
    case filesMissing
    case failed
  }

  static func writeMode(flags: NSEvent.ModifierFlags, plainTextByDefault: Bool) -> WriteMode {
    if flags.contains(.command) { return .copyOnly }
    if flags.contains(.shift) != plainTextByDefault { return .plainText }
    return .normal
  }

  /// What happened, and what to tell the user about files that weren't there.
  struct Outcome: Equatable {
    var result: Result
    var notice: PasteNotice?
    var didWrite: Bool { result != .failed && result != .filesMissing }
  }

  /// Counts requests, so a newer one replaces one that is still waiting for a disk.
  private static var latestRequest = 0

  /// Writes `id` to the pasteboard without posting ⌘V (used by the Library window's
  /// Copy and Copy as Plain Text actions).
  static func copy(
    _ id: ItemID,
    plainText: Bool,
    store: ClipStore,
    pasteboard: NSPasteboard = .general,
    files: FileLinkChecker = FileLinkChecker(),
    completion: @escaping @MainActor (Outcome) -> Void
  ) {
    prepare(id, mode: plainText ? .plainText : .copyOnly, pastes: false, store: store, pasteboard: pasteboard, files: files) {
      guard case .ready(let plan, let pass, let notice) = $0 else { return completion($0.refusal) }
      let wrote = write(plan, store: store, pass: pass)
      completion(Outcome(result: wrote ? .copiedOnly : .failed, notice: wrote ? notice : nil))
    }
  }

  /// Several clips joined into one copy. It belongs to no stored clip, so capture treats it as any
  /// other new copy and it joins the history.
  ///
  /// Call it when the person asks, and the returned writer once the texts have been read. Something
  /// copied in between, here or in another app, is newer and wins: nothing is written.
  /// Given no text the writer writes nothing and answers `.superseded` only if something newer came first.
  /// A copy that isn't saved yet is taken at the press. Wait for `ClipboardDoor.judged()` before the
  /// writer: it writes nothing while that copy is still being saved.
  static func textCopy(to pasteboard: NSPasteboard = .general) -> TextWriter {
    latestRequest += 1
    let request = latestRequest, changeCount = pasteboard.changeCount
    _ = ClipboardDoor.pass(pasteboard)
    return { text in
      guard request == latestRequest, pasteboard.changeCount == changeCount else { return .superseded }
      guard let text, let pass = ClipboardDoor.pass(pasteboard) else { return .failed }
      return ClipboardDoor.write(pass, isNew: true) { $0.setString(text, forType: .string) } != nil ? .copied : .failed
    }
  }
  enum TextResult { case copied, superseded, failed }
  typealias TextWriter = @MainActor (String?) -> TextResult

  /// Writes `id` to the pasteboard and resolves whether to post ⌘V through `PasteDecision`
  /// (SPEC: F044). The panels never activate Orbit, so there's no focus-return delay.
  ///
  /// `completion` runs before this returns, unless a copy on the clipboard is still being saved, a plain
  /// paste has much formatted text to read, or the clip links to files. Both are done off the main thread
  /// first, and a link to a file that isn't there is never written.
  static func paste(
    _ id: ItemID,
    mode: WriteMode,
    store: ClipStore,
    destination: Destination? = nil,
    decision: PasteDecision = PasteDecision { AXIsProcessTrusted() },
    pasteboard: NSPasteboard = .general,
    files: FileLinkChecker = FileLinkChecker(),
    frontmostApp: @escaping @MainActor () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
    postCommandV: @escaping @MainActor () -> Void = Paster.postCommandV,
    completion: @escaping @MainActor (Outcome) -> Void
  ) {
    let resolved = decision.resolve(mode: mode)
    let target = resolved == .postCommandV ? (destination ?? Destination(pid: frontmostApp())).pid : nil
    prepare(id, mode: mode, pastes: resolved == .postCommandV, store: store, pasteboard: pasteboard, files: files) {
      guard case .ready(let plan, let pass, let notice) = $0 else { return completion($0.refusal) }
      guard write(plan, store: store, pass: pass) else { return completion(Outcome(result: .failed)) }
      switch resolved {
      case .postCommandV:
        // Preparation and writing can outlast the intended paste destination.
        guard let target, target > 0, target != ProcessInfo.processInfo.processIdentifier,
              frontmostApp() == target else {
          return completion(Outcome(result: .copiedOnly, notice: PasteNotice(title: notice?.title ?? "Copied.", detail: "Press ⌘V to paste.")))
        }
        postCommandV()
        completion(Outcome(result: .pasted, notice: notice))
      case .copyOnly:
        completion(Outcome(result: .copiedOnly, notice: notice))
      case .copyOnlyWithHint(let hint):
        log.notice("accessibility not granted: copied only")
        completion(Outcome(result: .copiedOnlyWithHint(hint), notice: notice))
      }
    }
  }

  private enum Prepared {
    case ready(WritePlan, ClipboardDoor.Pass, PasteNotice?)
    /// Without a notice it failed, or no longer applies.
    case refused(Outcome)

    var refusal: Outcome { if case .refused(let outcome) = self { outcome } else { Outcome(result: .failed) } }
  }

  /// Looks at the clipboard first, and hands over what to write.
  private static func prepare(
    _ id: ItemID,
    mode: WriteMode,
    pastes: Bool,
    store: ClipStore,
    pasteboard: NSPasteboard,
    files: FileLinkChecker,
    then: @escaping @MainActor (Prepared) -> Void
  ) {
    latestRequest += 1
    let request = latestRequest
    ClipboardDoor.look(pasteboard) { pass in
      guard request == latestRequest else { return then(.refused(Outcome(result: .failed))) }
      guard let pass else { return then(.refused(Outcome(result: .failed, notice: .notSavedYet))) }
      let withdrawals = store.withdrawals
      @MainActor func failed(_ error: any Error) {
        log.error("write plan failed: \(String(describing: type(of: error)), privacy: .public)")
        then(.refused(Outcome(result: .failed)))
      }
      /// Time has passed since the look at the clipboard: looks again, and hands over what is left of the plan.
      @MainActor func lookAgain(_ plan: WritePlan, _ statuses: [Data: FileLinkStatus]) {
        // A newer paste, or something copied meanwhile, wins over this one. So does a delete.
        guard request == latestRequest, pasteboard.changeCount == pass.changeCount else {
          return then(.refused(Outcome(result: .failed)))
        }
        // The copy on the clipboard can have been marked as secret meanwhile, or got a text that a rule matches,
        // and after the write nobody sees that.
        ClipboardDoor.look(pasteboard, asksAgain: true) { again in
          guard request == latestRequest, pasteboard.changeCount == pass.changeCount,
                (try? store.summary(store.current(plan.itemID))) != nil else {
            return then(.refused(Outcome(result: .failed)))
          }
          guard let again else { return then(.refused(Outcome(result: .failed, notice: .notSavedYet))) }
          // The plan can hold what a clip has just given back.
          guard store.withdrawals == withdrawals else {
            return prepare(id, mode: mode, pastes: pastes, store: store, pasteboard: pasteboard, files: files, then: then)
          }
          let filtered = FileLinkFilter(plan, statuses: statuses, mode: mode, pastes: pastes)
          guard let plan = filtered.plan else {
            return then(.refused(Outcome(result: filtered.notice == nil ? .failed : .filesMissing, notice: filtered.notice)))
          }
          then(.ready(plan, again, filtered.notice))
        }
      }
      do {
        if mode == .plainText, try store.readsMuchForPlainText(id) {
          return readPlainText(id, store) { result in
            switch result {
            case .success(let plan):
              let links = FileLinkFilter.links(in: plan)
              if links.isEmpty { lookAgain(plan, [:]) } else { files.check(links) { lookAgain(plan, $0) } }
            case .failure(is CancellationError):
              then(.refused(Outcome(result: .failed, notice: request == latestRequest ? .tooMuchFormatting : nil)))
            case .failure(let error): failed(error)
            }
          }
        }
        let plan = try store.writePlan(for: id, mode: mode, remember: false), links = FileLinkFilter.links(in: plan)
        guard !links.isEmpty else { return then(.ready(plan, pass, nil)) }
        files.check(links) { lookAgain(plan, $0) }
      } catch { failed(error) }
    }
  }

  /// Reads the clip's text off the main thread. Answers once: after `ClipboardDoor.waitLimit` with a
  /// `CancellationError`, and what is still to be read then is left.
  private static func readPlainText(_ id: ItemID, _ store: ClipStore, then: @escaping @MainActor (Swift.Result<WritePlan, any Error>) -> Void) {
    let isOver = OSAllocatedUnfairLock(initialState: false)
    let answer: @MainActor (Swift.Result<WritePlan, any Error>) -> Void = { result in
      guard !isOver.withLock({ over in defer { over = true }; return over }) else { return }
      then(result)
    }
    Task.detached(priority: .userInitiated) {
      await answer(Swift.Result { try store.writePlan(for: id, mode: .plainText, remember: false, goesOn: { !isOver.withLock { $0 } }) })
    }
    Task {
      try? await Task.sleep(for: .seconds(ClipboardDoor.waitLimit))
      answer(.failure(CancellationError()))
    }
  }

  private static func write(_ plan: WritePlan, store: ClipStore, pass: ClipboardDoor.Pass) -> Bool {
    let items: [NSPasteboardItem]
    do {
      items = try pasteboardItems(for: plan)
    } catch {
      log.error("write plan failed: \(String(describing: type(of: error)), privacy: .public)")
      return false
    }
    guard let own = ClipboardDoor.write(pass, { $0.writeObjects(items) }) else { return false }
    // Backup own-write guard for apps that strip private types (Q5).
    try? store.recordOwnWrite(itemID: plan.itemID, changeCount: own)
    return true
  }

  private enum PlanError: Error { case invalidRepresentation }

  /// With `onRead`, everything but markers is promised, so writing a large item is quick and
  /// `onRead` tells when an app takes one of its types.
  static func pasteboardItems(for plan: WritePlan, onRead: (@Sendable () -> Void)? = nil) throws -> [NSPasteboardItem] {
    try plan.items.map { entries in
      let item = NSPasteboardItem()
      var deferred: [String: (data: Data, converts: Bool)] = [:]
      for (type, value) in entries {
        switch value {
        case .data(let data) where onRead != nil && !isMarker(type):
          deferred[type] = (data, false)
        case .data(let data):
          guard item.setData(data, forType: NSPasteboard.PasteboardType(type)) else {
            throw PlanError.invalidRepresentation
          }
        case .lazyImageConversion(let fromType):
          guard (type == PasteboardTypes.png || type == PasteboardTypes.tiff),
                case .data(let original) = entries[fromType] else {
            throw PlanError.invalidRepresentation
          }
          // A picture too large to convert goes out only as it came.
          guard PictureLimit.allows(original) else { continue }
          deferred[type] = (original, true)
        }
      }
      if !deferred.isEmpty {
        let provider = PlanProvider(sources: deferred, onRead: onRead)
        let types = deferred.keys.sorted().map { NSPasteboard.PasteboardType($0) }
        guard item.setDataProvider(provider, forTypes: types) else { throw PlanError.invalidRepresentation }
      }
      return item
    }
  }

  /// Reads what `pasteboardItems(for:onRead:)` promised, so the clipboard keeps it without Orbit, as
  /// after an ordinary paste. Later reads aren't told. Picture conversions stay promises there too.
  /// Nothing happens if `changeCount` isn't the clipboard's any more: another app could take its time to answer.
  static func keepPromises(_ types: [Set<String>], of changeCount: Int, on pasteboard: NSPasteboard) {
    let items = pasteboard.pasteboardItems ?? []
    guard pasteboard.changeCount == changeCount else { return }
    for (item, types) in zip(items, types) {
      for type in types { autoreleasepool { _ = item.data(forType: NSPasteboard.PasteboardType(type)) } }
    }
  }

  /// The types of each item that the clipboard gets as they are.
  static func plainTypes(_ plan: WritePlan) -> [Set<String>] {
    plan.items.map { Set($0.compactMap { if case .data = $1 { $0 } else { nil } }) }
  }

  /// What an app gets for one type of a plan.
  nonisolated static func data(for type: String, in plan: WritePlan) -> Data? {
    for item in plan.items {
      switch item[type] {
      case .data(let data): return data
      case .lazyImageConversion(let fromType):
        // A picture too large to convert goes out only as it came.
        guard case .data(let original) = item[fromType], PictureLimit.allows(original) else { return nil }
        return converted(original, to: type)
      case nil: continue
      }
    }
    return nil
  }

  nonisolated static func converted(_ picture: Data, to type: String) -> Data? {
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(picture as CFData, options) else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, type as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImageFromSource(destination, source, 0, nil)
    return CGImageDestinationFinalize(destination) ? output as Data : nil
  }

  private static func isMarker(_ type: String) -> Bool {
    type == PasteboardTypes.orbitItemID || type == PasteboardTypes.source
  }

  /// Marks the ⌘V that Orbit posts, so the paste queue never takes it for the person's.
  nonisolated static let postedMark: Int64 = 0x4F72_6269

  /// ⌘V via CGEvent: combined session state, left-⌘ bit, local keyboard suppressed
  /// during the post, and layout-aware V keycode (copy-exactly #12, story 42).
  static func postCommandV() {
    commandV().forEach { $0.post(tap: .cgSessionEventTap) }
  }

  static func commandV() -> [CGEvent] {
    let source = CGEventSource(stateID: .combinedSessionState)
    source?.setLocalEventsFilterDuringSuppressionState(
      [.permitLocalMouseEvents, .permitSystemDefinedEvents], state: .eventSuppressionStateSuppressionInterval)
    let flags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x000008)
    let keyCode = currentPasteKeyCode()
    return [true, false].compactMap { down in
      let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down)
      event?.flags = flags
      event?.setIntegerValueField(.eventSourceUserData, value: postedMark)
      return event
    }
  }

  /// Resolves the active keyboard layout's virtual keycode for ⌘V via Carbon TIS/UCKeyTranslate.
  static func currentPasteKeyCode() -> CGKeyCode {
    guard let current = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
      return CGKeyCode(PasteKeyCode.qwertyV)
    }
    let layout = PasteKeyCode.LayoutInfo(
      inputSourceID: stringProperty(current, kTISPropertyInputSourceID),
      localizedName: stringProperty(current, kTISPropertyLocalizedName),
      keyCodeForV: virtualKeyCode(for: "v", in: current)
    )
    let fallback: UInt16?
    if layout.commandSwitchesToQWERTY || layout.keyCodeForV != nil {
      fallback = nil
    } else if let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() {
      fallback = virtualKeyCode(for: "v", in: ascii)
    } else {
      fallback = nil
    }
    return CGKeyCode(PasteKeyCode.resolve(layout: layout, fallbackKeyCodeForV: fallback))
  }

  private static func stringProperty(_ source: TISInputSource, _ key: CFString) -> String {
    guard let raw = TISGetInputSourceProperty(source, key) else { return "" }
    return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
  }

  private static func virtualKeyCode(for character: Character, in source: TISInputSource) -> UInt16? {
    guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
    let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
    let keyboardType = UInt32(LMGetKbdType())
    return data.withUnsafeBytes { buffer -> UInt16? in
      guard let layoutPtr = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
      for code in UInt16(0)..<UInt16(128) {
        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = UCKeyTranslate(
          layoutPtr,
          code,
          UInt16(kUCKeyActionDisplay),
          0,
          keyboardType,
          OptionBits(kUCKeyTranslateNoDeadKeysMask),
          &deadKeyState,
          chars.count,
          &length,
          &chars
        )
        guard status == noErr, length == 1 else { continue }
        if let scalar = UnicodeScalar(chars[0]), Character(scalar) == character {
          return code
        }
      }
      return nil
    }
  }
}

/// Uses the bytes retained by the plan, with no read from the pasteboard.
/// AppKit calls this only when a receiving app requests a promised format.
private final class PlanProvider: NSObject, NSPasteboardItemDataProvider {
  private let sources: [String: (data: Data, converts: Bool)]
  private let onRead: (@Sendable () -> Void)?

  init(sources: [String: (data: Data, converts: Bool)], onRead: (@Sendable () -> Void)?) {
    self.sources = sources
    self.onRead = onRead
  }

  func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                  provideDataForType type: NSPasteboard.PasteboardType) {
    guard let (original, converts) = sources[type.rawValue] else { return }
    defer { onRead?() }
    guard converts else { item.setData(original, forType: type); return }
    autoreleasepool {
      if let picture = Paster.converted(original, to: type.rawValue) { item.setData(picture, forType: type) }
    }
  }
}

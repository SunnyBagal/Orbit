import AppKit
import ClipCore
import os

/// One clip on its way to another app. The drag names types only; the clip is read when an app asks for
/// one of them, and never when it was deleted or turned out to be secret meanwhile.
final class DragOut: NSObject, NSPasteboardItemDataProvider, NSFilePromiseProviderDelegate, Sendable {
  typealias Tell = @MainActor @Sendable (PasteNotice) -> Void
  /// Some apps read what was dropped on them only after the drag has ended.
  static let lateReads: TimeInterval = 30
  private static let writes: OperationQueue = {
    let queue = OperationQueue()
    queue.qualityOfService = .userInitiated
    return queue
  }()

  let id: ItemID
  /// The clip that is dragged, which lands inside Orbit. `id` is what another app gets for it.
  let own: ItemID
  let kind: DragKind
  let tell: Tell
  private let store: ClipStore
  private let files: FileLinkChecker
  /// What the disk says about a file, asked when the drag starts, so that a drop rarely waits for it.
  /// Only here is something of a clip read before an app asks: the file's link, and it stays in Orbit.
  private let early: Answer<(link: Data, status: FileLinkStatus)?>?
  private let isClosed = OSAllocatedUnfairLock(initialState: false)

  /// Nil for a clip that can't be dragged: it is deleted, waiting for its delete or known as secret.
  /// Nor while the store is too busy to say or a copy is being judged, which `tell` hears.
  @MainActor init?(_ id: ItemID, store: ClipStore, files: FileLinkChecker, tell: @escaping Tell) {
    guard !ClipboardDoor.isJudging() else { tell(.storeBusy); return nil }
    switch Self.kind(of: id, in: store) {
    case .success(let kind): self.kind = kind
    case .failure(ClipCoreError.unknownItem): return nil
    case .failure, nil: tell(.storeBusy); return nil
    }
    own = store.ownClip(id)
    let id = store.current(id)
    self.id = id
    early = kind != .file ? nil : Answer {
      guard let plan = try? store.writePlan(for: id, mode: .normal, remember: false),
            let link = Paster.data(for: PasteboardTypes.fileURL, in: plan) else { return nil }
      return (link, files.status(link))
    }
    self.store = store
    self.files = files
    self.tell = tell
  }

  /// The pointer waits for this answer, and a long delete or clean-up holds up every read. Nil: none in time.
  private static func kind(of id: ItemID, in store: ClipStore) -> Result<DragKind, any Error>? {
    Answer { Result { try store.dragKind(of: id) } }.wait(patience)
  }
  private static let patience: TimeInterval = 0.2

  var isHidden: Bool { store.isHidden(id) || store.isPendingDelete(own) }
  private var isOpen: Bool { !isClosed.withLock { $0 } && !isHidden }
  func close() { isClosed.withLock { $0 = true } }

  /// `mark` stands for the clip inside Orbit. Another app also gets the types it can ask for.
  @MainActor func writer(_ mark: NSPasteboardItem) -> NSPasteboardWriting {
    switch kind {
    case .severalParts: break
    case .file: offer([PasteboardTypes.fileURL], on: mark)
    case .text(let types): offer(types, on: mark)
    case .picture(let type, let stored, _):
      let converted = [PasteboardTypes.png, PasteboardTypes.tiff].filter { !stored.contains($0) }
      return PictureOut(mark, self, stored + converted, NSFilePromiseProvider(fileType: type, delegate: self))
    }
    return mark
  }

  @MainActor private func offer(_ types: [String], on item: NSPasteboardItem) {
    // One by one: a type name that macOS doesn't take leaves the others alone.
    for type in types { item.setDataProvider(self, forTypes: [NSPasteboard.PasteboardType(type)]) }
  }

  // MARK: Handing over

  /// Asked before the clip is read and again before it goes out: it can turn out to be secret in between.
  private func mayLeave() -> Bool {
    guard isOpen else { return false }
    let look = { @Sendable in MainActor.assumeIsolated { ClipboardDoor.isJudging() } }
    guard Thread.isMainThread ? look() : DispatchQueue.main.sync(execute: look) else { return isOpen }
    DispatchQueue.main.async { [tell] in tell(.storeBusy) }
    return false
  }

  func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
    guard let data = data(for: type.rawValue) else { return }
    item.setData(data, forType: type)
  }

  func data(for type: String) -> Data? {
    guard mayLeave(), let plan = try? store.writePlan(for: id, mode: .normal, remember: false),
          let data = autoreleasepool(invoking: { Paster.data(for: type, in: plan) }) else { return nil }
    if type == PasteboardTypes.fileURL || type == "public.url", FileLinkChecker.isFileLink(data) {
      let status = status(of: data)
      guard status == .present else {
        DispatchQueue.main.async { [tell] in tell(.noFiles(1, unavailable: status == .unavailable)) }
        return nil
      }
    }
    // Reading can take a moment, and the clip can go in it.
    return mayLeave() && isStillThere() ? data : nil
  }

  /// A delete that went through while a large picture was converted is no longer seen as one that waits.
  private func isStillThere() -> Bool {
    switch Self.kind(of: id, in: store) {
    case .success: return true
    case .failure(ClipCoreError.unknownItem): return false
    case .failure, nil:
      DispatchQueue.main.async { [tell] in tell(.storeBusy) }
      return false
    }
  }

  private func status(of link: Data) -> FileLinkStatus {
    if let early {
      guard let seen = early.wait(files.deadline) else { return .unavailable }
      if let seen, seen.link == link, seen.status == .present { return .present }
    }
    // Asked again: its disk may have woken up during the drag.
    return files.wait(for: link)
  }

  @MainActor func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
    guard case .picture(let type, _, let copied) = kind else { return "Soltro" }
    return ClipboardExporter.dragFileName(for: type, copied: copied)
  }

  @MainActor func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.writes }

  func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                           completionHandler: @escaping (Error?) -> Void) {
    do {
      guard mayLeave(), let picture = try store.exportableImage(for: store.current(id)), mayLeave() else { throw ClipCoreError.unknownItem(id) }
      // The main thread went on meanwhile, so a copy can have been judged and the clip be gone for good.
      _ = try store.dragKind(of: id)
      try ClipboardExporter.writeDropped(picture, to: url)
      completionHandler(nil)
    } catch {
      completionHandler(error)
    }
  }
}

/// A picture as data, and as a file for the apps that want one. A subclass of the promise can't do both:
/// AppKit never asks it for the data (tried on macOS 27.3 with a private pasteboard).
private final class PictureOut: NSObject, NSPasteboardWriting {
  private let mark: NSPasteboardItem
  private let out: DragOut
  private let pictures: [NSPasteboard.PasteboardType]
  private let file: NSFilePromiseProvider

  init(_ mark: NSPasteboardItem, _ out: DragOut, _ pictures: [String], _ file: NSFilePromiseProvider) {
    self.mark = mark
    self.out = out
    self.pictures = pictures.map { NSPasteboard.PasteboardType($0) }
    self.file = file
  }

  func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
    file.writableTypes(for: pasteboard) + mark.types + pictures
  }
  func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
    if pictures.contains(type) { return .promised }
    return mark.types.contains(type) ? [] : file.writingOptions(forType: type, pasteboard: pasteboard)
  }
  func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
    if pictures.contains(type) { return out.data(for: type.rawValue) }
    return mark.types.contains(type) ? mark.data(forType: type) : file.pasteboardPropertyList(forType: type)
  }
}

extension ClipDrag {
  private(set) static var out: DragOut?

  /// One clip, for Orbit and for other apps. Nil when it can't be dragged.
  static func item(for id: ItemID, in store: ClipStore, files: FileLinkChecker = FileLinkChecker(),
                   tell: @escaping DragOut.Tell) -> NSPasteboardWriting? {
    out?.close()
    out = DragOut(id, store: store, files: files, tell: tell)
    return out.map { $0.writer(item(for: [$0.own.rawValue])) }
  }

  /// Dropped inside Orbit, which goes by the clip's ID: from here on no app gets it.
  static func landed() {
    out?.close()
    out = nil
  }

  /// The drag is over. After a drop in another app, an app may still be reading; after anything else nobody is.
  static func end(_ operation: NSDragOperation) {
    if let out {
      if operation.isEmpty {
        out.close()
        if out.kind == .severalParts { out.tell(.severalParts) }
      } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + DragOut.lateReads) { out.close() }
      }
    }
    out = nil
    end()
  }
}

extension FileLinkChecker {
  /// Waits for the disk, but no longer than the deadline.
  func wait(for link: Data) -> FileLinkStatus {
    Answer { [status] in status(link) }.wait(deadline) ?? .unavailable
  }
}

/// Something that is found out on another thread, and waited for only so long.
private final class Answer<Value: Sendable>: Sendable {
  private let value = OSAllocatedUnfairLock<Value?>(initialState: nil)
  private let isDone = DispatchGroup()

  init(_ find: @escaping @Sendable () -> Value) {
    DispatchQueue.global(qos: .userInteractive).async(group: isDone) { [value] in
      let found = find()
      value.withLock { $0 = found }
    }
  }
  /// Nil: no answer in time.
  func wait(_ limit: TimeInterval) -> Value? {
    _ = isDone.wait(timeout: .now() + limit)
    return value.withLock { $0 }
  }
}

extension PasteNotice {
  static let storeBusy = PasteNotice(title: "Not yet. Try again.", detail: "Soltro is busy with your history.")
  static let severalParts = PasteNotice(title: "This clip has several parts.", detail: "Copy it and paste instead.")
}

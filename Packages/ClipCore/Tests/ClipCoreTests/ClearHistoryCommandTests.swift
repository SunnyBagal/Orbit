import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Confirmed Clear History and Clear All menu actions (issue 119)")
struct ClearHistoryCommandTests {
  private struct SimulatedClearError: Error, CustomStringConvertible {
    let secretPayload: String
    var description: String { secretPayload }
  }

  private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    var events: [String] = []
    var seenConfirmations: [ClearCommand.Confirmation] = []
    var refreshedCommands: [ClearCommand] = []
    var reportedErrors: [(ClearCommand, String)] = []
    var outcomes: [ClearHistoryDispatcher.Outcome] = []

    func record(_ body: (Recorder) -> Void) {
      lock.withLock { body(self) }
    }

    func snapshot<T>(_ body: (Recorder) -> T) -> T {
      lock.withLock { body(self) }
    }
  }

  private func makeDelivery() -> @Sendable (@escaping @Sendable () -> Void) -> Void {
    let queue = DispatchQueue(label: "com.sunnybagal.orbit.tests.clear.deliver.\(UUID().uuidString)")
    return { work in queue.async(execute: work) }
  }

  @Test("Clear History and Clear All expose distinct confirmation prompts making pin handling explicit")
  func confirmationCopyDistinguishesClearHistoryFromClearAll() {
    let history = ClearCommand.clearHistory.confirmation
    let all = ClearCommand.clearAll.confirmation

    #expect(ClearCommand.clearHistory.menuTitle != ClearCommand.clearAll.menuTitle)
    #expect(ClearCommand.clearHistory.menuTitle.contains("Clear History"))
    #expect(ClearCommand.clearAll.menuTitle.contains("Clear All"))

    #expect(history.command == .clearHistory)
    #expect(history.preservesPins == true)
    #expect(history.confirmButtonTitle == "Clear History")
    #expect(history.cancelButtonTitle == "Cancel")
    #expect(history.message.localizedCaseInsensitiveContains("unpinned"))
    #expect(history.message.localizedCaseInsensitiveContains("pinned"))
    #expect(history.message.localizedCaseInsensitiveContains("kept"))

    #expect(all.command == .clearAll)
    #expect(all.preservesPins == false)
    #expect(all.confirmButtonTitle == "Clear All")
    #expect(all.cancelButtonTitle == "Cancel")
    #expect(all.title.localizedCaseInsensitiveContains("pins"))
    #expect(all.message.localizedCaseInsensitiveContains("including pinned"))

    #expect(history.title != all.title)
    #expect(history.message != all.message)
    #expect(history.confirmButtonTitle != all.confirmButtonTitle)
  }

  @Test("Cancelling Clear History or Clear All leaves pinned, unpinned, and blob storage untouched")
  func cancelledConfirmationsLeaveStoreIntact() async throws {
    let store = try freshStore()
    let clock = Clock()

    let pinnedTextID = try #require(try store.copyText("pinned-cancel-text", clock: clock).itemID)
    try store.pin(pinnedTextID)
    let unpinnedBlob = Synthetic.bytes(count: 100_000, seed: 11)
    let unpinnedTextID = try #require(
      try store.copy([(T.plainText, .text("unpinned-cancel-text")), ("com.example.blob", .bytes(unpinnedBlob))], clock: clock).0.itemID
    )
    let unpinnedImageID = try #require(
      try store.copy([(T.png, .bytes(Synthetic.image(width: 120, height: 120, format: .png, seed: 12)))], clock: clock).0.itemID
    )

    let blobsBefore = try store.diskUsage().blobFileCount
    #expect(blobsBefore >= 1)

    let recorder = Recorder()
    let dispatcher = ClearHistoryDispatcher(
      store: store,
      deliver: makeDelivery(),
      confirm: { confirmation in
        recorder.record { $0.seenConfirmations.append(confirmation) }
        return false
      },
      onRefresh: { command in recorder.record { $0.refreshedCommands.append(command) } },
      onError: { command, errorType in recorder.record { $0.reportedErrors.append((command, errorType)) } },
      onCompleted: { outcome in recorder.record { $0.outcomes.append(outcome) } }
    )

    #expect(dispatcher.run(.clearHistory) == .cancelled(.clearHistory))
    #expect(dispatcher.run(.clearAll) == .cancelled(.clearAll))
    await dispatcher.drain()

    #expect(recorder.snapshot(\.seenConfirmations) == [
      ClearCommand.clearHistory.confirmation,
      ClearCommand.clearAll.confirmation,
    ])
    #expect(recorder.snapshot(\.refreshedCommands).isEmpty)
    #expect(recorder.snapshot(\.reportedErrors).isEmpty)
    #expect(recorder.snapshot(\.outcomes).isEmpty)
    #expect(dispatcher.isClearing == false)

    #expect(try store.allItems(.text).map(\.id).sorted { $0.rawValue < $1.rawValue } == [pinnedTextID, unpinnedTextID].sorted { $0.rawValue < $1.rawValue })
    #expect(try store.allItems(.images).map(\.id) == [unpinnedImageID])
    #expect(try store.pins(.text).map(\.id) == [pinnedTextID])
    #expect(try store.diskUsage().blobFileCount == blobsBefore)
    #expect(try store.summary(unpinnedTextID).title == "unpinned-cancel-text")
  }

  @Test("Confirmed Clear History runs off-main, removes unpinned text/images and orphan blobs, and preserves pins")
  func confirmedClearHistoryKeepsPinsAndRemovesUnpinned() async throws {
    let store = try freshStore()
    let clock = Clock()

    let pinnedTextMarker = "synthetic-pin-survives-\(UUID().uuidString)"
    let unpinnedTextMarker = "synthetic-unpinned-erased-\(UUID().uuidString)"

    let pinnedBlob = Synthetic.bytes(count: 100_000, seed: 21)
    let pinnedTextID = try #require(
      try store.copy([(T.plainText, .text(pinnedTextMarker)), ("com.example.pinblob", .bytes(pinnedBlob))], clock: clock).0.itemID
    )
    try store.pin(pinnedTextID)

    let pinnedImageID = try #require(
      try store.copy([(T.png, .bytes(Synthetic.image(width: 200, height: 200, format: .png, seed: 22)))], clock: clock).0.itemID
    )
    try store.pin(pinnedImageID)

    let unpinnedBlob = Synthetic.bytes(count: 100_000, seed: 23)
    let unpinnedTextID = try #require(
      try store.copy([(T.plainText, .text(unpinnedTextMarker)), ("com.example.unpinnedblob", .bytes(unpinnedBlob))], clock: clock).0.itemID
    )
    let unpinnedImageID = try #require(
      try store.copy([(T.png, .bytes(Synthetic.image(width: 200, height: 200, format: .png, seed: 24)))], clock: clock).0.itemID
    )

    let blobsBefore = try store.diskUsage().blobFileCount
    #expect(blobsBefore >= 2)

    let recorder = Recorder()
    let dispatcher = ClearHistoryDispatcher(
      store: store,
      deliver: makeDelivery(),
      confirm: { confirmation in
        recorder.record { $0.seenConfirmations.append(confirmation) }
        return true
      },
      onRefresh: { command in recorder.record { $0.refreshedCommands.append(command) } },
      onError: { command, errorType in recorder.record { $0.reportedErrors.append((command, errorType)) } },
      onCompleted: { outcome in recorder.record { $0.outcomes.append(outcome) } }
    )

    #expect(dispatcher.run(.clearHistory) == .started(.clearHistory))
    await dispatcher.drain()

    #expect(recorder.snapshot(\.seenConfirmations) == [ClearCommand.clearHistory.confirmation])
    #expect(recorder.snapshot(\.outcomes) == [.cleared(command: .clearHistory, ranOffMainThread: true)])
    #expect(recorder.snapshot(\.refreshedCommands) == [.clearHistory])
    #expect(recorder.snapshot(\.reportedErrors).isEmpty)
    #expect(dispatcher.isClearing == false)

    // Pinned text and pinned image remain intact and activatable.
    #expect(try store.allItems(.text).map(\.id) == [pinnedTextID])
    #expect(try store.allItems(.images).map(\.id) == [pinnedImageID])
    #expect(try store.summary(pinnedTextID).isPinned == true)
    #expect(try store.summary(pinnedImageID).isPinned == true)
    _ = try store.writePlan(for: pinnedTextID, mode: .normal)
    _ = try store.writePlan(for: pinnedImageID, mode: .normal)

    // Removed unpinned rows cannot be looked up, searched, or activated via stale IDs.
    #expect(throws: Error.self) { _ = try store.summary(unpinnedTextID) }
    #expect(throws: Error.self) { _ = try store.writePlan(for: unpinnedTextID, mode: .normal) }
    #expect(throws: Error.self) { _ = try store.summary(unpinnedImageID) }
    #expect(throws: Error.self) { _ = try store.writePlan(for: unpinnedImageID, mode: .normal) }

    let staleSearch = try store.search(unpinnedTextMarker, in: .text)
    #expect(staleSearch.pins.isEmpty && staleSearch.unpinned.items.isEmpty)
    let survivingPinSearch = try store.search(pinnedTextMarker, in: .text)
    #expect(survivingPinSearch.pins.map(\.id) == [pinnedTextID])

    // Unpinned blob files were swept and unpinned text was erased through WAL checkpointing.
    let usageAfter = try store.diskUsage()
    #expect(usageAfter.orphanBlobCount == 0)
    #expect(usageAfter.blobFileCount < blobsBefore)
    #expect(usageAfter.blobFileCount >= 1, "pinned blob remains on disk")
    #expect(!anyFile(under: store.directory, contains: Data(unpinnedTextMarker.utf8)))
  }

  @Test("Confirmed Clear All runs off-main and removes pinned and unpinned items, search matches, and all blobs")
  func confirmedClearAllRemovesEverythingIncludingPins() async throws {
    let store = try freshStore()
    let clock = Clock()

    let pinnedMarker = "synthetic-pin-clearall-\(UUID().uuidString)"
    let unpinnedMarker = "synthetic-unpinned-clearall-\(UUID().uuidString)"

    let pinnedBlob = Synthetic.bytes(count: 100_000, seed: 31)
    let pinnedTextID = try #require(
      try store.copy([(T.plainText, .text(pinnedMarker)), ("com.example.pinblob", .bytes(pinnedBlob))], clock: clock).0.itemID
    )
    try store.pin(pinnedTextID)

    let pinnedImageID = try #require(
      try store.copy([(T.png, .bytes(Synthetic.image(width: 200, height: 200, format: .png, seed: 32)))], clock: clock).0.itemID
    )
    try store.pin(pinnedImageID)

    let unpinnedTextID = try #require(try store.copyText(unpinnedMarker, clock: clock).itemID)

    let recorder = Recorder()
    let dispatcher = ClearHistoryDispatcher(
      store: store,
      deliver: makeDelivery(),
      confirm: { confirmation in
        recorder.record { $0.seenConfirmations.append(confirmation) }
        return true
      },
      onRefresh: { command in recorder.record { $0.refreshedCommands.append(command) } },
      onCompleted: { outcome in recorder.record { $0.outcomes.append(outcome) } }
    )

    #expect(dispatcher.run(.clearAll) == .started(.clearAll))
    await dispatcher.drain()

    #expect(recorder.snapshot(\.seenConfirmations) == [ClearCommand.clearAll.confirmation])
    #expect(recorder.snapshot(\.outcomes) == [.cleared(command: .clearAll, ranOffMainThread: true)])
    #expect(recorder.snapshot(\.refreshedCommands) == [.clearAll])
    #expect(dispatcher.isClearing == false)

    #expect(try store.allItems(.text).isEmpty)
    #expect(try store.allItems(.images).isEmpty)
    #expect(try store.pins(.text).isEmpty)
    #expect(try store.pins(.images).isEmpty)
    #expect(try store.initialSelection() == nil)

    // Stale pinned and unpinned IDs cannot be activated after Clear All.
    #expect(throws: Error.self) { _ = try store.summary(pinnedTextID) }
    #expect(throws: Error.self) { _ = try store.writePlan(for: pinnedTextID, mode: .normal) }
    #expect(throws: Error.self) { _ = try store.summary(pinnedImageID) }
    #expect(throws: Error.self) { _ = try store.summary(unpinnedTextID) }

    let pinSearch = try store.search(pinnedMarker, in: .text)
    #expect(pinSearch.pins.isEmpty && pinSearch.unpinned.items.isEmpty)

    let usageAfter = try store.diskUsage()
    #expect(usageAfter.blobFileCount == 0)
    #expect(usageAfter.orphanBlobCount == 0)
    #expect(!anyFile(under: store.directory, contains: Data(pinnedMarker.utf8)))
    #expect(!anyFile(under: store.directory, contains: Data(unpinnedMarker.utf8)))
  }

  @Test("Clear failure after row commit still reloads views before reporting error type without clipboard content")
  func clearFailureAfterRowCommitStillRefreshesViewsAndReportsErrorTypeOnly() async throws {
    let store = try freshStore()
    let clock = Clock()
    let pinnedID = try #require(try store.copyText("keep-pin-on-partial-error", clock: clock).itemID)
    try store.pin(pinnedID)
    let deletedBeforeErrorID = try #require(try store.copyText("deleted-before-blob-sweep-error", clock: clock).itemID)

    let sensitivePayload = "SYNTHETIC-SECRET-MUST-NOT-LEAK"
    let recorder = Recorder()

    let dispatcher = ClearHistoryDispatcher(
      store: store,
      deliver: makeDelivery(),
      confirm: { _ in true },
      onRefresh: { command in
        recorder.record {
          $0.refreshedCommands.append(command)
          $0.events.append("refresh-\(command.rawValue)")
        }
      },
      onError: { command, errorType in
        recorder.record {
          $0.reportedErrors.append((command, errorType))
          $0.events.append("error-\(command.rawValue)-\(errorType)")
        }
      },
      onCompleted: { outcome in recorder.record { $0.outcomes.append(outcome) } },
      // Simulate ClipStore.clearHistory committing row deletes and then throwing during blob sweep / WAL checkpoint.
      clearHistory: {
        try store.clearHistory()
        throw SimulatedClearError(secretPayload: sensitivePayload)
      },
      clearAll: {
        throw SimulatedClearError(secretPayload: sensitivePayload)
      }
    )

    #expect(dispatcher.run(.clearHistory) == .started(.clearHistory))
    #expect(dispatcher.run(.clearAll) == .started(.clearAll))
    await dispatcher.drain()

    #expect(recorder.snapshot(\.outcomes) == [
      .failed(command: .clearHistory, errorType: "SimulatedClearError", ranOffMainThread: true),
      .failed(command: .clearAll, errorType: "SimulatedClearError", ranOffMainThread: true),
    ])
    // Views reload BEFORE reporting the error on both confirmed attempts so rows committed before
    // the thrown error cannot remain visible or selectable.
    #expect(recorder.snapshot(\.refreshedCommands) == [.clearHistory, .clearAll])
    #expect(recorder.snapshot(\.events) == [
      "refresh-clearHistory",
      "error-clearHistory-SimulatedClearError",
      "refresh-clearAll",
      "error-clearAll-SimulatedClearError",
    ])

    let errors = recorder.snapshot(\.reportedErrors)
    #expect(errors.count == 2)
    #expect(errors[0].0 == .clearHistory && errors[0].1 == "SimulatedClearError")
    #expect(errors[1].0 == .clearAll && errors[1].1 == "SimulatedClearError")
    for (_, errorType) in errors {
      #expect(!errorType.contains(sensitivePayload))
    }

    // Confirm the committed row delete actually took effect in storage before the thrown error.
    #expect(try store.allItems(.text).map(\.id) == [pinnedID])
    #expect(throws: Error.self) { _ = try store.summary(deletedBeforeErrorID) }
    #expect(dispatcher.isClearing == false)
  }
}

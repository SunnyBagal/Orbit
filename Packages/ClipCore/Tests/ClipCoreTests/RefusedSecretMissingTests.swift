import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// Whoever keeps clips by ID asks `clipsToForget` which of them to forget.
@Suite("A secret that couldn't be deleted yet is to be forgotten")
struct RefusedSecretMissingTests {
  private func refuse(_ store: ClipStore, _ on: Bool) throws {
    try store.db.write { try $0.execute(sql: on
      ? "CREATE TRIGGER refuse BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'refused'); END" : "DROP TRIGGER refuse") }
  }

  @Test("Refused, also after a restart, and once it is gone")
  func refused() throws {
    let store = try freshStore(), clock = Clock()
    let kept = try #require(try store.copyText("synthetic kept", clock: clock).itemID)
    let secret = try #require(try store.copyText("synthetic secret", clock: clock).itemID)
    let both: Set = [kept.rawValue, secret.rawValue]
    #expect(try store.clipsToForget(both).isEmpty, "control")
    try refuse(store, true)
    store.removeSecret(secret)
    #expect(store.hasUnfinishedRemovals, "control: the delete was refused")
    #expect(try store.clipsToForget(both) == [secret.rawValue])
    #expect(try store.clipsToForget([kept.rawValue]).isEmpty, "only what was asked for")
    #expect(try store.missingClips(both).isEmpty, "it is still stored")
    try refuse(store, false)
    store.finishRemovals()
    #expect(try !store.hasUnfinishedRemovals && store.clipsToForget(both) == [secret.rawValue])
  }

  @Test("Control: a staged delete is still here, because Undo can bring it back")
  func staged() throws {
    let store = try freshStore(), clip = try #require(try store.copyText("synthetic staged", clock: Clock()).itemID)
    let token = try store.stageDelete([clip], asked: true)
    #expect(try store.clipsToForget([clip.rawValue]).isEmpty)
    #expect(try store.undoStagedDelete(token: token) == [clip])
  }
}

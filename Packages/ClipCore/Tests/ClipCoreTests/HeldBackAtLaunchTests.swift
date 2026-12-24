import ClipCore
import Foundation
import Testing

@Suite("What was held back when Orbit stopped")
struct HeldBackAtLaunchTests {
  private func with(_ run: (UserDefaults, ClipStore) throws -> Void) throws {
    let suite = "com.sunnybagal.orbit.tests.held.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try run(defaults, freshStore())
  }

  @Test("A timed pause that is over at the launch still counts, once")
  func endedPause() throws {
    try with { defaults, store in
      let first = CapturePauseController(store: store, defaults: defaults)
      #expect(!first.wasHoldingBack)
      first.pause(.fifteenMinutes)
      let later = Date().addingTimeInterval(16 * 60)
      let second = CapturePauseController(store: store, defaults: defaults, now: { later })
      #expect(second.wasHoldingBack && !second.isPaused)
      #expect(!CapturePauseController(store: store, defaults: defaults).wasHoldingBack)
    }
  }

  @Test("A pause that was resumed doesn't count")
  func resumed() throws {
    try with { defaults, store in
      let first = CapturePauseController(store: store, defaults: defaults)
      first.pause(.untilResumed)
      #expect(CapturePauseController(store: store, defaults: defaults).wasHoldingBack)
      first.resume()
      #expect(!CapturePauseController(store: store, defaults: defaults).wasHoldingBack)
    }
  }

  @Test("Ignore Next Copy counts while it is on, and not once it is used")
  func ignoreNext() throws {
    try with { defaults, store in
      let first = CapturePauseController(store: store, defaults: defaults)
      first.setIgnoreNextCopy(true)
      #expect(CapturePauseController(store: store, defaults: defaults).wasHoldingBack)
      #expect(!CapturePauseController(store: store, defaults: defaults).wasHoldingBack)
      first.setIgnoreNextCopy(true)
      try store.update { $0.ignoreNextCopy = false }
      first.ignoreNextMayBeUsed()
      #expect(!CapturePauseController(store: store, defaults: defaults).wasHoldingBack)
    }
  }
}

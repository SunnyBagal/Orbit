@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// T441: the repairs of four faults that T434's search found. All content is made up.
@Suite("Repairs of fault search 4")
struct FaultSearchFourRepairTests {
  // MARK: Ignored apps

  /// macOS treats bundle identifiers as the same whatever their case. Settings takes them typed by hand.
  @Test("a listed app counts whatever the case of its identifier, in both list modes", arguments: [false, true])
  func listedAppInAnotherCase(onlyListed: Bool) throws {
    var settings = Settings()
    settings.ignoredApps = ["com.example.secrets", "COM.Example.Upper"]
    settings.ignoreAllAppsExceptListed = onlyListed
    let store = try freshStore(settings), clock = Clock()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    for (n, app) in ["com.example.secrets", "com.example.Secrets", "com.example.upper"].enumerated() {
      let front = try store.copyText("in front \(n)", clock: clock, app: app)
      let named = try store.copy([(T.plainText, .text("named \(n)")), (T.source, .text(app))], app: "com.example.front", clock: clock).0
      #expect((front == .skipped(.ignoredApp)) == !onlyListed, "\(app) in front")
      #expect((named == .skipped(.ignoredApp)) == !onlyListed, "\(app) named by the copy")
    }
    let other = try store.copyText("another app", clock: clock, app: "com.example.secrets2")
    #expect((other == .skipped(.ignoredApp)) == onlyListed)
    #expect(store.settings.ignoredApps == ["com.example.secrets", "COM.Example.Upper"], "the list stays as it was typed")
  }
}

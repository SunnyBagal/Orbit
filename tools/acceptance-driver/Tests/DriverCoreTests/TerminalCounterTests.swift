@testable import DriverCore
import Foundation
import Testing

@Test("Only the three fixed root links expand before a no-follow open")
func terminalRootPaths() {
  for root in ["/var", "/tmp", "/etc"] {
    #expect(TerminalCounter.physicalPath(root) == "/private" + root)
    #expect(TerminalCounter.physicalPath(root + "/folders/example") == "/private" + root + "/folders/example")
  }
  for path in ["/private/var/folders", "/various", "/tmp-copy", "/etcetera", "/outside/var", "var/folders"] {
    #expect(TerminalCounter.physicalPath(path) == path)
  }
}

@Test("Terminal counts require a driver-issued empty file in the original private directory")
func terminalTicket() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent("orbit-acceptance." + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? fm.removeItem(at: root) }
  #expect(throws: TerminalCounter.Failure.self) { try TerminalCounter.claim(in: root, ticket: UUID()) }
  let redirected = root.appendingPathComponent("orbit-acceptance.link")
  try fm.createSymbolicLink(at: redirected, withDestinationURL: root)
  #expect(throws: TerminalCounter.Failure.self) { try TerminalCounter.issue(in: redirected) }
  let ticket = try TerminalCounter.issue(in: root)
  let file = TerminalCounter.url(in: root, ticket: ticket)
  let alias = root.appendingPathComponent("alias")
  try fm.linkItem(at: file, to: alias)
  #expect(throws: TerminalCounter.Failure.self) { try TerminalCounter.claim(in: root, ticket: ticket) }
  try fm.removeItem(at: alias)
  try TerminalCounter.claim(in: root, ticket: ticket).close()
  #expect(try String(contentsOf: file, encoding: .utf8) == "0")
  #expect(throws: TerminalCounter.Failure.self) { try TerminalCounter.claim(in: root, ticket: ticket) }
  let other = try TerminalCounter.issue(in: root)
  let linked = TerminalCounter.url(in: root, ticket: other)
  try fm.removeItem(at: linked)
  try fm.createSymbolicLink(at: linked, withDestinationURL: file)
  #expect(throws: TerminalCounter.Failure.self) { try TerminalCounter.claim(in: root, ticket: other) }
}

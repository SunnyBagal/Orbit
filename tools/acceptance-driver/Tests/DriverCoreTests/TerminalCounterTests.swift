import DriverCore
import Foundation
import Testing

@Test("Terminal counts require a driver-issued empty file in the original private directory")
func terminalTicket() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("orbit-acceptance." + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  defer { try? fm.removeItem(at: root) }
  #expect(throws: TerminalCounter.Failure.self) { try TerminalCounter.claim(in: root, ticket: UUID()) }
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

import AcceptanceChecks
import DriverCore
import Testing

@Test("A failed write stays fatal even if a later check passes")
func incompleteResults() throws {
  enum Fault: Error { case full }
  let pass = CheckResult(id: "A001", status: .pass, reason: "ok")
  var delivery = ResultDelivery()
  #expect(!delivery.passed)
  try delivery.record(pass) { _ in }
  #expect(delivery.passed)
  do {
    try delivery.record(.skipped("A002", "fixture")) { _ in throw Fault.full }
    Issue.record("write error was swallowed")
  } catch Fault.full {}
  try delivery.record(pass) { _ in }
  #expect(!delivery.passed)
}

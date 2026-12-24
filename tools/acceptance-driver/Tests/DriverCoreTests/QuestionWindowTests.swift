import Testing

@testable import DriverCore

/// A024 waits for the question that Clear History asks, and for it to close on Esc.
@Suite struct QuestionWindowTests {
  /// What macOS answered for windows built with the same styles, read from another process (T386).
  @Test("Only an alert counts as a question", arguments: [
    ("an alert", "AXDialog", false, true),
    ("the hover window, a history panel, a hint or the welcome", "AXSystemDialog", false, false),
    ("the Library with Settings", "AXStandardWindow", false, false),
  ])
  func onlyAnAlert(window: String, subrole: String, modal: Bool, isQuestion: Bool) {
    #expect(OrbitMarks.isQuestion(subrole: subrole, modal: modal) == isQuestion, "\(window)")
  }

  @Test("A modal window is a question whatever its subrole, and an unreadable one is not")
  func modalOrUnreadable() {
    #expect(OrbitMarks.isQuestion(subrole: "AXSystemDialog", modal: true))
    #expect(OrbitMarks.isQuestion(subrole: nil, modal: true))
    #expect(!OrbitMarks.isQuestion(subrole: nil, modal: nil))
  }
}

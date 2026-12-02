import ClipCore
import Testing

@Suite("Paste decision without Accessibility (F044)")
struct PasteDecisionTests {
  @Test("F044 Accessibility denied: paste activation resolves to copy-only with hint and never posts ⌘V",
        arguments: [WriteMode.normal, .plainText])
  func deniedResolvesToCopyOnlyWithHint(mode: WriteMode) {
    let decision = PasteDecision { false }
    let outcome = decision.resolve(mode: mode)
    #expect(outcome == .copyOnlyWithHint("Copied. Press ⌘V to paste"))
    #expect(outcome.shouldPostCommandV == false)
    #expect(outcome.hint == "Copied. Press ⌘V to paste")
  }

  @Test("F044 Accessibility granted: paste activation resolves to posting ⌘V with no hint",
        arguments: [WriteMode.normal, .plainText])
  func grantedResolvesToPostCommandV(mode: WriteMode) {
    let decision = PasteDecision { true }
    let outcome = decision.resolve(mode: mode)
    #expect(outcome == .postCommandV)
    #expect(outcome.shouldPostCommandV == true)
    #expect(outcome.hint == nil)
  }

  @Test("F044 trust is checked on every activation: granting later posts ⌘V without a relaunch")
  func checkedOnEveryActivationWithoutRelaunch() {
    var trusted = false
    var checks = 0
    let decision = PasteDecision {
      checks += 1
      return trusted
    }

    let beforeGrant = decision.resolve(mode: .normal)
    #expect(beforeGrant == .copyOnlyWithHint("Copied. Press ⌘V to paste"))
    #expect(checks == 1)

    trusted = true
    let afterGrant = decision.resolve(mode: .normal)
    #expect(afterGrant == .postCommandV)
    #expect(checks == 2)

    let plainAfterGrant = decision.resolve(mode: .plainText)
    #expect(plainAfterGrant == .postCommandV)
    #expect(checks == 3)

    trusted = false
    let afterRevoke = decision.resolve(mode: .normal)
    #expect(afterRevoke == .copyOnlyWithHint("Copied. Press ⌘V to paste"))
    #expect(checks == 4)
  }

  @Test("F044 ⌘ copy-only activation resolves to copy-only with no permission hint regardless of trust",
        arguments: [false, true])
  func copyOnlyNeverShowsHintOrPosts(trusted: Bool) {
    var checks = 0
    let decision = PasteDecision {
      checks += 1
      return trusted
    }

    let outcome = decision.resolve(mode: .copyOnly)
    #expect(outcome == .copyOnly)
    #expect(outcome.shouldPostCommandV == false)
    #expect(outcome.hint == nil)
    #expect(checks == 0)
  }
}

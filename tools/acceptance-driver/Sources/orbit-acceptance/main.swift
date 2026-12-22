import AcceptanceChecks
import DriverCore
import AppKit
import ApplicationServices

/// Entry point. See tools/acceptance-driver/README.md for the owner command and prerequisites.
/// Agents never run this: it needs Accessibility and drives the real desktop.
@MainActor
func runDriver() -> Int32 {
  let arguments: [String]
  do { arguments = try Options.ownerArguments(Array(CommandLine.arguments.dropFirst())) }
  catch {
    FileHandle.standardError.write(Data("Explicit --owner-run required.\n".utf8))
    return 2
  }
  if arguments.first == "--terminal-receiver" {
    guard arguments.count == 3, let ticket = UUID(uuidString: arguments[2]) else { return 2 }
    do { try receiveTerminalInput(in: URL(fileURLWithPath: arguments[1], isDirectory: true), ticket: ticket); return 0 }
    catch { return 1 }
  }

  let options: Options
  do { options = try Options.parse(arguments) }
  catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    return 2
  }
  for signalNumber in [SIGINT, SIGTERM, SIGHUP] { signal(signalNumber) { _ in stopRequested = true } }

  let output = URL(fileURLWithPath: options.output, isDirectory: true)
  let screens = NSScreen.screens
  let profile = HardwareProfile(
    screens: screens.count,
    hasNotchScreen: screens.contains { $0.safeAreaInsets.top > 0 },
    hasScreenWithoutNotch: screens.contains { $0.safeAreaInsets.top == 0 },
    // A021 puts the TextEdit scratch window into full screen; it reports skipped if that fails.
    fullScreenAppAvailable: NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") != nil)
  // The only Orbit this driver knows. No option names another one.
  let copies = NSRunningApplication.runningApplications(withBundleIdentifier: TestCopy.bundleID)
  let orbit = copies.count == 1 ? copies.first : nil
  let version = orbit?.bundleURL.flatMap(Bundle.init(url:))?
    .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
  let info = RunInfo(driverRevision: options.revision, orbitVersion: version,
                     startedAt: ISO8601DateFormatter().string(from: Date()), screens: profile.screens,
                     hasNotchScreen: profile.hasNotchScreen, trialsPerApp: options.trialsPerApp,
                     clickTrials: options.clickTrials)

  var delivery = ResultDelivery()
  func record(_ result: CheckResult) {
    do { try delivery.record(result) { try ResultWriter.write($0, to: output) } }
    catch { FileHandle.standardError.write(Data("could not write \(result.id).json\n".utf8)) }
    print(ResultWriter.summaryLine(result))
  }

  do { try ResultWriter.write(info, to: output) }
  catch {
    FileHandle.standardError.write(Data("could not write results to the --out directory\n".utf8))
    return 1
  }

  // Preflight: anything missing fails every selected built check with the reason.
  var setupFailure: String?
  var confirmed: (copy: TestCopy.Confirmed, store: StoreProbe)?
  if !AXIsProcessTrusted() || !CGPreflightPostEventAccess() || !CGPreflightListenEventAccess() {
    setupFailure = "the terminal running the driver needs Accessibility and Input Monitoring"
  } else if let orbit {
    do {
      let copy = try TestCopy.confirm(orbit.processIdentifier, place: .current)
      confirmed = (copy, try StoreProbe(copy))
    } catch let refusal as DriverError { setupFailure = refusal.reason }
    catch { setupFailure = (error as? StoreProbe.Failure)?.reason ?? "Orbit's store could not be opened" }
  } else {
    setupFailure = "the test copy is not running exactly once (scripts/prepare_test_copy.py)"
  }

  let scratchTemplate = (NSTemporaryDirectory() as NSString).appendingPathComponent("orbit-acceptance.XXXXXXXX")
  var template = Array(scratchTemplate.utf8CString)
  let scratchPath = mkdtemp(&template).map { String(cString: $0) }
  if setupFailure == nil && scratchPath == nil { setupFailure = "could not create a scratch directory" }

  var session: Session?
  if setupFailure == nil, let orbit, let confirmed, let scratchPath, let resolved = canonicalPath(scratchPath) {
    var generator = SystemRandomNumberGenerator()
    let tokens = TokenFactory(runTag: TokenFactory.randomTag(using: &generator))
    let made = Session(options: options, orbit: orbit, copy: confirmed.copy, store: confirmed.store,
                       targets: Targets(scratch: URL(fileURLWithPath: resolved, isDirectory: true)), tokens: tokens)
    do {
      try made.start()
      session = made
    } catch {
      setupFailure = (error as? DriverError)?.reason ?? "event guard failed"
      made.outbox.clearOwnClip()
      made.stop()
    }
  }

  // The checks come from AcceptanceTests (frozen); each slice registers its own. An ID no
  // check claims reports skipped; an ID two checks claim fails without running either.
  let resolved = Registry.resolveLinked()
  if !resolved.unknown.isEmpty {
    print("Ignored \(resolved.unknown.count) checks whose IDs are not in the catalog.")
  }
  for entry in Catalog.all {
    let id = entry.id
    let selected = options.only.map { $0.contains(id) } ?? true
    let check = resolved.checks[id]
    if selected && resolved.conflicts.contains(id) {
      record(CheckResult(id: id, status: .fail, reason: "more than one check claims this ID"))
    } else if let reason = Planner.skipReason(for: id, check: check, profile: profile, selected: options.only) {
      record(.skipped(id, reason))
    } else if let reason = TestCopy.notCovered[id] {
      record(.skipped(id, reason))
    } else if let setupFailure {
      record(CheckResult(id: id, status: .fail, reason: "setup: " + setupFailure))
    } else if stopRequested {
      record(CheckResult(id: id, status: .fail, reason: "run interrupted before this check"))
    } else if let session, session.outsideCopy {
      record(CheckResult(id: id, status: .fail, reason: ClipGuard.outsideCopy))
    } else if let session, let check {
      session.pinKeyRefused = false
      session.overPinLimit = nil
      let result: CheckResult
      do { result = try check.run(on: session) }
      catch { result = CheckResult(id: id, status: .fail, reason: "driver error: " + HarnessError.reason(error)) }
      // A ⌘P the selection guard refused fails the check, even if the check swallowed it;
      // a row action not sent because of Orbit's pin limit makes it skipped.
      // A check during which something else was copied can't pass, even if no event was refused.
      let judged = PinKeyGuard.apply(refused: session.pinKeyRefused, overPinLimit: session.overPinLimit, to: result)
      try? session.closePanels()
      session.lookForOutsideCopy()
      record(ClipGuard.apply(outsideCopy: session.outsideCopy, to: judged))
    } else {
      record(CheckResult(id: id, status: .fail, reason: "setup: the run did not start"))
    }
  }

  var cleanedUp = true
  if let session {
    cleanedUp = session.targets.closeAll()
    let leftovers = session.leftoverPins()
    session.outbox.clearOwnClip()
    session.stop()
    if session.outsideCopy { print("Stopped: \(ClipGuard.outsideCopy).") }
    print("Synthetic orbit-acceptance items left in Orbit's history: \(session.created.count).")
    PinKeyGuard.leftoverLines(leftovers).forEach { print($0) }
    session.settingsReport.forEach { print($0) }
  }
  if let scratchPath { try? FileManager.default.removeItem(atPath: scratchPath) }
  if !cleanedUp { print("Warning: a scratch window could not be closed; close it without saving.") }
  print("Results: \(output.path)")
  return delivery.passed && cleanedUp ? 0 : 1
}

exit(MainActor.assumeIsolated { runDriver() })

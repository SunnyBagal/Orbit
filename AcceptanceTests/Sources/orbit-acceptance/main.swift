import AcceptanceCore
import AppKit
import ApplicationServices

/// Entry point. See AcceptanceTests/README.md for the owner command and prerequisites.
/// Agents never run this: it needs Accessibility and drives the real desktop.
@MainActor
func runDriver() -> Int32 {
  let arguments = Array(CommandLine.arguments.dropFirst())
  if arguments.count == 2, arguments[0] == "--terminal-receiver" {
    do { try receiveTerminalInput(in: URL(fileURLWithPath: arguments[1], isDirectory: true)); return 0 }
    catch { return 1 }
  }

  let options: Options
  do { options = try Options.parse(arguments) }
  catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    return 2
  }
  for signalNumber in [SIGINT, SIGTERM, SIGHUP] { signal(signalNumber) { _ in interrupted = true } }

  let output = URL(fileURLWithPath: options.output, isDirectory: true)
  let screens = NSScreen.screens
  let profile = HardwareProfile(
    screens: screens.count,
    hasNotchScreen: screens.contains { $0.safeAreaInsets.top > 0 },
    hasScreenWithoutNotch: screens.contains { $0.safeAreaInsets.top == 0 },
    fullScreenAppAvailable: false)  // detected by the slice that builds A021
  let orbit = NSRunningApplication.runningApplications(withBundleIdentifier: "com.sunnybagal.orbit")
    .first { $0.bundleURL?.path == "/Applications/Orbit.app" }
  let version = orbit?.bundleURL.flatMap(Bundle.init(url:))?
    .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
  let info = RunInfo(driverRevision: options.revision, orbitVersion: version,
                     startedAt: ISO8601DateFormatter().string(from: Date()), screens: profile.screens,
                     hasNotchScreen: profile.hasNotchScreen, trialsPerApp: options.trialsPerApp,
                     clickTrials: options.clickTrials)

  var results: [CheckResult] = []
  func record(_ result: CheckResult) {
    results.append(result)
    do { try ResultWriter.write(result, to: output) }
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
  var store: StoreProbe?
  if !AXIsProcessTrusted() || !CGPreflightPostEventAccess() || !CGPreflightListenEventAccess() {
    setupFailure = "the terminal running the driver needs Accessibility and Input Monitoring"
  } else if orbit == nil {
    setupFailure = "Orbit is not running from /Applications/Orbit.app"
  } else {
    do { store = try StoreProbe() }
    catch { setupFailure = (error as? StoreProbe.Failure)?.reason ?? "Orbit's store could not be opened" }
  }

  let scratchTemplate = (NSTemporaryDirectory() as NSString).appendingPathComponent("orbit-acceptance.XXXXXXXX")
  var template = Array(scratchTemplate.utf8CString)
  let scratchPath = mkdtemp(&template).map { String(cString: $0) }
  if setupFailure == nil && scratchPath == nil { setupFailure = "could not create a scratch directory" }

  var session: Session?
  if setupFailure == nil, let orbit, let store, let scratchPath, let resolved = canonicalPath(scratchPath) {
    var generator = SystemRandomNumberGenerator()
    let tokens = TokenFactory(runTag: TokenFactory.randomTag(using: &generator))
    let made = Session(options: options, orbit: orbit, store: store,
                       targets: Targets(scratch: URL(fileURLWithPath: resolved, isDirectory: true)), tokens: tokens)
    do {
      try made.start()
      session = made
    } catch {
      setupFailure = (error as? DriverError)?.reason ?? "event guard failed"
    }
  }

  for check in Catalog.all {
    if let reason = Planner.skipReason(for: check, profile: profile, selected: options.only) {
      record(.skipped(check.id, reason))
    } else if let setupFailure {
      record(CheckResult(id: check.id, status: .fail, reason: "setup: " + setupFailure))
    } else if interrupted {
      record(CheckResult(id: check.id, status: .fail, reason: "run interrupted before this check"))
    } else if let session {
      do { record(try session.run(check.id)) }
      catch {
        record(CheckResult(id: check.id, status: .fail,
                           reason: "driver error: " + ((error as? DriverError)?.reason ?? "unexpected")))
      }
      try? session.closePanels()
    }
  }

  var cleanedUp = true
  if let session {
    cleanedUp = session.targets.closeAll()
    session.stop()
    print("Synthetic orbit-acceptance items left in Orbit's history: \(session.created.count) (pins removed).")
  }
  if let scratchPath { try? FileManager.default.removeItem(atPath: scratchPath) }
  if !cleanedUp { print("Warning: a scratch window could not be closed; close it without saving.") }
  print("Results: \(output.path)")
  let ran = results.filter { $0.status != .skipped }
  return !ran.isEmpty && ran.allSatisfy { $0.status == .pass } && cleanedUp ? 0 : 1
}

exit(MainActor.assumeIsolated { runDriver() })

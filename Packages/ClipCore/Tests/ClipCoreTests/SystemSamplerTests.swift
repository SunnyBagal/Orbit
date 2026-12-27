import Foundation
import os
import XCTest
@testable import ClipCore

final class SystemSamplerTests: XCTestCase {
  func testMemoryFormulaNormalAndAvailableWithSwapTotal() {
    let page: UInt64 = 16_384
    let total: UInt64 = 16 * 1024 * 1024 * 1024
    let counters = SystemMemoryCounters(
      totalBytes: total,
      pageSize: page,
      internalPages: 300_000,
      purgeablePages: 50_000,
      wiredPages: 200_000,
      compressedPages: 150_000,
      swapUsedBytes: 512 * 1024 * 1024,
      swapTotalBytes: 2048 * 1024 * 1024
    )
    let reading = SystemSampler.computeMemory(counters, pressure: .normal)
    XCTAssertNotNil(reading)
    XCTAssertEqual(reading?.appBytes, 250_000 * page)
    XCTAssertEqual(reading?.wiredBytes, 200_000 * page)
    XCTAssertEqual(reading?.compressedBytes, 150_000 * page)
    XCTAssertEqual(reading?.usedBytes, 600_000 * page)
    XCTAssertEqual(reading?.availableBytes, total - 600_000 * page)
    XCTAssertEqual(reading?.swapUsedBytes, 512 * 1024 * 1024)
    XCTAssertEqual(reading?.swapTotalBytes, 2048 * 1024 * 1024)
    XCTAssertEqual(reading?.pressure, .normal)
    XCTAssertEqual(reading?.usedFraction ?? -1, Double(600_000 * page) / Double(total), accuracy: 1e-9)
  }

  func testMemoryPurgeableExceedingInternalDoesNotUnderflow() {
    let counters = SystemMemoryCounters(
      totalBytes: 8_000_000_000,
      pageSize: 4096,
      internalPages: 10,
      purgeablePages: 25,
      wiredPages: 100,
      compressedPages: 50
    )
    let reading = SystemSampler.computeMemory(counters, pressure: .warning)
    XCTAssertEqual(reading?.appBytes, 0)
    XCTAssertEqual(reading?.usedBytes, 150 * 4096)
    XCTAssertEqual(reading?.pressure, .warning)
  }

  func testMemoryUsedAboveTotalClampsAvailableAndFraction() {
    let counters = SystemMemoryCounters(
      totalBytes: 1000,
      pageSize: 100,
      internalPages: 10,
      purgeablePages: 0,
      wiredPages: 5,
      compressedPages: 2
    )
    let reading = SystemSampler.computeMemory(counters, pressure: .critical)
    XCTAssertEqual(reading?.usedBytes, 1700)
    XCTAssertEqual(reading?.availableBytes, 0)
    XCTAssertEqual(reading?.usedFraction, 1.0)
  }

  func testMemoryRejectsZeroTotalZeroPageAndOverflow() {
    let zeroTotal = SystemMemoryCounters(totalBytes: 0, pageSize: 4096, internalPages: 1, purgeablePages: 0, wiredPages: 1, compressedPages: 1)
    let zeroPage = SystemMemoryCounters(totalBytes: 4096, pageSize: 0, internalPages: 1, purgeablePages: 0, wiredPages: 1, compressedPages: 1)
    let overflow = SystemMemoryCounters(totalBytes: 4096, pageSize: 16_384, internalPages: UInt64.max / 2, purgeablePages: 0, wiredPages: 0, compressedPages: 0)
    XCTAssertNil(SystemSampler.computeMemory(zeroTotal, pressure: .normal))
    XCTAssertNil(SystemSampler.computeMemory(zeroPage, pressure: .normal))
    XCTAssertNil(SystemSampler.computeMemory(overflow, pressure: .normal))
  }

  func testMemoryPressureOnlyAcceptsPublicConstants() {
    XCTAssertEqual(SystemMemoryPressure.fromSysctlLevel(1), .normal)
    XCTAssertEqual(SystemMemoryPressure.fromSysctlLevel(2), .warning)
    XCTAssertEqual(SystemMemoryPressure.fromSysctlLevel(4), .critical)
    for odd: Int32? in [nil, 0, -1, 3, 5, 8, 99] {
      XCTAssertEqual(SystemMemoryPressure.fromSysctlLevel(odd), .unknown)
    }
  }

  func testCPUFirstSamplePendingThenPercentThenBackwardsResets() {
    var cpu = SystemCPUState()
    XCTAssertEqual(cpu.sample(.init(user: 100, system: 50, idle: 850, nice: 0)), .pending)
    XCTAssertEqual(cpu.sample(.init(user: 130, system: 70, idle: 900, nice: 0)), .value(50.0))
    XCTAssertEqual(cpu.sample(.init(user: 130, system: 70, idle: 900, nice: 0)), .pending)
    XCTAssertEqual(cpu.sample(.init(user: 140, system: 75, idle: 975, nice: 10)), .value(25.0))
    XCTAssertEqual(cpu.sample(.init(user: 10, system: 75, idle: 980, nice: 10)), .pending)
    XCTAssertEqual(cpu.sample(.init(user: 20, system: 85, idle: 1060, nice: 10)), .value(20.0))
    XCTAssertEqual(cpu.sample(.init(user: 30, system: 95, idle: 100, nice: 10)), .pending)
  }

  func testGraphicsUtilizationAndModelValidMissingAndOddKeys() {
    let full = SystemSampler.parseGraphicsReading(from: [
      "model": "Apple M1 Pro",
      "PerformanceStatistics": ["Device Utilization %": 57],
    ])
    XCTAssertEqual(full, SystemGraphicsReading(name: "Apple M1 Pro", percent: 57.0))

    let noModel = SystemSampler.parseGraphicsReading(from: [
      "PerformanceStatistics": ["Device Utilization %": NSNumber(value: 42.5)],
    ])
    XCTAssertEqual(noModel, SystemGraphicsReading(name: nil, percent: 42.5))

    XCTAssertNil(SystemSampler.parseGraphicsUtilization(from: nil))
    XCTAssertNil(SystemSampler.parseGraphicsUtilization(from: [:]))
    XCTAssertNil(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": [:]]))
    XCTAssertNil(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": "not-a-dict"]))
    XCTAssertNil(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": ["Device Utilization %": "16"]]))
    XCTAssertNil(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": ["Device Utilization %": true]]))
    XCTAssertNil(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": ["Device Utilization %": NSNumber(value: true)]]))
    XCTAssertNil(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": ["Device Utilization %": -1]]))
    XCTAssertNil(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": ["Device Utilization %": 101]]))
    XCTAssertNil(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": ["Device Utilization %": Double.nan]]))
    XCTAssertNil(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": ["Device Utilization %": Double.infinity]]))

    let multi: [[String: Any]] = [
      ["model": "Bad", "PerformanceStatistics": ["Device Utilization %": "bad"]],
      ["model": "GPU A", "PerformanceStatistics": ["Device Utilization %": 12]],
      ["model": "GPU B", "PerformanceStatistics": ["Device Utilization %": 64]],
    ]
    XCTAssertEqual(SystemSampler.graphicsReading(fromAccelerators: multi), SystemGraphicsReading(name: "GPU B", percent: 64.0))
    XCTAssertNil(SystemSampler.graphicsReading(fromAccelerators: [["PerformanceStatistics": ["Device Utilization %": 250]]]))
  }

  func testDisksStartVolumeFirstAndOddOnesLeftOut() {
    let disks = SystemSampler.computeDisks([
      SystemVolumeInfo(name: "Work SSD", isRoot: false, availableBytes: 400_000_000_000, totalBytes: 1_000_000_000_000),
      SystemVolumeInfo(name: "Macintosh HD", isRoot: true, availableBytes: 30_700_000_000, totalBytes: 494_384_795_648),
      // More free than there is.
      SystemVolumeInfo(name: "Corrupt", isRoot: false, availableBytes: 600, totalBytes: 500),
      SystemVolumeInfo(name: "Archive", isRoot: false, availableBytes: 1, totalBytes: 2),
    ])
    XCTAssertEqual(disks.map(\.name), ["Macintosh HD", "Archive", "Work SSD"])
    XCTAssertEqual(disks.map(\.isRoot), [true, false, false])
    XCTAssertEqual(disks[2].usedFraction, 0.6, accuracy: 1e-9)
  }

  func testUptimeFormatting() {
    XCTAssertEqual(SystemSampler.formatUptime(2 * 86400 + 18 * 3600 + 120), "up 2d 18h")
    XCTAssertEqual(SystemSampler.formatUptime(5 * 3600 + 12 * 60), "up 5h 12m")
    XCTAssertEqual(SystemSampler.formatUptime(23 * 60), "up 23m")
    XCTAssertEqual(SystemSampler.formatUptime(0), "up 0m")
    XCTAssertNil(SystemSampler.formatUptime(-5))
    XCTAssertNil(SystemSampler.formatUptime(nil))
  }

  func testTopAppsGroupingByOuterAppPathAndParentChain() {
    let uid: UInt32 = 501
    // Brave Browser + 3 nested helpers (including one under launchd pid 1) -> all fold into ONE row
    var procs: [SystemProcessSample] = [
      .init(pid: 100, ppid: 1, startTimeUsec: 1000, uid: uid,
            executablePath: "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
            name: "Brave Browser", physFootprint: 500_000_000),
      .init(pid: 101, ppid: 100, startTimeUsec: 1010, uid: uid,
            executablePath: "/Applications/Brave Browser.app/Contents/Frameworks/Brave Framework.framework/Helpers/Brave Browser Helper (Renderer).app/Contents/MacOS/Brave Browser Helper (Renderer)",
            name: "Brave Browser Helper", physFootprint: 900_000_000),
      .init(pid: 102, ppid: 1, startTimeUsec: 1020, uid: uid,
            executablePath: "/Applications/Brave Browser.app/Contents/Frameworks/Brave Framework.framework/Helpers/Brave Browser Helper (GPU).app/Contents/MacOS/Brave Browser Helper (GPU)",
            name: "Brave Browser Helper", physFootprint: 600_000_000),
      // Xcode + non-.app child tool spawned under Xcode -> groups via parent chain into Xcode
      .init(pid: 200, ppid: 1, startTimeUsec: 2000, uid: uid,
            executablePath: "/Applications/Xcode.app/Contents/MacOS/Xcode",
            name: "Xcode", physFootprint: 800_000_000),
      .init(pid: 201, ppid: 200, startTimeUsec: 2050, uid: uid,
            executablePath: "/usr/bin/swift-frontend",
            name: "swift-frontend", physFootprint: 700_000_000),
      // Slack
      .init(pid: 300, ppid: 1, startTimeUsec: 3000, uid: uid,
            executablePath: "/Applications/Slack.app/Contents/MacOS/Slack",
            name: "Slack", physFootprint: 400_000_000),
      // Notes (4th, should be excluded when limit=3)
      .init(pid: 400, ppid: 1, startTimeUsec: 4000, uid: uid,
            executablePath: "/System/Applications/Notes.app/Contents/MacOS/Notes",
            name: "Notes", physFootprint: 100_000_000),
    ]
    // Unreadable system process (no permission -> physFootprint == nil) -> ignored
    procs.append(.init(pid: 50, ppid: 1, startTimeUsec: 100, uid: 0, executablePath: "/usr/libexec/WindowServer", name: "WindowServer", physFootprint: nil))

    let top = SystemSampler.groupTopApps(procs, limit: 3)
    XCTAssertEqual(top.count, 3)
    XCTAssertEqual(top[0].name, "Brave Browser")
    XCTAssertEqual(top[0].memoryBytes, 2_000_000_000)
    XCTAssertEqual(top[0].appPath, "/Applications/Brave Browser.app")
    XCTAssertEqual(top[1].name, "Xcode")
    XCTAssertEqual(top[1].memoryBytes, 1_500_000_000)
    XCTAssertEqual(top[1].appPath, "/Applications/Xcode.app")
    XCTAssertEqual(top[2].name, "Slack")
    XCTAssertEqual(top[2].memoryBytes, 400_000_000)
  }

  func testTopAppsReusedPIDEndedProcessNoPermissionAndFewerThanThree() {
    let uid: UInt32 = 501
    let procs: [SystemProcessSample] = [
      // Parent pid 500 was REUSED *after* child 501 started (start 9000 > 5000): must NOT fold 501 into NewApp!
      .init(pid: 500, ppid: 1, startTimeUsec: 9000, uid: uid,
            executablePath: "/Applications/NewApp.app/Contents/MacOS/NewApp",
            name: "NewApp", physFootprint: 100_000_000),
      .init(pid: 501, ppid: 500, startTimeUsec: 5000, uid: uid,
            executablePath: "/usr/local/bin/worker",
            name: "worker", physFootprint: 300_000_000),
      // Process that ended between readings -> physFootprint nil
      .init(pid: 600, ppid: 1, startTimeUsec: 6000, uid: uid,
            executablePath: "/Applications/Gone.app/Contents/MacOS/Gone",
            name: "Gone", physFootprint: nil),
      // Root / no permission -> physFootprint nil
      .init(pid: 700, ppid: 1, startTimeUsec: 7000, uid: 0,
            executablePath: "/usr/sbin/syslogd",
            name: "syslogd", physFootprint: nil),
    ]
    let top = SystemSampler.groupTopApps(procs, limit: 3)
    // Only 2 readable groups (< 3 apps): worker stays separate from NewApp!
    XCTAssertEqual(top.count, 2)
    XCTAssertEqual(top[0].name, "worker")
    XCTAssertEqual(top[0].memoryBytes, 300_000_000)
    XCTAssertNil(top[0].appPath)
    XCTAssertEqual(top[1].name, "NewApp")
    XCTAssertEqual(top[1].memoryBytes, 100_000_000)
    XCTAssertEqual(top[1].appPath, "/Applications/NewApp.app")
  }

  /// Also those of other users: without `login` in the list, a shell would not count with its terminal.
  func testLiveProcessesAreAllThereAndThisOneIsReadable() throws {
    let samples = SystemSampler.liveProcessSamples()
    let me = try XCTUnwrap(samples.first { $0.pid == getpid() })
    XCTAssertGreaterThan(try XCTUnwrap(me.physFootprint), 0)
    XCTAssertEqual(me.uid, getuid())
    XCTAssertGreaterThan(Double(samples.count), 0.9 * Double(proc_listallpids(nil, 0) - 40))
    XCTAssertTrue(samples.allSatisfy { $0.uid == getuid() || $0.physFootprint == nil })
  }

  /// A path is kept only for the same process: not for one that is gone, has its number, or became another program.
  func testAKeptPathIsUsedOnlyForTheSameProcess() throws {
    var known: [Int32: SystemKnownProcess] = [:]
    let first = try XCTUnwrap(SystemSampler.liveProcessSamples(known: &known).first { $0.pid == getpid() })
    let path = try XCTUnwrap(first.executablePath), mine = try XCTUnwrap(known[getpid()])
    func readAgain(_ old: SystemKnownProcess) -> SystemProcessSample? {
      known[getpid()] = old
      return SystemSampler.liveProcessSamples(known: &known).first { $0.pid == getpid() }
    }
    let kept = SystemKnownProcess(startTimeUsec: mine.startTimeUsec, short: mine.short, path: "/kept", name: "kept")
    XCTAssertEqual(readAgain(kept)?.executablePath, "/kept", "a known process is not asked again")
    let reused = SystemKnownProcess(startTimeUsec: mine.startTimeUsec - 1, short: mine.short, path: "/old", name: "old")
    XCTAssertEqual(readAgain(reused)?.executablePath, path, "its number belonged to an earlier process")
    let other = SystemKnownProcess(startTimeUsec: mine.startTimeUsec, short: SIMD2(1, 1), path: "/old", name: "old")
    XCTAssertEqual(readAgain(other)?.executablePath, path, "it became another program")
    known[-7] = kept
    _ = readAgain(mine)
    XCTAssertNil(known[-7], "one that is gone is forgotten")
  }

  func testOutermostAppBundle() {
    func bundle(_ path: String?) -> [String]? { SystemSampler.outermostAppBundle(from: path).map { [$0.path, $0.name] } }
    XCTAssertEqual(bundle("/Applications/A.app/Contents/Helpers/B.app/Contents/MacOS/B"), ["/Applications/A.app", "A"])
    XCTAssertEqual(bundle("/Applications/Büro 2.app"), ["/Applications/Büro 2.app", "Büro 2"])
    for path in [nil, "", "/", "/usr/bin/login", "/x/.app/y", "/x/A.apps/y", "/x/A.app.old/y"] { XCTAssertNil(bundle(path)) }
  }

  func testTopAppsFollowParentsOfAnotherUser() {
    let top = SystemSampler.groupTopApps([
      .init(pid: 10, ppid: 1, startTimeUsec: 1, uid: 501, executablePath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
            name: "Terminal", physFootprint: 100),
      .init(pid: 11, ppid: 10, startTimeUsec: 2, uid: 0, executablePath: "/usr/bin/login", name: "login", physFootprint: nil),
      .init(pid: 12, ppid: 11, startTimeUsec: 3, uid: 501, executablePath: "/bin/zsh", name: "zsh", physFootprint: 20),
    ])
    XCTAssertEqual(top.map(\.name), ["Terminal"])
    XCTAssertEqual(top.first?.memoryBytes, 120)
  }

  /// Only APFS answers how much is free for important use. Others say 0, and then the plain free space counts.
  func testFreeSpaceOnDrivesThatAreNotAPFS() {
    XCTAssertEqual(SystemSampler.freeBytes(important: 30, plain: 20), 30)
    XCTAssertEqual(SystemSampler.freeBytes(important: 0, plain: 5_000_000_000), 5_000_000_000)
    XCTAssertEqual(SystemSampler.freeBytes(important: nil, plain: 5), 5)
    XCTAssertEqual(SystemSampler.freeBytes(important: 0, plain: 0), 0)
    XCTAssertEqual(SystemSampler.freeBytes(important: 0, plain: nil), 0)
    XCTAssertNil(SystemSampler.freeBytes(important: nil, plain: nil))
  }

  func testWebKitProcessesAreOneGroupUnlessTheyLieInAnApp() {
    let web = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"
    let top = SystemSampler.groupTopApps([
      .init(pid: 10, ppid: 1, startTimeUsec: 1, uid: 501, executablePath: "/Applications/Safari.app/Contents/MacOS/Safari", name: "Safari", physFootprint: 100),
      .init(pid: 11, ppid: 1, startTimeUsec: 2, uid: 501, executablePath: web, name: "com.apple.WebKit.WebContent", physFootprint: 80),
      .init(pid: 12, ppid: 1, startTimeUsec: 3, uid: 501, executablePath: web, name: "com.apple.WebKit.WebContent", physFootprint: 70),
      .init(pid: 13, ppid: 1, startTimeUsec: 4, uid: 501, executablePath: "/Applications/Preview Browser.app/Contents/Frameworks" + web,
            name: "com.apple.WebKit.WebContent", physFootprint: 60),
    ])
    XCTAssertEqual(top.map(\.name), ["Web pages", "Safari", "Preview Browser"])
    XCTAssertEqual(top.map(\.memoryBytes), [150, 100, 60])
    XCTAssertEqual(top.map(\.isWebPages), [true, false, false])
    XCTAssertNil(top.first?.appPath)
  }

  /// A network drive that doesn't answer would hold up every figure, so none may be asked for anything.
  func testOnlyLocalDrivesAreAsked() {
    let local = UInt32(MNT_LOCAL), hidden = UInt32(MNT_DONTBROWSE), fixed = UInt32(MNT_RDONLY)
    let mounts: [SystemMount] = [
      .init(path: "/", flags: local | fixed),
      .init(path: "/System/Volumes/Data", flags: local | hidden),
      .init(path: "/Volumes/Server", flags: 0),
      .init(path: "/Volumes/Installer", flags: local | fixed),
      .init(path: "/Volumes/Stick", flags: local),
    ]
    XCTAssertEqual(SystemSampler.drivesToRead(mounts).map(\.path), ["/", "/Volumes/Stick"])
    XCTAssertTrue(SystemSampler.isOnNetwork("/Volumes/Server/Tool.app", mounts))
    XCTAssertFalse(SystemSampler.isOnNetwork("/Volumes/Server 2/Tool.app", mounts))
    XCTAssertFalse(SystemSampler.isOnNetwork("/Volumes/Stick/Tool.app", mounts))
    XCTAssertFalse(SystemSampler.isOnNetwork("/Applications/Tool.app", mounts))
    XCTAssertTrue(SystemSampler.isOnNetwork("/Volumes/Stick/share/Tool.app", mounts + [.init(path: "/Volumes/Stick/share", flags: 0)]))
  }

  func testDiskWithoutANameSaysWhatItIs() {
    XCTAssertEqual(SystemSampler.computeDisk(name: " ", isRoot: true, availableBytes: 1, totalBytes: 2)?.name, "Start disk")
    XCTAssertEqual(SystemSampler.computeDisk(name: "", isRoot: false, availableBytes: 1, totalBytes: 2)?.name, "Disk")
  }

  /// The numbers 0 and 1 pass for Bool in Swift. A resting graphics processor still has a figure.
  func testGraphicsAtZeroAndOnePercentIsAFigure() {
    for load in [0, 1, 2] {
      let stats: NSDictionary = ["Device Utilization %": NSNumber(value: load)]
      XCTAssertEqual(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": stats]), Double(load))
    }
  }

  func testSamplerCadenceAppsEverySecondTickDiskEveryFifthAndStopsImmediately() {
    let state = OSAllocatedUnfairLock(initialState: (mem: 0, cpu: 0, gpu: 0, apps: 0, disk: 0, samples: [SystemSnapshot]()))
    let reader = SystemReader(
      readHostInfo: { SystemHostInfo(macOSVersion: "macOS 27.3", uptimeSeconds: 90_000, cpuModel: "Apple M1 Pro") },
      readMemoryCounters: {
        state.withLock { $0.mem += 1 }
        return SystemMemoryCounters(totalBytes: 16_000, pageSize: 100, internalPages: 40, purgeablePages: 0, wiredPages: 20, compressedPages: 20, swapUsedBytes: 500, swapTotalBytes: 1000)
      },
      readInitialPressure: { .normal },
      readCPUCounters: {
        let n = state.withLock { s -> UInt64 in s.cpu += 1; return UInt64(s.cpu) }
        return SystemCPUCounters(user: n * 25, system: n * 5, idle: n * 70, nice: 0)
      },
      readGraphics: {
        state.withLock { $0.gpu += 1 }
        return SystemGraphicsReading(name: "Apple M1 Pro", percent: 22.0)
      },
      readTopApps: {
        state.withLock { $0.apps += 1 }
        return [SystemTopApp(id: "a", name: "Safari", appPath: "/Applications/Safari.app", memoryBytes: 1_200_000_000)]
      },
      readDisks: {
        state.withLock { $0.disk += 1 }
        return [SystemDiskReading(name: "Macintosh HD", isRoot: true, availableBytes: 100_000, totalBytes: 500_000)]
      }
    )

    let sampler = SystemSampler(reader: reader, fastIntervalSeconds: 0.05, topAppsEvery: 2, diskEvery: 5, useMemoryPressureSource: false)
    let sixTicks = expectation(description: "six fast ticks")
    sampler.start { snapshot in
      let count = state.withLock { s -> Int in
        s.samples.append(snapshot)
        return s.samples.count
      }
      if count == 6 { sixTicks.fulfill() }
    }
    wait(for: [sixTicks], timeout: 2.0)
    sampler.stop()
    XCTAssertFalse(sampler.isRunning)

    let afterStop = state.withLock { ($0.mem, $0.cpu, $0.gpu, $0.apps, $0.disk, $0.samples) }
    XCTAssertEqual(afterStop.5.first?.cpu, .pending)
    XCTAssertEqual(afterStop.5.dropFirst().first?.cpu, .value(30.0))
    // Top apps read at ticks 0, 2, 4 (3 times across 6 ticks); disk read at ticks 0, 5 (2 times)
    XCTAssertGreaterThanOrEqual(afterStop.3, 3)
    XCTAssertLessThan(afterStop.3, afterStop.0)
    XCTAssertGreaterThanOrEqual(afterStop.4, 2)
    XCTAssertLessThan(afterStop.4, afterStop.3)

    // Verify silence after stop
    Thread.sleep(forTimeInterval: 0.15)
    let settled = state.withLock { ($0.mem, $0.cpu, $0.gpu, $0.apps, $0.disk, $0.samples.count) }
    Thread.sleep(forTimeInterval: 0.25)
    let quiet = state.withLock { ($0.mem, $0.cpu, $0.gpu, $0.apps, $0.disk, $0.samples.count) }
    XCTAssertEqual(settled.0, quiet.0)
    XCTAssertEqual(settled.1, quiet.1)
    XCTAssertEqual(settled.2, quiet.2)
    XCTAssertEqual(settled.3, quiet.3)
    XCTAssertEqual(settled.4, quiet.4)
    XCTAssertEqual(settled.5, quiet.5)
  }
}

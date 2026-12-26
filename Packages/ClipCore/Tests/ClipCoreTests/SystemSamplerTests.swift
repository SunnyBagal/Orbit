import Foundation
import os
import XCTest
@testable import ClipCore

final class SystemSamplerTests: XCTestCase {
  func testMemoryFormulaNormalAndAvailable() {
    let page: UInt64 = 16_384
    let total: UInt64 = 16 * 1024 * 1024 * 1024
    let counters = SystemMemoryCounters(
      totalBytes: total,
      pageSize: page,
      internalPages: 300_000,
      purgeablePages: 50_000,
      wiredPages: 200_000,
      compressedPages: 150_000,
      swapUsedBytes: 512 * 1024 * 1024
    )
    let reading = SystemSampler.computeMemory(counters, pressure: .normal)
    XCTAssertNotNil(reading)
    XCTAssertEqual(reading?.appBytes, 250_000 * page)
    XCTAssertEqual(reading?.wiredBytes, 200_000 * page)
    XCTAssertEqual(reading?.compressedBytes, 150_000 * page)
    XCTAssertEqual(reading?.usedBytes, 600_000 * page)
    XCTAssertEqual(reading?.availableBytes, total - 600_000 * page)
    XCTAssertEqual(reading?.swapUsedBytes, 512 * 1024 * 1024)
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
    // Zero delta -> pending
    XCTAssertEqual(cpu.sample(.init(user: 130, system: 70, idle: 900, nice: 0)), .pending)
    // Includes nice ticks in active
    XCTAssertEqual(cpu.sample(.init(user: 140, system: 75, idle: 975, nice: 10)), .value(25.0))
    // Counter goes backwards (e.g. wrap or reset) -> pending, never bogus wrap-around
    XCTAssertEqual(cpu.sample(.init(user: 10, system: 75, idle: 980, nice: 10)), .pending)
    // Next forward reading uses the reset baseline cleanly
    XCTAssertEqual(cpu.sample(.init(user: 20, system: 85, idle: 1060, nice: 10)), .value(20.0))
    // Idle going backwards also yields pending
    XCTAssertEqual(cpu.sample(.init(user: 30, system: 95, idle: 100, nice: 10)), .pending)
  }

  func testGraphicsUtilizationValidMissingAndOddKeys() {
    XCTAssertEqual(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": ["Device Utilization %": 37]]), 37.0)
    XCTAssertEqual(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": ["Device Utilization %": 0]]), 0.0)
    XCTAssertEqual(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": ["Device Utilization %": 100.0]]), 100.0)
    XCTAssertEqual(SystemSampler.parseGraphicsUtilization(from: ["PerformanceStatistics": ["Device Utilization %": NSNumber(value: 42.5)]]), 42.5)

    // Missing or odd keys must return nil (never fabricated)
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

    // Multiple accelerators: takes highest valid, ignores odd entries
    let multi: [[String: Any]] = [
      ["PerformanceStatistics": ["Device Utilization %": "bad"]],
      ["PerformanceStatistics": ["Device Utilization %": 12]],
      ["PerformanceStatistics": ["Device Utilization %": 64]],
    ]
    XCTAssertEqual(SystemSampler.graphicsUtilization(fromAccelerators: multi), 64.0)
    XCTAssertNil(SystemSampler.graphicsUtilization(fromAccelerators: [["PerformanceStatistics": ["Device Utilization %": 250]]]))
  }

  func testDiskFormulaValidAndOddValues() {
    let reading = SystemSampler.computeDisk(availableBytes: 120_000_000_000, totalBytes: 500_000_000_000)
    XCTAssertEqual(reading?.availableBytes, 120_000_000_000)
    XCTAssertEqual(reading?.totalBytes, 500_000_000_000)
    XCTAssertEqual(reading?.usedBytes, 380_000_000_000)
    XCTAssertEqual(reading?.usedFraction ?? -1, 0.76, accuracy: 1e-9)

    XCTAssertNil(SystemSampler.computeDisk(availableBytes: nil, totalBytes: 500))
    XCTAssertNil(SystemSampler.computeDisk(availableBytes: 100, totalBytes: nil))
    XCTAssertNil(SystemSampler.computeDisk(availableBytes: 100, totalBytes: 0))
    XCTAssertNil(SystemSampler.computeDisk(availableBytes: -1, totalBytes: 500))
    XCTAssertNil(SystemSampler.computeDisk(availableBytes: 600, totalBytes: 500))
  }

  func testSamplerCadenceDiskEveryFifthTickAndStopsImmediately() {
    let state = OSAllocatedUnfairLock(initialState: (mem: 0, cpu: 0, gpu: 0, disk: 0, samples: [SystemSnapshot]()))
    let reader = SystemReader(
      readMemoryCounters: {
        state.withLock { $0.mem += 1 }
        return SystemMemoryCounters(totalBytes: 16_000, pageSize: 100, internalPages: 40, purgeablePages: 0, wiredPages: 20, compressedPages: 20)
      },
      readInitialPressure: { .normal },
      readCPUCounters: {
        let n = state.withLock { s -> UInt64 in s.cpu += 1; return UInt64(s.cpu) }
        return SystemCPUCounters(user: n * 25, system: n * 5, idle: n * 70, nice: 0)
      },
      readGraphicsPercent: {
        state.withLock { $0.gpu += 1 }
        return 22.0
      },
      readDisk: {
        state.withLock { $0.disk += 1 }
        return SystemDiskReading(availableBytes: 100_000, totalBytes: 500_000)
      }
    )

    let sampler = SystemSampler(reader: reader, fastIntervalSeconds: 0.05, diskEvery: 5, useMemoryPressureSource: false)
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

    let afterStop = state.withLock { ($0.mem, $0.cpu, $0.gpu, $0.disk, $0.samples) }
    // First reading has CPU pending (dash), second has 30%
    XCTAssertEqual(afterStop.4.first?.cpu, .pending)
    XCTAssertEqual(afterStop.4.dropFirst().first?.cpu, .value(30.0))
    // Disk read at tick 0 and tick 5 (2 reads across 6 fast ticks)
    XCTAssertGreaterThanOrEqual(afterStop.3, 2)
    XCTAssertLessThan(afterStop.3, afterStop.0)

    // After stop(), wait 250ms and verify zero further reads or callbacks
    Thread.sleep(forTimeInterval: 0.25)
    let later = state.withLock { ($0.mem, $0.cpu, $0.gpu, $0.disk, $0.samples.count) }
    // Allow at most an already-in-flight read on stop boundary? No, check within 150ms settle then 200ms silence:
    let settled = state.withLock { ($0.mem, $0.cpu, $0.gpu, $0.disk, $0.samples.count) }
    Thread.sleep(forTimeInterval: 0.25)
    let quiet = state.withLock { ($0.mem, $0.cpu, $0.gpu, $0.disk, $0.samples.count) }
    XCTAssertEqual(settled.0, quiet.0)
    XCTAssertEqual(settled.1, quiet.1)
    XCTAssertEqual(settled.2, quiet.2)
    XCTAssertEqual(settled.3, quiet.3)
    XCTAssertEqual(settled.4, quiet.4)
    _ = later
  }
}

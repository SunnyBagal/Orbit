import Darwin
import Foundation
import IOKit
import os

public enum SystemMemoryPressure: String, Sendable, Equatable {
  case normal = "Normal"
  case warning = "Warning"
  case critical = "Critical"
  case unknown = "Unknown"

  /// Accepts only the public DispatchSource pressure constants (1, 2, 4).
  public static func fromSysctlLevel(_ raw: Int32?) -> SystemMemoryPressure {
    switch raw {
    case 1: .normal
    case 2: .warning
    case 4: .critical
    default: .unknown
    }
  }
}

public struct SystemMemoryCounters: Sendable, Equatable {
  public let totalBytes: UInt64
  public let pageSize: UInt64
  public let internalPages: UInt64
  public let purgeablePages: UInt64
  public let wiredPages: UInt64
  public let compressedPages: UInt64
  public let swapUsedBytes: UInt64?

  public init(totalBytes: UInt64, pageSize: UInt64, internalPages: UInt64, purgeablePages: UInt64,
              wiredPages: UInt64, compressedPages: UInt64, swapUsedBytes: UInt64? = nil) {
    self.totalBytes = totalBytes
    self.pageSize = pageSize
    self.internalPages = internalPages
    self.purgeablePages = purgeablePages
    self.wiredPages = wiredPages
    self.compressedPages = compressedPages
    self.swapUsedBytes = swapUsedBytes
  }
}

public struct SystemMemoryReading: Sendable, Equatable {
  public let totalBytes: UInt64
  public let appBytes: UInt64
  public let wiredBytes: UInt64
  public let compressedBytes: UInt64
  public let usedBytes: UInt64
  public let availableBytes: UInt64
  public let swapUsedBytes: UInt64?
  public let pressure: SystemMemoryPressure

  public init(totalBytes: UInt64, appBytes: UInt64, wiredBytes: UInt64, compressedBytes: UInt64,
              usedBytes: UInt64, availableBytes: UInt64, swapUsedBytes: UInt64?, pressure: SystemMemoryPressure) {
    self.totalBytes = totalBytes
    self.appBytes = appBytes
    self.wiredBytes = wiredBytes
    self.compressedBytes = compressedBytes
    self.usedBytes = usedBytes
    self.availableBytes = availableBytes
    self.swapUsedBytes = swapUsedBytes
    self.pressure = pressure
  }

  public var usedFraction: Double {
    guard totalBytes > 0 else { return 0 }
    return min(1, max(0, Double(usedBytes) / Double(totalBytes)))
  }
}

public struct SystemCPUCounters: Sendable, Equatable {
  public let user: UInt64
  public let system: UInt64
  public let idle: UInt64
  public let nice: UInt64

  public init(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64) {
    self.user = user
    self.system = system
    self.idle = idle
    self.nice = nice
  }
}

public enum SystemRate: Sendable, Equatable {
  /// First reading, or a counter moved backwards: the UI shows a dash.
  case pending
  /// Percentage in 0...100.
  case value(Double)
}

public struct SystemCPUState: Sendable, Equatable {
  private var previous: SystemCPUCounters?

  public init() {}

  public mutating func reset() { previous = nil }

  /// Whole-Mac CPU percentage (0–100) between two samples. Returns `.pending` on the first sample,
  /// on zero elapsed ticks, or when any counter goes backwards.
  public mutating func sample(_ current: SystemCPUCounters) -> SystemRate {
    guard let prev = previous else {
      previous = current
      return .pending
    }
    previous = current
    guard current.user >= prev.user, current.system >= prev.system,
          current.idle >= prev.idle, current.nice >= prev.nice else {
      return .pending
    }
    let du = current.user - prev.user
    let ds = current.system - prev.system
    let di = current.idle - prev.idle
    let dn = current.nice - prev.nice
    let (uPlusS, o1) = du.addingReportingOverflow(ds)
    let (active, o2) = uPlusS.addingReportingOverflow(dn)
    let (total, o3) = active.addingReportingOverflow(di)
    guard !o1, !o2, !o3, total > 0 else { return .pending }
    let percent = min(100, max(0, (Double(active) / Double(total)) * 100.0))
    return .value(percent)
  }
}

public struct SystemDiskReading: Sendable, Equatable {
  public let availableBytes: UInt64
  public let totalBytes: UInt64

  public init(availableBytes: UInt64, totalBytes: UInt64) {
    self.availableBytes = availableBytes
    self.totalBytes = totalBytes
  }

  public var usedBytes: UInt64 { totalBytes >= availableBytes ? totalBytes - availableBytes : 0 }

  public var usedFraction: Double {
    guard totalBytes > 0 else { return 0 }
    return min(1, max(0, Double(usedBytes) / Double(totalBytes)))
  }
}

public struct SystemSnapshot: Sendable, Equatable {
  public let memory: SystemMemoryReading?
  public let cpu: SystemRate?
  public let graphicsPercent: Double?
  public let disk: SystemDiskReading?

  public init(memory: SystemMemoryReading?, cpu: SystemRate?, graphicsPercent: Double?, disk: SystemDiskReading?) {
    self.memory = memory
    self.cpu = cpu
    self.graphicsPercent = graphicsPercent
    self.disk = disk
  }
}

public struct SystemReader: Sendable {
  public var readMemoryCounters: @Sendable () -> SystemMemoryCounters?
  public var readInitialPressure: @Sendable () -> SystemMemoryPressure
  public var readCPUCounters: @Sendable () -> SystemCPUCounters?
  public var readGraphicsPercent: @Sendable () -> Double?
  public var readDisk: @Sendable () -> SystemDiskReading?

  public init(
    readMemoryCounters: @escaping @Sendable () -> SystemMemoryCounters?,
    readInitialPressure: @escaping @Sendable () -> SystemMemoryPressure,
    readCPUCounters: @escaping @Sendable () -> SystemCPUCounters?,
    readGraphicsPercent: @escaping @Sendable () -> Double?,
    readDisk: @escaping @Sendable () -> SystemDiskReading?
  ) {
    self.readMemoryCounters = readMemoryCounters
    self.readInitialPressure = readInitialPressure
    self.readCPUCounters = readCPUCounters
    self.readGraphicsPercent = readGraphicsPercent
    self.readDisk = readDisk
  }

  public static let live = SystemReader(
    readMemoryCounters: SystemSampler.liveMemoryCounters,
    readInitialPressure: SystemSampler.liveInitialPressure,
    readCPUCounters: SystemSampler.liveCPUCounters,
    readGraphicsPercent: SystemSampler.liveGraphicsPercent,
    readDisk: SystemSampler.liveDisk
  )
}

/// Samples memory, processor, graphics and disk off the main thread while started.
/// Stops synchronously via a generation lock so nothing runs or stays behind when closed.
public final class SystemSampler: @unchecked Sendable {
  private let reader: SystemReader
  private let fastIntervalSeconds: Double
  private let diskEvery: Int
  private let useMemoryPressureSource: Bool
  private let queue = DispatchQueue(label: "com.sunnybagal.orbit.system-sampler", qos: .utility)

  private struct Gate {
    var generation: UInt64 = 0
    var running = false
  }
  private let gate = OSAllocatedUnfairLock(initialState: Gate())

  // Only touched on `queue`.
  private var timer: DispatchSourceTimer?
  private var pressureSource: DispatchSourceMemoryPressure?
  private var cpuState = SystemCPUState()
  private var currentPressure: SystemMemoryPressure?
  private var cachedDisk: SystemDiskReading?
  private var tickCount = 0
  private var onSample: (@Sendable (SystemSnapshot) -> Void)?

  public init(
    reader: SystemReader = .live,
    fastIntervalSeconds: Double = 2.0,
    diskEvery: Int = 5,
    useMemoryPressureSource: Bool = true
  ) {
    self.reader = reader
    self.fastIntervalSeconds = max(0.05, fastIntervalSeconds)
    self.diskEvery = max(1, diskEvery)
    self.useMemoryPressureSource = useMemoryPressureSource
  }

  deinit {
    stop()
  }

  public var isRunning: Bool { gate.withLock { $0.running } }

  public func start(onSample: @escaping @Sendable (SystemSnapshot) -> Void) {
    let gen = gate.withLock { state -> UInt64 in
      state.generation &+= 1
      state.running = true
      return state.generation
    }
    queue.async { [weak self] in
      guard let self, self.isCurrent(gen) else { return }
      self.teardownOnQueue()
      self.onSample = onSample
      self.cpuState.reset()
      self.currentPressure = nil
      self.cachedDisk = nil
      self.tickCount = 0

      if self.useMemoryPressureSource {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: self.queue)
        source.setEventHandler { [weak self, weak source] in
          guard let self, let source, self.isCurrent(gen) else { return }
          let mask = source.data
          if mask.contains(.critical) {
            self.currentPressure = .critical
          } else if mask.contains(.warning) {
            self.currentPressure = .warning
          } else if mask.contains(.normal) {
            self.currentPressure = .normal
          }
          self.sampleOnQueue(generation: gen, refreshDisk: false)
        }
        self.pressureSource = source
        source.resume()
      }

      let timer = DispatchSource.makeTimerSource(queue: self.queue)
      let intervalNs = Int(self.fastIntervalSeconds * 1_000_000_000)
      let leewayNs = min(200_000_000, max(10_000_000, intervalNs / 10))
      timer.schedule(deadline: .now(), repeating: .nanoseconds(intervalNs), leeway: .nanoseconds(leewayNs))
      timer.setEventHandler { [weak self] in
        guard let self, self.isCurrent(gen) else { return }
        let refreshDisk = (self.tickCount % self.diskEvery) == 0
        self.tickCount += 1
        self.sampleOnQueue(generation: gen, refreshDisk: refreshDisk)
      }
      self.timer = timer
      timer.resume()
    }
  }

  public func stop() {
    gate.withLock { state in
      state.generation &+= 1
      state.running = false
    }
    queue.async { [weak self] in
      self?.teardownOnQueue()
    }
  }

  private func isCurrent(_ generation: UInt64) -> Bool {
    gate.withLock { $0.running && $0.generation == generation }
  }

  private func teardownOnQueue() {
    timer?.cancel()
    timer = nil
    pressureSource?.cancel()
    pressureSource = nil
    cpuState.reset()
    currentPressure = nil
    cachedDisk = nil
    tickCount = 0
    onSample = nil
  }

  private func sampleOnQueue(generation: UInt64, refreshDisk: Bool) {
    guard isCurrent(generation) else { return }
    let pressure: SystemMemoryPressure
    if let existing = currentPressure {
      pressure = existing
    } else {
      let initial = reader.readInitialPressure()
      currentPressure = initial
      pressure = initial
    }
    guard isCurrent(generation) else { return }
    let memory = reader.readMemoryCounters().flatMap { Self.computeMemory($0, pressure: pressure) }
    guard isCurrent(generation) else { return }
    let cpu = reader.readCPUCounters().map { cpuState.sample($0) }
    guard isCurrent(generation) else { return }
    let graphics = reader.readGraphicsPercent()
    guard isCurrent(generation) else { return }
    if refreshDisk {
      cachedDisk = reader.readDisk()
    }
    guard isCurrent(generation), let callback = onSample else { return }
    callback(SystemSnapshot(memory: memory, cpu: cpu, graphicsPercent: graphics, disk: cachedDisk))
  }

  // MARK: - Pure formulas

  public static func computeMemory(_ counters: SystemMemoryCounters, pressure: SystemMemoryPressure) -> SystemMemoryReading? {
    guard counters.totalBytes > 0, counters.pageSize > 0 else { return nil }
    let appPages = counters.internalPages >= counters.purgeablePages
      ? counters.internalPages - counters.purgeablePages
      : 0
    let (appBytes, o1) = appPages.multipliedReportingOverflow(by: counters.pageSize)
    let (wiredBytes, o2) = counters.wiredPages.multipliedReportingOverflow(by: counters.pageSize)
    let (compressedBytes, o3) = counters.compressedPages.multipliedReportingOverflow(by: counters.pageSize)
    guard !o1, !o2, !o3 else { return nil }
    let (appPlusWired, o4) = appBytes.addingReportingOverflow(wiredBytes)
    let (usedBytes, o5) = appPlusWired.addingReportingOverflow(compressedBytes)
    guard !o4, !o5 else { return nil }
    let availableBytes = counters.totalBytes > usedBytes ? counters.totalBytes - usedBytes : 0
    return SystemMemoryReading(
      totalBytes: counters.totalBytes,
      appBytes: appBytes,
      wiredBytes: wiredBytes,
      compressedBytes: compressedBytes,
      usedBytes: usedBytes,
      availableBytes: availableBytes,
      swapUsedBytes: counters.swapUsedBytes,
      pressure: pressure
    )
  }

  public static func computeDisk(availableBytes: Int64?, totalBytes: Int64?) -> SystemDiskReading? {
    guard let availableBytes, let totalBytes, totalBytes > 0, availableBytes >= 0, availableBytes <= totalBytes else {
      return nil
    }
    return SystemDiskReading(availableBytes: UInt64(availableBytes), totalBytes: UInt64(totalBytes))
  }

  /// "Device Utilization %" in IOAccelerator PerformanceStatistics is no public promise; hide the row when missing or odd.
  public static func parseGraphicsUtilization(from properties: [String: Any]?) -> Double? {
    guard let stats = properties?["PerformanceStatistics"] as? [String: Any] else { return nil }
    return parsePerformanceStatistics(stats)
  }

  public static func parsePerformanceStatistics(_ stats: [String: Any]?) -> Double? {
    guard let raw = stats?["Device Utilization %"] else { return nil }
    if raw is Bool { return nil }
    let value: Double
    if let number = raw as? NSNumber {
      if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
      value = number.doubleValue
    } else if let n = raw as? Int {
      value = Double(n)
    } else if let n = raw as? Int64 {
      value = Double(n)
    } else if let n = raw as? UInt64 {
      value = Double(n)
    } else if let n = raw as? Double {
      value = n
    } else if let n = raw as? Float {
      value = Double(n)
    } else {
      return nil
    }
    guard value.isFinite, value >= 0, value <= 100 else { return nil }
    return value
  }

  public static func graphicsUtilization(fromAccelerators entries: [[String: Any]]) -> Double? {
    var best: Double?
    for entry in entries {
      if let value = parseGraphicsUtilization(from: entry) {
        best = best.map { max($0, value) } ?? value
      }
    }
    return best
  }

  // MARK: - Live macOS readers

  public static func liveMemoryCounters() -> SystemMemoryCounters? {
    var totalBytes: UInt64 = 0
    var totalSize = MemoryLayout<UInt64>.size
    guard sysctlbyname("hw.memsize", &totalBytes, &totalSize, nil, 0) == 0, totalBytes > 0 else {
      return nil
    }
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }

    var pageSize: vm_size_t = 0
    guard host_page_size(host, &pageSize) == KERN_SUCCESS, pageSize > 0 else { return nil }

    var stats = vm_statistics64_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
    let kr = withUnsafeMutablePointer(to: &stats) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics64(host, HOST_VM_INFO64, $0, &count)
      }
    }
    guard kr == KERN_SUCCESS else { return nil }

    var swap = xsw_usage()
    var swapSize = MemoryLayout<xsw_usage>.size
    let swapUsed: UInt64? = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 ? swap.xsu_used : nil

    return SystemMemoryCounters(
      totalBytes: totalBytes,
      pageSize: UInt64(pageSize),
      internalPages: UInt64(stats.internal_page_count),
      purgeablePages: UInt64(stats.purgeable_count),
      wiredPages: UInt64(stats.wire_count),
      compressedPages: UInt64(stats.compressor_page_count),
      swapUsedBytes: swapUsed
    )
  }

  public static func liveInitialPressure() -> SystemMemoryPressure {
    var level: Int32 = 0
    var size = MemoryLayout<Int32>.size
    guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else {
      return .unknown
    }
    return SystemMemoryPressure.fromSysctlLevel(level)
  }

  public static func liveCPUCounters() -> SystemCPUCounters? {
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }

    var info = host_cpu_load_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
    let kr = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
      }
    }
    guard kr == KERN_SUCCESS else { return nil }
    return withUnsafePointer(to: &info.cpu_ticks) { tuplePointer in
      tuplePointer.withMemoryRebound(to: natural_t.self, capacity: Int(CPU_STATE_MAX)) { ticks in
        SystemCPUCounters(
          user: UInt64(ticks[Int(CPU_STATE_USER)]),
          system: UInt64(ticks[Int(CPU_STATE_SYSTEM)]),
          idle: UInt64(ticks[Int(CPU_STATE_IDLE)]),
          nice: UInt64(ticks[Int(CPU_STATE_NICE)])
        )
      }
    }
  }

  public static func liveGraphicsPercent() -> Double? {
    // "Device Utilization %" in IOAccelerator PerformanceStatistics is no public promise; hide when missing or odd.
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
      return nil
    }
    defer { IOObjectRelease(iterator) }
    var best: Double?
    while true {
      let service = IOIteratorNext(iterator)
      guard service != 0 else { break }
      defer { IOObjectRelease(service) }
      var unmanaged: Unmanaged<CFMutableDictionary>?
      guard IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
            let dict = unmanaged?.takeRetainedValue() as? [String: Any] else {
        continue
      }
      if let value = parseGraphicsUtilization(from: dict) {
        best = best.map { max($0, value) } ?? value
      }
    }
    return best
  }

  public static func liveDisk() -> SystemDiskReading? {
    let url = URL(fileURLWithPath: "/")
    guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]) else {
      return nil
    }
    return computeDisk(
      availableBytes: values.volumeAvailableCapacityForImportantUsage,
      totalBytes: values.volumeTotalCapacity.map(Int64.init)
    )
  }
}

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

public struct SystemHostInfo: Sendable, Equatable {
  public let macOSVersion: String
  public let uptimeSeconds: TimeInterval?
  public let cpuModel: String?

  public init(macOSVersion: String, uptimeSeconds: TimeInterval?, cpuModel: String?) {
    self.macOSVersion = macOSVersion
    self.uptimeSeconds = uptimeSeconds
    self.cpuModel = cpuModel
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
  public let swapTotalBytes: UInt64?

  public init(totalBytes: UInt64, pageSize: UInt64, internalPages: UInt64, purgeablePages: UInt64,
              wiredPages: UInt64, compressedPages: UInt64, swapUsedBytes: UInt64? = nil, swapTotalBytes: UInt64? = nil) {
    self.totalBytes = totalBytes
    self.pageSize = pageSize
    self.internalPages = internalPages
    self.purgeablePages = purgeablePages
    self.wiredPages = wiredPages
    self.compressedPages = compressedPages
    self.swapUsedBytes = swapUsedBytes
    self.swapTotalBytes = swapTotalBytes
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
  public let swapTotalBytes: UInt64?
  public let pressure: SystemMemoryPressure

  public init(totalBytes: UInt64, appBytes: UInt64, wiredBytes: UInt64, compressedBytes: UInt64,
              usedBytes: UInt64, availableBytes: UInt64, swapUsedBytes: UInt64?, swapTotalBytes: UInt64? = nil,
              pressure: SystemMemoryPressure) {
    self.totalBytes = totalBytes
    self.appBytes = appBytes
    self.wiredBytes = wiredBytes
    self.compressedBytes = compressedBytes
    self.usedBytes = usedBytes
    self.availableBytes = availableBytes
    self.swapUsedBytes = swapUsedBytes
    self.swapTotalBytes = swapTotalBytes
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

public struct SystemGraphicsReading: Sendable, Equatable {
  public let name: String?
  public let percent: Double

  public init(name: String?, percent: Double) {
    self.name = name
    self.percent = percent
  }
}

public struct SystemProcessSample: Sendable, Equatable {
  public let pid: Int32
  public let ppid: Int32
  public let startTimeUsec: UInt64
  public let uid: UInt32
  public let executablePath: String?
  public let name: String
  public let physFootprint: UInt64?

  public init(pid: Int32, ppid: Int32, startTimeUsec: UInt64, uid: UInt32,
              executablePath: String?, name: String, physFootprint: UInt64?) {
    self.pid = pid
    self.ppid = ppid
    self.startTimeUsec = startTimeUsec
    self.uid = uid
    self.executablePath = executablePath
    self.name = name
    self.physFootprint = physFootprint
  }
}

public struct SystemTopApp: Sendable, Equatable {
  /// The tabs of Safari and of every other app that shows pages with WebKit: macOS doesn't tell whose they are.
  static let webPagesID = "web-pages"
  public var isWebPages: Bool { id == Self.webPagesID }

  public let id: String
  public let name: String
  public let appPath: String?
  public let memoryBytes: UInt64

  public init(id: String, name: String, appPath: String?, memoryBytes: UInt64) {
    self.id = id
    self.name = name
    self.appPath = appPath
    self.memoryBytes = memoryBytes
  }
}

/// A mounted drive as the kernel lists it, without asking the drive itself.
struct SystemMount: Sendable, Equatable {
  let path: String
  let flags: UInt32

  func has(_ flag: Int32) -> Bool { flags & UInt32(bitPattern: flag) != 0 }
}

public struct SystemVolumeInfo: Sendable, Equatable {
  public let name: String
  public let isRoot: Bool
  public let availableBytes: Int64?
  public let totalBytes: Int64?

  public init(name: String, isRoot: Bool, availableBytes: Int64?, totalBytes: Int64?) {
    self.name = name
    self.isRoot = isRoot
    self.availableBytes = availableBytes
    self.totalBytes = totalBytes
  }
}

public struct SystemDiskReading: Sendable, Equatable {
  public let name: String
  public let isRoot: Bool
  public let availableBytes: UInt64
  public let totalBytes: UInt64

  public init(name: String, isRoot: Bool, availableBytes: UInt64, totalBytes: UInt64) {
    self.name = name
    self.isRoot = isRoot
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
  public let host: SystemHostInfo?
  public let memory: SystemMemoryReading?
  public let cpu: SystemRate?
  public let graphics: SystemGraphicsReading?
  public let topApps: [SystemTopApp]
  public let disks: [SystemDiskReading]

  public init(
    host: SystemHostInfo? = nil,
    memory: SystemMemoryReading?,
    cpu: SystemRate?,
    graphics: SystemGraphicsReading?,
    topApps: [SystemTopApp] = [],
    disks: [SystemDiskReading] = []
  ) {
    self.host = host
    self.memory = memory
    self.cpu = cpu
    self.graphics = graphics
    self.topApps = topApps
    self.disks = disks
  }
}

public struct SystemReader: Sendable {
  public var readHostInfo: @Sendable () -> SystemHostInfo?
  public var readMemoryCounters: @Sendable () -> SystemMemoryCounters?
  public var readInitialPressure: @Sendable () -> SystemMemoryPressure
  public var readCPUCounters: @Sendable () -> SystemCPUCounters?
  public var readGraphics: @Sendable () -> SystemGraphicsReading?
  public var readTopApps: @Sendable () -> [SystemTopApp]
  public var readDisks: @Sendable () -> [SystemDiskReading]

  public init(
    readHostInfo: @escaping @Sendable () -> SystemHostInfo? = { nil },
    readMemoryCounters: @escaping @Sendable () -> SystemMemoryCounters?,
    readInitialPressure: @escaping @Sendable () -> SystemMemoryPressure,
    readCPUCounters: @escaping @Sendable () -> SystemCPUCounters?,
    readGraphics: @escaping @Sendable () -> SystemGraphicsReading?,
    readTopApps: @escaping @Sendable () -> [SystemTopApp] = { [] },
    readDisks: @escaping @Sendable () -> [SystemDiskReading]
  ) {
    self.readHostInfo = readHostInfo
    self.readMemoryCounters = readMemoryCounters
    self.readInitialPressure = readInitialPressure
    self.readCPUCounters = readCPUCounters
    self.readGraphics = readGraphics
    self.readTopApps = readTopApps
    self.readDisks = readDisks
  }

  /// New for each sampler: what it keeps between two readings goes with that sampler when the page closes.
  public static var live: SystemReader {
    let graphics = SystemGraphicsReader(), processes = SystemProcessReader()
    let chip = SystemSampler.liveChipName()
    return SystemReader(
      readHostInfo: { SystemSampler.liveHostInfo(cpuModel: chip) },
      readMemoryCounters: SystemSampler.liveMemoryCounters,
      readInitialPressure: SystemSampler.liveInitialPressure,
      readCPUCounters: SystemSampler.liveCPUCounters,
      readGraphics: { graphics.read() },
      readTopApps: { SystemSampler.liveTopApps(processes.read()) },
      readDisks: SystemSampler.liveDisks
    )
  }
}

/// What stays the same about a process while it runs. Only in memory, never logged.
struct SystemKnownProcess {
  let startTimeUsec: UInt64
  /// The kernel's short name: it changes when a process becomes another program under the same number.
  let short: SIMD2<UInt64>
  let path: String?
  let name: String
}

/// Only used on one sampler's queue.
private final class SystemProcessReader: @unchecked Sendable {
  private var known: [Int32: SystemKnownProcess] = [:]

  func read() -> [SystemProcessSample] { SystemSampler.liveProcessSamples(known: &known) }
}

/// Finds the graphics processors once and then asks each only for its load, not for its hundreds of properties.
/// "Device Utilization %" is no public promise: without it there is no reading, and it looks for them again.
/// Only used on one sampler's queue.
private final class SystemGraphicsReader: @unchecked Sendable {
  private var found: [(service: io_object_t, name: Any?)] = []

  deinit { forget() }

  func read() -> SystemGraphicsReading? {
    if let reading = readFound() { return reading }
    find()
    return readFound()
  }

  private func readFound() -> SystemGraphicsReading? {
    SystemSampler.graphicsReading(fromAccelerators: found.compactMap { service, name in
      guard let all = Self.property("PerformanceStatistics", of: service) as? NSDictionary,
            let load = all["Device Utilization %"] else { return nil }
      var entry: [String: Any] = ["PerformanceStatistics": ["Device Utilization %": load]]
      entry["model"] = name
      return entry
    })
  }

  private func find() {
    forget()
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return }
    defer { IOObjectRelease(iterator) }
    while case let service = IOIteratorNext(iterator), service != 0 {
      found.append((service, Self.property("model", of: service)))
    }
  }

  private func forget() {
    found.forEach { IOObjectRelease($0.service) }
    found = []
  }

  private static func property(_ key: String, of service: io_object_t) -> Any? {
    IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
  }
}

/// Samples memory, processor, graphics, top apps and disks off the main thread while started.
/// Stops synchronously via a generation lock so nothing runs or stays behind when closed.
public final class SystemSampler: @unchecked Sendable {
  private let reader: SystemReader
  private let fastIntervalSeconds: Double
  private let topAppsEvery: Int
  private let diskEvery: Int
  private let useMemoryPressureSource: Bool
  /// Empties its autorelease pool after each reading, not when macOS gets round to it.
  private let queue = DispatchQueue(label: "com.sunnybagal.orbit.system-sampler", qos: .utility, autoreleaseFrequency: .workItem)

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
  private var cachedTopApps: [SystemTopApp] = []
  private var cachedDisks: [SystemDiskReading] = []
  private var tickCount = 0
  private var onSample: (@Sendable (SystemSnapshot) -> Void)?

  public init(
    reader: SystemReader = .live,
    fastIntervalSeconds: Double = 2.0,
    topAppsEvery: Int = 2,
    diskEvery: Int = 15,
    useMemoryPressureSource: Bool = true
  ) {
    self.reader = reader
    self.fastIntervalSeconds = max(0.05, fastIntervalSeconds)
    self.topAppsEvery = max(1, topAppsEvery)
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
      self.cachedTopApps = []
      self.cachedDisks = []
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
          // The next reading carries the word. One at once would measure the processor over a few milliseconds.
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
        let refreshApps = (self.tickCount % self.topAppsEvery) == 0
        let refreshDisks = (self.tickCount % self.diskEvery) == 0
        self.tickCount += 1
        self.sampleOnQueue(generation: gen, refreshApps: refreshApps, refreshDisks: refreshDisks)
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
    cachedTopApps = []
    cachedDisks = []
    tickCount = 0
    onSample = nil
  }

  private func sampleOnQueue(generation: UInt64, refreshApps: Bool, refreshDisks: Bool) {
    guard isCurrent(generation) else { return }
    let host = reader.readHostInfo()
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
    let graphics = reader.readGraphics()
    guard isCurrent(generation) else { return }
    if refreshApps {
      cachedTopApps = reader.readTopApps()
    }
    guard isCurrent(generation) else { return }
    if refreshDisks {
      cachedDisks = reader.readDisks()
    }
    guard isCurrent(generation), let callback = onSample else { return }
    callback(SystemSnapshot(
      host: host,
      memory: memory,
      cpu: cpu,
      graphics: graphics,
      topApps: cachedTopApps,
      disks: cachedDisks
    ))
  }

  // MARK: - Pure formulas

  public static func formatUptime(_ seconds: TimeInterval?) -> String? {
    guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
    let totalMinutes = Int(seconds / 60)
    let days = totalMinutes / (60 * 24)
    let hours = (totalMinutes / 60) % 24
    let minutes = totalMinutes % 60
    if days > 0 { return "up \(days)d \(hours)h" }
    if hours > 0 { return "up \(hours)h \(minutes)m" }
    return "up \(minutes)m"
  }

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
      swapTotalBytes: counters.swapTotalBytes,
      pressure: pressure
    )
  }

  /// What is free for important use is only answered on APFS: other drives say 0. Then the plain free space counts.
  static func freeBytes(important: Int64?, plain: Int64?) -> Int64? {
    if let important, important > 0 { return important }
    return plain ?? important
  }

  public static func computeDisk(name: String, isRoot: Bool,
                                 availableBytes: Int64?, totalBytes: Int64?) -> SystemDiskReading? {
    guard let availableBytes, let totalBytes, totalBytes > 0, availableBytes >= 0, availableBytes <= totalBytes else {
      return nil
    }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return SystemDiskReading(
      name: trimmed.isEmpty ? (isRoot ? "Start disk" : "Disk") : trimmed,
      isRoot: isRoot,
      availableBytes: UInt64(availableBytes),
      totalBytes: UInt64(totalBytes)
    )
  }

  /// The start volume, and the writable local drives a person sees in Finder. Mounted installers, which are
  /// read-only, and network drives stay out: one that doesn't answer would hold up the whole page.
  static func drivesToRead(_ mounts: [SystemMount]) -> [SystemMount] {
    mounts.filter { $0.path == "/" || ($0.has(MNT_LOCAL) && !$0.has(MNT_DONTBROWSE) && !$0.has(MNT_RDONLY)) }
  }

  /// Whether the innermost mount that holds the path isn't on this Mac.
  static func isOnNetwork(_ path: String, _ mounts: [SystemMount]) -> Bool {
    let holding = mounts.filter { $0.path == "/" || path == $0.path || path.hasPrefix($0.path + "/") }
    return holding.max { $0.path.utf8.count < $1.path.utf8.count }.map { !$0.has(MNT_LOCAL) } ?? false
  }

  /// The start volume first, then the others by name.
  public static func computeDisks(_ volumes: [SystemVolumeInfo]) -> [SystemDiskReading] {
    var root: SystemDiskReading?
    var others: [SystemDiskReading] = []
    for vol in volumes {
      guard let reading = computeDisk(
        name: vol.name,
        isRoot: vol.isRoot,
        availableBytes: vol.availableBytes,
        totalBytes: vol.totalBytes
      ) else { continue }
      if vol.isRoot {
        if root == nil { root = reading }
      } else {
        others.append(reading)
      }
    }
    others.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    return (root.map { [$0] } ?? []) + others
  }

  /// "Device Utilization %" in IOAccelerator PerformanceStatistics is no public promise; hide the row when missing or odd.
  public static func parseGraphicsUtilization(from properties: [String: Any]?) -> Double? {
    guard let stats = properties?["PerformanceStatistics"] as? [String: Any] else { return nil }
    return parsePerformanceStatistics(stats)
  }

  public static func parseGraphicsReading(from properties: [String: Any]?) -> SystemGraphicsReading? {
    guard let pct = parseGraphicsUtilization(from: properties) else { return nil }
    let rawModel = (properties?["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let name = rawModel?.isEmpty == false ? rawModel : nil
    return SystemGraphicsReading(name: name, percent: pct)
  }

  public static func parsePerformanceStatistics(_ stats: [String: Any]?) -> Double? {
    guard let raw = stats?["Device Utilization %"] else { return nil }
    let value: Double
    if let number = raw as? NSNumber {
      // Not `is Bool`, which also holds for the numbers 0 and 1.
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

  public static func graphicsReading(fromAccelerators entries: [[String: Any]]) -> SystemGraphicsReading? {
    var best: SystemGraphicsReading?
    for entry in entries {
      if let reading = parseGraphicsReading(from: entry) {
        if let existing = best {
          if reading.percent > existing.percent { best = reading }
        } else {
          best = reading
        }
      }
    }
    return best
  }

  /// Outermost `.app` bundle path and display name from an executable path (so helpers group with their host app).
  public static func outermostAppBundle(from path: String?) -> (path: String, name: String)? {
    // C's search, because it runs for every process at each reading and a Swift loop is slow in Debug.
    guard let path else { return nil }
    return path.withCString { text in
      let slash = CChar(bitPattern: UInt8(ascii: "/"))
      var from = text
      while let hit = strstr(from, ".app").map({ UnsafePointer($0) }) {
        let end = hit + 4
        var start = hit
        while start > text, start[-1] != slash { start -= 1 }
        if start < hit, end.pointee == 0 || end.pointee == slash {
          let name = UnsafeRawBufferPointer(start: start, count: hit - start)
          return (String(decoding: UnsafeRawBufferPointer(start: text, count: end - text), as: UTF8.self), String(decoding: name, as: UTF8.self))
        }
        from = end
      }
      return nil
    }
  }

  /// Groups processes by outermost `.app` path first, then parent chain (verifying parent birth <= child birth
  /// so a reused PID never steals an older child), sums `physFootprint`, and returns the top `limit` entries.
  public static func groupTopApps(_ samples: [SystemProcessSample], limit: Int = 3) -> [SystemTopApp] {
    guard limit > 0 else { return [] }
    var byPID: [Int32: SystemProcessSample] = [:]
    byPID.reserveCapacity(samples.count)
    for sample in samples where sample.pid > 0 {
      if let existing = byPID[sample.pid] {
        if sample.startTimeUsec >= existing.startTimeUsec { byPID[sample.pid] = sample }
      } else {
        byPID[sample.pid] = sample
      }
    }

    struct Bucket {
      let id: String
      let name: String
      let appPath: String?
      var bytes: UInt64
    }
    var buckets: [String: Bucket] = [:]

    for proc in byPID.values {
      guard let footprint = proc.physFootprint, footprint > 0 else { continue }
      let resolved: (id: String, name: String, appPath: String?)
      if let bundle = outermostAppBundle(from: proc.executablePath) {
        resolved = (bundle.path.lowercased(), bundle.name, bundle.path)
      } else if let path = proc.executablePath, strstr(path, "/WebKit.framework/") != nil {
        resolved = (SystemTopApp.webPagesID, "Web pages", nil)
      } else {
        var current = proc
        var seen: Set<Int32> = [proc.pid]
        var foundBundle: (path: String, name: String)?
        var topUserOwner = proc
        for _ in 0..<16 {
          let parentPID = current.ppid
          guard parentPID > 1, seen.insert(parentPID).inserted, let parent = byPID[parentPID] else { break }
          // A reused PID starts after its apparent child: stop walking so we never misgroup across reuse.
          guard parent.startTimeUsec <= current.startTimeUsec else { break }
          if let bundle = outermostAppBundle(from: parent.executablePath) {
            foundBundle = bundle
            break
          }
          if parent.uid == proc.uid {
            topUserOwner = parent
          }
          current = parent
        }
        if let bundle = foundBundle {
          resolved = (bundle.path.lowercased(), bundle.name, bundle.path)
        } else {
          let fallbackName = topUserOwner.name.isEmpty ? "Process" : topUserOwner.name
          resolved = ("pid:\(topUserOwner.pid):\(topUserOwner.startTimeUsec)", fallbackName, nil)
        }
      }

      if var existing = buckets[resolved.id] {
        let (sum, overflow) = existing.bytes.addingReportingOverflow(footprint)
        existing.bytes = overflow ? UInt64.max : sum
        buckets[resolved.id] = existing
      } else {
        buckets[resolved.id] = Bucket(id: resolved.id, name: resolved.name, appPath: resolved.appPath, bytes: footprint)
      }
    }

    return buckets.values
      .sorted { a, b in
        if a.bytes != b.bytes { return a.bytes > b.bytes }
        return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
      }
      .prefix(limit)
      .map { SystemTopApp(id: $0.id, name: $0.name, appPath: $0.appPath, memoryBytes: $0.bytes) }
  }

  // MARK: - Live macOS readers

  public static func liveHostInfo(cpuModel: String?) -> SystemHostInfo {
    let ver = ProcessInfo.processInfo.operatingSystemVersion
    let versionText = ver.patchVersion > 0
      ? "macOS \(ver.majorVersion).\(ver.minorVersion).\(ver.patchVersion)"
      : "macOS \(ver.majorVersion).\(ver.minorVersion)"

    var boot = timeval()
    var bootSize = MemoryLayout<timeval>.size
    var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
    let uptime: TimeInterval? = sysctl(&mib, 2, &boot, &bootSize, nil, 0) == 0
      ? max(0, Date().timeIntervalSince1970 - (Double(boot.tv_sec) + Double(boot.tv_usec) / 1_000_000))
      : nil
    return SystemHostInfo(macOSVersion: versionText, uptimeSeconds: uptime, cpuModel: cpuModel)
  }

  public static func liveChipName() -> String? {
    var size = 0
    guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1, size < 256 else { return nil }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 else { return nil }
    let text = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
  }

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
    let hasSwap = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0

    return SystemMemoryCounters(
      totalBytes: totalBytes,
      pageSize: UInt64(pageSize),
      internalPages: UInt64(stats.internal_page_count),
      purgeablePages: UInt64(stats.purgeable_count),
      wiredPages: UInt64(stats.wire_count),
      compressedPages: UInt64(stats.compressor_page_count),
      swapUsedBytes: hasSwap ? swap.xsu_used : nil,
      swapTotalBytes: hasSwap ? swap.xsu_total : nil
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

  /// Every process with its parent, owner and start, and the memory of this user's own ones: macOS keeps
  /// the others' to itself. They still count as parents, as `login` does between Terminal and a shell.
  /// Names and paths are never logged.
  public static func liveProcessSamples() -> [SystemProcessSample] {
    var known: [Int32: SystemKnownProcess] = [:]
    return liveProcessSamples(known: &known)
  }

  /// Asks for a path only when a process is new, and forgets those that are gone. Memory is read each time.
  static func liveProcessSamples(known: inout [Int32: SystemKnownProcess]) -> [SystemProcessSample] {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
    let stride = MemoryLayout<kinfo_proc>.stride
    var bytes = 0
    guard sysctl(&mib, 3, nil, &bytes, nil, 0) == 0, bytes > 0 else { return [] }
    // Room for those that start between the two calls.
    var table = [kinfo_proc](repeating: kinfo_proc(), count: bytes / stride + 64)
    bytes = table.count * stride
    guard sysctl(&mib, 3, &table, &bytes, nil, 0) == 0 else { return [] }

    let me = getuid()
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let before = known
    known = Dictionary(minimumCapacity: before.count)
    return table.prefix(bytes / stride).compactMap { process -> SystemProcessSample? in
      let pid = process.kp_proc.p_pid, uid = process.kp_eproc.e_ucred.cr_uid
      guard pid > 0, process.kp_proc.p_stat != CChar(SZOMB) else { return nil }
      var usage = rusage_info_v4()
      let read = uid == me && withUnsafeMutablePointer(to: &usage) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
      } == 0
      let started = process.kp_proc.p_un.__p_starttime
      let startTime = UInt64(max(0, started.tv_sec)) * 1_000_000 + UInt64(max(0, started.tv_usec))
      let short = withUnsafeBytes(of: process.kp_proc.p_comm) {
        SIMD2($0.loadUnaligned(as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
      }
      let one: SystemKnownProcess
      if let old = before[pid], old.startTimeUsec == startTime, old.short == short {
        one = old
      } else {
        let path: String? = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
        let comm: String = withUnsafeBytes(of: process.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let name: String = path.map { ($0 as NSString).lastPathComponent } ?? comm
        one = SystemKnownProcess(startTimeUsec: startTime, short: short, path: path, name: name)
      }
      known[pid] = one
      return SystemProcessSample(
        pid: pid, ppid: process.kp_eproc.e_ppid, startTimeUsec: startTime,
        uid: uid, executablePath: one.path, name: one.name, physFootprint: read ? usage.ri_phys_footprint : nil
      )
    }
  }

  /// From the kernel's own list, without waiting for any drive.
  static func liveMounts() -> [SystemMount] {
    let count = getfsstat(nil, 0, MNT_NOWAIT)
    guard count > 0 else { return [] }
    // Room for those that come between the two calls.
    var table = Array(repeating: statfs(), count: Int(count) + 8)
    let got = getfsstat(&table, Int32(table.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
    return table.prefix(Int(max(0, got))).map { mount in
      let path = withUnsafeBytes(of: mount.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
      return SystemMount(path: path, flags: mount.f_flags)
    }
  }

  /// An app on a network drive keeps its place without its path, so nothing asks that drive for its icon.
  static func liveTopApps(_ processes: [SystemProcessSample]) -> [SystemTopApp] {
    let mounts = liveMounts()
    return groupTopApps(processes, limit: 3).map { app in
      guard let path = app.appPath, isOnNetwork(path, mounts) else { return app }
      return SystemTopApp(id: app.id, name: app.name, appPath: nil, memoryBytes: app.memoryBytes)
    }
  }

  public static func liveDisks() -> [SystemDiskReading] {
    let keys: Set<URLResourceKey> = [
      .volumeNameKey,
      .volumeAvailableCapacityForImportantUsageKey,
      .volumeAvailableCapacityKey,
      .volumeTotalCapacityKey,
    ]
    return computeDisks(drivesToRead(liveMounts()).compactMap { mount in
      let url = URL(fileURLWithPath: mount.path, isDirectory: true)
      guard let v = try? url.resourceValues(forKeys: keys) else { return nil }
      return SystemVolumeInfo(
        name: v.volumeName ?? url.lastPathComponent,
        isRoot: mount.path == "/",
        availableBytes: freeBytes(important: v.volumeAvailableCapacityForImportantUsage,
                                  plain: v.volumeAvailableCapacity.map(Int64.init)),
        totalBytes: v.volumeTotalCapacity.map(Int64.init)
      )
    })
  }
}

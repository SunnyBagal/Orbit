import Darwin
import Foundation

/// Evaluates user regex ignore rules against plain text within a bounded UTF-8 prefix
/// (~64 KiB) and a shared per-copy wall-clock budget (~50 ms) (SPEC capture pipeline 6, DD-21).
///
/// Uses macOS's system ICU `uregex` match callback so catastrophic backtracking aborts
/// synchronously on the calling thread at the deadline with zero leaked worker threads or
/// lingering CPU burn.
final class RegexFilter: @unchecked Sendable {
  static let maxPlainTextUTF8Bytes = 64 * 1024
  static let totalBudgetNanoseconds: UInt64 = 50_000_000

  private struct Entry {
    let compiled: CompiledPattern?
    var status: RegexRuleStatus
  }

  private let symbols: ICURegex.Symbols?
  private let lock = NSLock()
  private var orderedPatterns: [String] = []
  private var entries: [String: Entry] = [:]

  init(rules: [String] = [], symbols: ICURegex.Symbols? = ICURegex.defaultSymbols) {
    self.symbols = symbols
    update(rules: rules)
  }

  func update(rules: [String]) {
    var seen: Set<String> = []
    var newOrder: [String] = []
    for pattern in rules where seen.insert(pattern).inserted {
      newOrder.append(pattern)
    }

    lock.withLock {
      var newEntries: [String: Entry] = [:]
      newEntries.reserveCapacity(newOrder.count)
      for pattern in newOrder {
        if let existing = entries[pattern] {
          // Preserve compiled pattern and any .tooSlow flag across unrelated settings updates.
          newEntries[pattern] = existing
        } else if let symbols, let compiled = CompiledPattern(pattern: pattern, symbols: symbols) {
          newEntries[pattern] = Entry(compiled: compiled, status: .ok)
        } else {
          newEntries[pattern] = Entry(compiled: nil, status: .invalid)
        }
      }
      orderedPatterns = newOrder
      entries = newEntries
    }
  }

  func statuses() -> [String: RegexRuleStatus] {
    lock.withLock { entries.mapValues(\.status) }
  }

  /// Evaluates all valid regex rules against the first 64 KiB (UTF-8) of each plain-text
  /// representation, sharing a single ~50 ms total wall-clock budget across the copy.
  /// Never logs matched text or patterns.
  func evaluate(plainTexts: [String]) -> SkipReason? {
    guard !plainTexts.isEmpty else { return nil }
    let (hasRules, snapshot): (Bool, [(pattern: String, compiled: CompiledPattern)]) = lock.withLock {
      let compiled = orderedPatterns.compactMap { pattern -> (String, CompiledPattern)? in
        guard let compiled = entries[pattern]?.compiled else { return nil }
        return (pattern, compiled)
      }
      return (!orderedPatterns.isEmpty, compiled)
    }
    if symbols == nil {
      // Fail closed without crashing: if ICU symbols are unavailable while rules exist,
      // skip plain-text copies so content matching a user rule cannot leak.
      return hasRules ? .regexTimeout : nil
    }
    guard !snapshot.isEmpty else { return nil }

    let utf16Buffers = plainTexts.map { Array(Self.prefixWithinUTF8Limit($0).utf16) }
    let deadline = DispatchTime.now().uptimeNanoseconds &+ Self.totalBudgetNanoseconds
    var slowestPattern: String?
    var slowestElapsed: UInt64 = 0

    for (pattern, compiled) in snapshot {
      let ruleStart = DispatchTime.now().uptimeNanoseconds
      if ruleStart >= deadline {
        markTooSlow(slowestPattern ?? pattern)
        return .regexTimeout
      }

      for buffer in utf16Buffers {
        switch compiled.evaluate(utf16Units: buffer, deadlineNanos: deadline) {
        case .matched:
          return .regexMatch
        case .noMatch:
          continue
        case .timedOut:
          let elapsed = DispatchTime.now().uptimeNanoseconds &- ruleStart
          let culprit = elapsed >= slowestElapsed ? pattern : (slowestPattern ?? pattern)
          markTooSlow(culprit)
          return .regexTimeout
        }
      }

      let now = DispatchTime.now().uptimeNanoseconds
      let elapsed = now &- ruleStart
      if elapsed >= slowestElapsed {
        slowestElapsed = elapsed
        slowestPattern = pattern
      }
      if now >= deadline {
        markTooSlow(slowestPattern ?? pattern)
        return .regexTimeout
      }
    }
    return nil
  }

  private func markTooSlow(_ pattern: String) {
    lock.withLock {
      guard entries[pattern] != nil else { return }
      entries[pattern]?.status = .tooSlow
    }
  }

  /// Slices `text` to at most `maxBytes` UTF-8 bytes on a Unicode scalar boundary.
  static func prefixWithinUTF8Limit(_ text: String, maxBytes: Int = maxPlainTextUTF8Bytes) -> String {
    guard text.utf8.count > maxBytes else { return text }
    let utf8 = text.utf8
    var end = utf8.index(utf8.startIndex, offsetBy: maxBytes)
    while end > utf8.startIndex && end.samePosition(in: text.unicodeScalars) == nil {
      end = utf8.index(before: end)
    }
    return String(text[..<end])
  }
}

private enum MatchOutcome {
  case matched
  case noMatch
  case timedOut
}

private final class CompiledPattern: @unchecked Sendable {
  private let handle: OpaquePointer
  private let symbols: ICURegex.Symbols
  private let cloneLock = NSLock()

  init?(pattern: String, symbols: ICURegex.Symbols) {
    let units = Array(pattern.utf16)
    var status: ICURegex.UErrorCode = 0
    let compiled: OpaquePointer? = units.withUnsafeBufferPointer { buf in
      var emptyUnit: UInt16 = 0
      let ptr = buf.baseAddress ?? withUnsafePointer(to: &emptyUnit) { $0 }
      return symbols.open(ptr, Int32(buf.count), 0, nil, &status)
    }
    guard let compiled, status <= 0 else {
      if let compiled { symbols.close(compiled) }
      return nil
    }
    self.handle = compiled
    self.symbols = symbols
  }

  deinit {
    symbols.close(handle)
  }

  func evaluate(utf16Units: [UInt16], deadlineNanos: UInt64) -> MatchOutcome {
    var cloneStatus: ICURegex.UErrorCode = 0
    let clone: OpaquePointer? = cloneLock.withLock {
      symbols.clone(handle, &cloneStatus)
    }
    guard let clone, cloneStatus <= 0 else {
      if let clone { symbols.close(clone) }
      return .timedOut
    }
    defer { symbols.close(clone) }

    var deadline = deadlineNanos
    let callback: ICURegex.MatchCallback = { context, _ in
      guard let context else { return 0 }
      let limit = context.assumingMemoryBound(to: UInt64.self).pointee
      return DispatchTime.now().uptimeNanoseconds < limit ? 1 : 0
    }

    var status: ICURegex.UErrorCode = 0
    let found: ICURegex.UBool = utf16Units.withUnsafeBufferPointer { buf in
      withUnsafePointer(to: &deadline) { deadlinePtr in
        symbols.setMatchCallback(clone, callback, UnsafeRawPointer(deadlinePtr), &status)
        guard status <= 0 else { return 0 }
        var emptyUnit: UInt16 = 0
        let textPtr = buf.baseAddress ?? withUnsafePointer(to: &emptyUnit) { $0 }
        symbols.setText(clone, textPtr, Int32(buf.count), &status)
        guard status <= 0 else { return 0 }
        return symbols.find(clone, 0, &status)
      }
    }

    if status > 0 {
      // U_REGEX_STOPPED_BY_CALLER (66323), U_REGEX_TIME_OUT (66322), U_REGEX_STACK_OVERFLOW (66321), etc.
      // Fail closed: treat any execution abort as a timeout/match so content cannot leak.
      return .timedOut
    }
    return found != 0 ? .matched : .noMatch
  }
}

/// Deliberately loads macOS's system `libicucore` through `dlsym` because `libicucore` has no
/// public Swift module and ICU's `uregex_setMatchCallback` aborts catastrophic backtracking
/// synchronously at the deadline on the calling thread, which `NSRegularExpression` cannot do.
enum ICURegex {
  typealias UChar = UInt16
  typealias UBool = Int8
  typealias UErrorCode = Int32
  typealias MatchCallback = @convention(c) (UnsafeRawPointer?, Int32) -> UBool

  typealias OpenFn = @convention(c) (
    UnsafePointer<UChar>, Int32, UInt32, UnsafeMutableRawPointer?, UnsafeMutablePointer<UErrorCode>
  ) -> OpaquePointer?
  typealias CloneFn = @convention(c) (OpaquePointer?, UnsafeMutablePointer<UErrorCode>) -> OpaquePointer?
  typealias CloseFn = @convention(c) (OpaquePointer?) -> Void
  typealias SetTextFn = @convention(c) (
    OpaquePointer?, UnsafePointer<UChar>, Int32, UnsafeMutablePointer<UErrorCode>
  ) -> Void
  typealias SetMatchCallbackFn = @convention(c) (
    OpaquePointer?, MatchCallback?, UnsafeRawPointer?, UnsafeMutablePointer<UErrorCode>
  ) -> Void
  typealias FindFn = @convention(c) (
    OpaquePointer?, Int32, UnsafeMutablePointer<UErrorCode>
  ) -> UBool

  struct Symbols: Sendable {
    let open: OpenFn
    let clone: CloneFn
    let close: CloseFn
    let setText: SetTextFn
    let setMatchCallback: SetMatchCallbackFn
    let find: FindFn

    init?(lookup: (String) -> UnsafeMutableRawPointer?) {
      func load<T>(_ name: String, as type: T.Type) -> T? {
        guard let sym = lookup(name) else { return nil }
        return unsafeBitCast(sym, to: type)
      }
      guard
        let open = load("uregex_open", as: OpenFn.self),
        let clone = load("uregex_clone", as: CloneFn.self),
        let close = load("uregex_close", as: CloseFn.self),
        let setText = load("uregex_setText", as: SetTextFn.self),
        let setMatchCallback = load("uregex_setMatchCallback", as: SetMatchCallbackFn.self),
        let find = load("uregex_find", as: FindFn.self)
      else {
        return nil
      }
      self.open = open
      self.clone = clone
      self.close = close
      self.setText = setText
      self.setMatchCallback = setMatchCallback
      self.find = find
    }

    static func loadSystem() -> Symbols? {
      let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
      let handle: UnsafeMutableRawPointer?
      if dlsym(rtldDefault, "uregex_open") != nil {
        handle = rtldDefault
      } else {
        handle = dlopen("/usr/lib/libicucore.dylib", RTLD_LAZY)
      }
      guard let handle else { return nil }
      return Symbols { name in dlsym(handle, name) }
    }
  }

  static let defaultSymbols: Symbols? = Symbols.loadSystem()
}

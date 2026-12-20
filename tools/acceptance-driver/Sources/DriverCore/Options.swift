import AcceptanceChecks
import Foundation

/// A key chord such as Orbit's hotkey (default ⌃⌘V). Key codes are the US-ANSI virtual
/// key codes (`kVK_ANSI_*`), which macOS uses for hotkeys regardless of layout.
public struct Chord: Equatable, Sendable {
  public struct Modifiers: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let control = Modifiers(rawValue: 1)
    public static let option = Modifiers(rawValue: 2)
    public static let shift = Modifiers(rawValue: 4)
    public static let command = Modifiers(rawValue: 8)
  }

  public let keyCode: Int
  public let modifiers: Modifiers

  public init(keyCode: Int, modifiers: Modifiers) {
    self.keyCode = keyCode
    self.modifiers = modifiers
  }

  public static let orbitDefault = Chord(keyCode: ansiKeyCodes["v"]!, modifiers: [.control, .command])

  /// `kVK_ANSI_*` for letters and digits.
  public static let ansiKeyCodes: [String: Int] = [
    "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
    "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
    "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "9": 0x19,
    "7": 0x1A, "8": 0x1C, "0": 0x1D, "o": 0x1F, "u": 0x20, "i": 0x22, "p": 0x23, "l": 0x25,
    "j": 0x26, "k": 0x28, "n": 0x2D, "m": 0x2E,
  ]

  /// Parses `ctrl+cmd+v`. Orbit requires ⌘ or ⌃ in its hotkey, so the parser does too.
  public static func parse(_ text: String) -> Chord? {
    let parts = text.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
    guard let key = parts.last, let code = ansiKeyCodes[key] else { return nil }
    var modifiers: Modifiers = []
    for part in parts.dropLast() {
      switch part {
      case "ctrl", "control", "⌃": modifiers.insert(.control)
      case "cmd", "command", "⌘": modifiers.insert(.command)
      case "opt", "option", "alt", "⌥": modifiers.insert(.option)
      case "shift", "⇧": modifiers.insert(.shift)
      default: return nil
      }
    }
    guard !modifiers.isDisjoint(with: [.control, .command]) else { return nil }
    return Chord(keyCode: code, modifiers: modifiers)
  }
}

public struct Options: Equatable, Sendable {
  public var output: String
  public var only: Set<String>?
  public var trialsPerApp = Slice1.requiredPasteTrials
  public var clickTrials = Slice1.requiredClickTrials
  public var latencyTrials = 10
  public var hotkey = Chord.orbitDefault
  /// The owner turned on Orbit's "paste as plain text by default" setting, which
  /// swaps what Return and ⇧Return write.
  public var plainTextDefault = false
  /// The owner turned off Orbit's Accessibility permission for this run (A020).
  public var accessibilityDenied = false
  public var revision = "?"

  public init(output: String) { self.output = output }

  public var counts: TrialCounts {
    TrialCounts(trialsPerApp: trialsPerApp, clickTrials: clickTrials, latencyTrials: latencyTrials)
  }

  public enum ParseError: Error, Equatable, CustomStringConvertible {
    case usage(String)
    public var description: String {
      switch self { case .usage(let text): text }
    }
  }

  public static let usage = """
    Usage: orbit-acceptance --owner-run --out <dir> [--only A001,A004] [--trials-per-app N] [--click-trials N]
                            [--latency-trials N] [--hotkey ctrl+cmd+v] [--plain-text-default]
                            [--accessibility-denied] [--revision <git sha>]
    """

  /// Every executable mode must pass this gate before inspecting a destination.
  public static func ownerArguments(_ arguments: [String]) throws -> [String] {
    guard arguments.first == "--owner-run", !arguments.dropFirst().contains("--owner-run") else {
      throw ParseError.usage(usage)
    }
    return Array(arguments.dropFirst())
  }

  public static func parse(_ arguments: [String]) throws -> Options {
    var output: String?
    var options = Options(output: "")
    var index = 0
    func value(_ flag: String) throws -> String {
      index += 1
      guard index < arguments.count, !arguments[index].hasPrefix("--") else {
        throw ParseError.usage("\(flag) needs a value\n\(usage)")
      }
      return arguments[index]
    }
    func count(_ flag: String) throws -> Int {
      let text = try value(flag)
      guard let number = Int(text), (1...9999).contains(number) else {
        throw ParseError.usage("\(flag) takes a number from 1 to 9999\n\(usage)")
      }
      return number
    }
    var seen: Set<String> = []
    while index < arguments.count {
      let flag = arguments[index]
      guard seen.insert(flag).inserted else { throw ParseError.usage("duplicate option\n\(usage)") }
      switch flag {
      case "--out": output = try value(flag)
      case "--only":
        let ids = try value(flag).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
        guard !ids.isEmpty, ids.allSatisfy(Catalog.contains) else {
          throw ParseError.usage("--only takes acceptance IDs from A001 to A028\n\(usage)")
        }
        options.only = Set(ids)
      case "--trials-per-app": options.trialsPerApp = try count(flag)
      case "--click-trials": options.clickTrials = try count(flag)
      case "--latency-trials": options.latencyTrials = try count(flag)
      case "--hotkey":
        guard let chord = Chord.parse(try value(flag)) else {
          throw ParseError.usage("--hotkey takes modifiers and a letter or digit, e.g. ctrl+cmd+v\n\(usage)")
        }
        options.hotkey = chord
      case "--plain-text-default": options.plainTextDefault = true
      case "--accessibility-denied": options.accessibilityDenied = true
      case "--revision": options.revision = try value(flag)
      default: throw ParseError.usage("unknown argument \(flag)\n\(usage)")
      }
      index += 1
    }
    guard let output, !output.isEmpty else { throw ParseError.usage("--out is required\n\(usage)") }
    options.output = output
    return options
  }
}

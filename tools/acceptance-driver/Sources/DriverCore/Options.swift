import AcceptanceChecks
import CoreGraphics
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

    public var cgFlags: CGEventFlags {
      var flags: CGEventFlags = []
      if contains(.control) { flags.insert(.maskControl) }
      if contains(.option) { flags.insert(.maskAlternate) }
      if contains(.shift) { flags.insert(.maskShift) }
      if contains(.command) { flags.insert(.maskCommand) }
      return flags
    }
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

  /// The hotkey an app saved with KeyboardShortcuts (`{"carbonKeyCode":9,"carbonModifiers":4352}`), Orbit's default when
  /// it saved none, or nil when it's turned off or can't be read. The bits are Carbon's `controlKey` and its like.
  public static func hotkey(saved: Any?) -> Chord? {
    guard let saved else { return .orbitDefault }
    struct Stored: Decodable { let carbonKeyCode: Int, carbonModifiers: Int }
    guard let text = saved as? String, let stored = try? JSONDecoder().decode(Stored.self, from: Data(text.utf8)) else { return nil }
    var left = stored.carbonModifiers, modifiers: Modifiers = []
    for (bit, modifier) in [(0x1000, .control), (0x800, .option), (0x200, .shift), (0x100, .command)] as [(Int, Modifiers)] where left & bit != 0 {
      left -= bit
      modifiers.insert(modifier)
    }
    return left == 0 ? Chord(keyCode: stored.carbonKeyCode, modifiers: modifiers) : nil
  }

  /// With ⌃ and ⌘ or ⌥, these still quit, lock, log out, close, hide, minimise, zoom, look up or invert the screen in some app or in macOS.
  private static let systemKeys = Set(["q", "w", "h", "m", "f", "d", "8"].compactMap { ansiKeyCodes[$0] })

  /// Whether the driver may press it. Should the copy not take the chord, the app in front gets it, so ⌘Q and its
  /// like, whatever only ⌘ or only ⌃ would do in an app, and every key but letters and digits are out.
  public var isSafeHotkey: Bool {
    modifiers.contains(.control) && !modifiers.isDisjoint(with: [.command, .option])
      && Chord.ansiKeyCodes.values.contains(keyCode) && !Chord.systemKeys.contains(keyCode)
  }
}

public struct Options: Equatable, Sendable {
  public var output: String
  public var only: Set<String>?
  public var trialsPerApp = Slice1.requiredPasteTrials
  public var clickTrials = Slice1.requiredClickTrials
  public var latencyTrials = 10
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
                            [--latency-trials N] [--plain-text-default]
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

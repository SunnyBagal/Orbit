import Foundation
import Testing

@testable import ParityCore

/// The recorder against synthetic stores: pairing, each stage, the deliberate differences it
/// leaves out, and the stores staying untouched.
@Suite("Parity recorder")
struct RecorderTests {
  static let t0 = 1_800_000_000.0
  static let text = "orbit-parity synthetic text alpha".bytes
  static let rtf = "{\\rtf1 synthetic alpha}".bytes

  /// Runs passes over the fixtures and returns the records.
  func record(_ fixtures: Fixtures, knownCopies: [String: Int] = [:], now: Double = t0 + 60) throws -> [DiffRecord] {
    let (orbit, maccy) = try fixtures.stores()
    let sink = MemorySink()
    let recorder = Recorder(ours: orbit, theirs: maccy, sink: sink, since: Self.t0 - 1, knownCopies: knownCopies)
    try recorder.pass(now: now)
    return sink.records
  }

  @Test("The same copy in both stores leaves no record, Orbit's blob file and Maccy's inline bytes included")
  func identical() throws {
    let fixtures = try Fixtures()
    let big = Data(repeating: 0x61, count: 6_000)
    fixtures.orbitItem("o1", at: Self.t0, [("public.utf8-plain-text", Self.text), ("public.rtf", big)])
    fixtures.maccyItem(at: Self.t0 + 0.4, [("public.utf8-plain-text", Self.text), ("public.rtf", big)])
    #expect(try record(fixtures).isEmpty)
  }

  @Test("Different bytes of one type: a representation record with lengths, first differing byte and Orbit's hash prefix")
  func representation() throws {
    let fixtures = try Fixtures()
    fixtures.orbitItem("o1", at: Self.t0, [("public.utf8-plain-text", Self.text), ("public.rtf", "{\\rtf1 AB}".bytes)])
    fixtures.maccyItem(at: Self.t0 + 0.5, [("public.utf8-plain-text", Self.text), ("public.rtf", "{\\rtf1 AC!}".bytes)])
    let records = try record(fixtures)
    #expect(records.count == 1)
    let only = try #require(records.first)
    #expect(only.stage == .representation && only.uti == "public.rtf" && only.ours == .stored && only.theirs == .stored)
    #expect(only.lenOurs == 10 && only.lenTheirs == 11 && only.firstDiffByte == 8)
    #expect(only.sha256Prefix == DiffRecord.shaPrefix("{\\rtf1 AB}".bytes) && only.sha256Prefix?.count == 8)
    #expect(only.eventID.hasPrefix("\(Int64(Self.t0 * 1000))-"))
  }

  @Test("A type only one tool stored is a types record; Orbit's markers, its one image, caps and deny-list are left out")
  func types() throws {
    let fixtures = try Fixtures()
    fixtures.orbitItem("o1", at: Self.t0, [
      ("public.utf8-plain-text", Self.text), ("public.png", Data(repeating: 1, count: 300)),
    ])
    fixtures.maccyItem(at: Self.t0 + 0.2, [
      ("public.utf8-plain-text", Self.text),
      ("com.example.custom", Data(repeating: 2, count: 40)),         // a real difference
      ("org.nspasteboard.source", "com.example.app".bytes),           // marker: deliberate
      ("com.sunnybagal.orbit.item-id", "abc".bytes),                  // DD-14 marker
      ("public.tiff", Data(repeating: 3, count: 900)),                // DD-6: Orbit kept one image
      ("public.png", Data(repeating: 4, count: 310)),                 // images compared as present only
      ("com.example.huge", Data(repeating: 5, count: 1_000_001)),     // DD-5: over the unknown-type cap
      ("dyn.ah62d4rv4gu8y", Data(repeating: 6, count: 10)),           // DD-5: deny-listed
    ])
    let records = try record(fixtures)
    #expect(records.count == 1)
    let only = try #require(records.first)
    #expect(only.stage == .types && only.uti == "com.example.custom" && only.ours == .absent && only.theirs == .present)
    #expect(only.lenOurs == 0 && only.lenTheirs == 40 && only.firstDiffByte == nil)
  }

  @Test("A type only Orbit stored is a types record too")
  func oursOnlyType() throws {
    let fixtures = try Fixtures()
    fixtures.orbitItem("o1", at: Self.t0, [("public.utf8-plain-text", Self.text), ("public.html", "<b>x</b>".bytes)])
    fixtures.maccyItem(at: Self.t0, [("public.utf8-plain-text", Self.text)])
    let records = try record(fixtures)
    #expect(records.map(\.stage) == [.types] && records.first?.ours == .present && records.first?.lenOurs == 8)
  }

  @Test("A copy only one tool stored becomes a keep record once the grace period passes")
  func keep() throws {
    let fixtures = try Fixtures()
    fixtures.maccyItem(at: Self.t0, [("public.utf8-plain-text", Self.text)])
    fixtures.orbitItem("o2", at: Self.t0 + 100, [("public.utf8-plain-text", "other synthetic".bytes)])
    #expect(try record(fixtures, now: Self.t0 + 5).isEmpty, "within the grace period it waits for a partner")
    let records = try record(fixtures, now: Self.t0 + 200)
    let theirsOnly = try #require(records.first { $0.theirs == .kept })
    #expect(theirsOnly.stage == .keep && theirsOnly.ours == .skipped && theirsOnly.lenTheirs == Self.text.count)
    #expect(theirsOnly.sha256Prefix == DiffRecord.shaPrefix(Self.text))
    let oursOnly = try #require(records.first { $0.ours == .kept })
    #expect(oursOnly.theirs == .skipped && oursOnly.lenOurs == 15)
  }

  @Test("Re-copies: representation differences are deliberate (DD-8); a copy-count difference is a dedup record")
  func recopy() throws {
    let fixtures = try Fixtures()
    fixtures.orbitItem("o1", at: Self.t0, copies: 3, [("public.utf8-plain-text", Self.text), ("public.rtf", Self.rtf)])
    fixtures.maccyItem(at: Self.t0, copies: 2, [("public.utf8-plain-text", Self.text), ("public.rtf", "{\\rtf1 older}".bytes)])
    let records = try record(fixtures)
    #expect(records.count == 1)
    #expect(records.first?.stage == .dedup && records.first?.ours == .count(3) && records.first?.theirs == .count(2))
  }

  @Test("Orbit's own write only touches its item (DD-14): no record, even though Maccy counted a re-copy")
  func ownWrite() throws {
    let fixtures = try Fixtures()
    fixtures.orbitItem("o1", at: Self.t0 - 500, copies: 1, [("public.utf8-plain-text", Self.text)])
    fixtures.touchOrbit("o1", at: Self.t0)
    fixtures.maccyItem(at: Self.t0 + 0.3, copies: 2, [("public.utf8-plain-text", Self.text), ("com.sunnybagal.orbit.item-id", "o1".bytes)])
    #expect(try record(fixtures, knownCopies: ["o1": 1]).isEmpty)
    // Without the start-up counts the touch looks like a re-copy, and the copy counts differ.
    #expect(try record(fixtures).map(\.stage) == [.dedup])
  }

  @Test("Positions: a copy that isn't at the top in one store is a position record; pins are left out")
  func position() throws {
    let fixtures = try Fixtures()
    fixtures.orbitItem("o1", at: Self.t0, [("public.utf8-plain-text", Self.text)])
    fixtures.orbitItem("o9", at: Self.t0 + 900, [("public.utf8-plain-text", "later orbit-only".bytes)])
    fixtures.maccyItem(at: Self.t0, [("public.utf8-plain-text", Self.text)])
    let records = try record(fixtures, now: Self.t0 + 5)
    #expect(records.map(\.stage) == [.position])
    #expect(records.first?.ours == .count(1) && records.first?.theirs == .count(0))

    let pinned = try Fixtures()
    pinned.orbitItem("p1", at: Self.t0, pinned: true, [("public.utf8-plain-text", Self.text)])
    pinned.orbitItem("o9", at: Self.t0 + 900, [("public.utf8-plain-text", "later".bytes)])
    pinned.maccyItem(at: Self.t0, pinned: true, [("public.utf8-plain-text", Self.text)])
    #expect(try record(pinned, now: Self.t0 + 5).isEmpty)
  }

  @Test("Pairing: closest in time within 3 s, byte-equal plain text first, each copy once")
  func pairing() {
    func pending(_ time: Double, _ text: String) -> Pending {
      Pending(item: StoredItem(key: "\(time)", lastCopied: time, copies: 1, pinned: false),
              representations: [Representation(uti: "public.utf8-plain-text", bytes: text.bytes)])
    }
    let ours = [pending(10, "a"), pending(11, "b"), pending(30, "c")]
    let theirs = [pending(11.2, "a"), pending(10.1, "b"), pending(40, "c")]
    let pairs = Pairing.match(ours: ours, theirs: theirs, window: 3)
    #expect(pairs.map { [$0.0, $0.1] } == [[0, 0], [1, 1]], "same text wins over the closer timestamp; 10 s apart never pairs")
  }

  @Test("Maccy's dates: Core Data's 2001 epoch, or Unix time when the newest value says so")
  func maccyTime() throws {
    #expect(MaccyTime.offset(newestStored: 815_000_000) == MaccyTime.referenceToUnix)
    #expect(MaccyTime.offset(newestStored: 1_800_000_000) == 0)
    let unix = try Fixtures(maccyUsesUnixTime: true)
    unix.orbitItem("o1", at: Self.t0, [("public.utf8-plain-text", Self.text)])
    unix.maccyItem(at: Self.t0 + 1, [("public.utf8-plain-text", Self.text)])
    #expect(try record(unix).isEmpty)
  }

  @Test("A store without the expected columns is refused before any read")
  func schema() throws {
    let fixtures = try Fixtures()
    let other = fixtures.folder.appendingPathComponent("other.sqlite")
    #expect(throws: ReadOnlyDatabase.Failure.self) { try MaccyStore(file: fixtures.orbitDirectory.appendingPathComponent("orbit.sqlite")) }
    #expect(throws: ReadOnlyDatabase.Failure.self) { try MaccyStore(file: other) }
  }

  @Test("Both stores open read-only and no fixture file changes during a pass")
  func readOnly() throws {
    let fixtures = try Fixtures()
    fixtures.orbitItem("o1", at: Self.t0, [("public.utf8-plain-text", Self.text)])
    fixtures.maccyItem(at: Self.t0, [("public.utf8-plain-text", "different".bytes)])
    let before = try fixtures.fingerprint()
    let (orbit, maccy) = try fixtures.stores()
    #expect(orbit.isReadOnly && maccy.isReadOnly)
    let sink = MemorySink()
    try Recorder(ours: orbit, theirs: maccy, sink: sink, since: Self.t0 - 1).pass(now: Self.t0 + 60)
    #expect(!sink.records.isEmpty)
    #expect(try fixtures.fingerprint() == before)
    #expect(ReadOnlyDatabase.uri(for: fixtures.maccyFile).hasSuffix("Storage.sqlite?mode=ro"))
  }

  @Test("Records already written aren't written again on later passes")
  func incremental() throws {
    let fixtures = try Fixtures()
    fixtures.orbitItem("o1", at: Self.t0, [("public.utf8-plain-text", Self.text), ("public.rtf", "{a}".bytes)])
    fixtures.maccyItem(at: Self.t0, [("public.utf8-plain-text", Self.text), ("public.rtf", "{b}".bytes)])
    let (orbit, maccy) = try fixtures.stores()
    let sink = MemorySink()
    let recorder = Recorder(ours: orbit, theirs: maccy, sink: sink, since: Self.t0 - 1)
    #expect(try recorder.pass(now: Self.t0 + 1) == 1)
    #expect(try recorder.pass(now: Self.t0 + 100) == 0)
    #expect(recorder.written == 1)
  }
}

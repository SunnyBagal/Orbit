import Foundation

enum ProbeArchive {
  private struct Failure: Error, CustomStringConvertible { let description: String }

  private static func require(_ ok: Bool, _ message: String) throws {
    if !ok { throw Failure(description: message) }
  }

  // Read these fixtures' stored ZIP records independently of the exporter.
  static func verify(_ bytes: Data, entries: [(String, Data)]) throws {
    var cursor = 0
    func take(_ count: Int) throws -> Data {
      try require(count <= bytes.count - cursor, "Truncated ZIP")
      defer { cursor += count }
      return bytes.subdata(in: cursor..<(cursor + count))
    }
    func number(_ size: Int) throws -> Int {
      try take(size).reversed().reduce(0) { ($0 << 8) | Int($1) }
    }
    func expect(_ value: Int, _ size: Int = 2) throws {
      try require(try number(size) == value, "Unexpected ZIP field")
    }
    func header(_ name: String, _ contents: Data) throws {
      try expect(20)
      try expect(0x0800)
      try expect(0) // stored
      try expect(0) // midnight
      try expect(33) // 1 January 1980, independent of clip metadata
      var crc = UInt32.max
      for byte in contents {
        crc ^= UInt32(byte)
        for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xEDB88320) }
      }
      try expect(Int(~crc), 4)
      try expect(contents.count, 4)
      try expect(contents.count, 4)
      try expect(name.utf8.count)
      try expect(0) // no extra fields
    }
    var offsets: [Int] = []
    for (name, contents) in entries {
      offsets.append(cursor)
      try expect(0x04034B50, 4)
      try header(name, contents)
      try require(try take(name.utf8.count) == Data(name.utf8), "Wrong ZIP name")
      try require(try take(contents.count) == contents, "Wrong ZIP contents")
    }
    let directory = cursor
    for (index, entry) in entries.enumerated() {
      let (name, contents) = entry
      try expect(0x02014B50, 4)
      try expect(20) // DOS creator, ZIP 2.0
      try header(name, contents)
      try expect(0) // comment length
      try expect(0) // disk
      try expect(0) // internal attributes
      try expect(0, 4) // external attributes
      try expect(offsets[index], 4)
      try require(try take(name.utf8.count) == Data(name.utf8), "Wrong ZIP directory name")
    }
    let size = cursor - directory
    try expect(0x06054B50, 4)
    try expect(0, 4)
    try expect(entries.count)
    try expect(entries.count)
    try expect(size, 4)
    try expect(directory, 4)
    try expect(0)
    try require(cursor == bytes.count, "Trailing ZIP bytes")

    #if ORBIT_GUARDED_PROBE
    // ClipActions removes its store on return. Retain the checked synthetic bytes in this
    // probe's private evidence directory for the separate system-reader check.
    let receipt = FileManager.default.temporaryDirectory.appendingPathComponent("verified-archive.zip")
    try bytes.write(to: receipt, options: .withoutOverwriting)
    #endif
  }
}

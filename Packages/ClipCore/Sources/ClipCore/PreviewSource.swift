import Foundation
import GRDB

/// What a preview needs from a stored item, read without loading formats it won't show.
///
/// A preview shows plain text (or text extracted from RTF/HTML), or one downsampled image.
/// `ClipStore.representations(_:)` reads every stored format in full, including multi-MB image
/// originals; on the hover path that ran for every row the pointer crossed. This reads only the
/// text formats for a text item, and for an image item hands back the on-disk payload's URL so
/// ImageIO decodes a downsampled copy straight from the file.
public struct PreviewSource: Sendable {
  /// Plain text, RTF and HTML representations only (text items), in stored order.
  public let textRepresentations: [Representation]
  /// The stored image payload on disk (image items stored as a blob).
  public let imageURL: URL?
  /// The image bytes when the image is stored inline in the database.
  public let imageData: Data?
  /// Total stored bytes across all of the item's representations (shape only).
  public let byteCount: Int
}

extension ClipStore {
  private static let previewTextTypes: Set<String> = [
    PasteboardTypes.plainText, PasteboardTypes.rtf, PasteboardTypes.html,
  ]

  /// Reads only what a preview of `id` shows; see `PreviewSource`.
  public func previewSource(_ id: ItemID) throws -> PreviewSource {
    if isPendingDelete(id) { throw ClipCoreError.unknownItem(id) }
    struct StoredRow { let item: Int; let type: String; let hash: String?; let inlineBytes: Int; let data: Data? }
    let (panel, rows): (Panel, [StoredRow]) = try db.read { db in
      guard let panelRaw = try String.fetchOne(db, sql: "SELECT panel FROM item WHERE id = ?", arguments: [id.rawValue])
      else { throw ClipCoreError.unknownItem(id) }
      let panel = Panel(rawValue: panelRaw) ?? .text
      let wanted: [String] = panel == .images ? RepresentationKind.imageTypes : Array(Self.previewTextTypes)
      let placeholders = Array(repeating: "?", count: wanted.count).joined(separator: ", ")
      // Inline bytes are fetched only for wanted types; everything else contributes its size alone.
      let rows = try Row.fetchAll(db, sql: """
        SELECT pasteboardItem, type, blobHash, length(data) AS inlineBytes,
               CASE WHEN type IN (\(placeholders)) AND blobHash IS NULL THEN data END AS wantedData
        FROM representation WHERE itemId = ? ORDER BY pasteboardItem, ord
        """, arguments: StatementArguments(wanted + [id.rawValue]))
        .map {
          StoredRow(item: $0["pasteboardItem"], type: $0["type"], hash: $0["blobHash"],
                    inlineBytes: $0["inlineBytes"] ?? 0, data: $0["wantedData"])
        }
      return (panel, rows)
    }

    var byteCount = 0
    for row in rows {
      if let hash = row.hash, BlobStore.isHash(hash) {
        let url = blobs.payloadURL(hash)
        byteCount += (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
      } else {
        byteCount += row.inlineBytes
      }
    }

    if panel == .images {
      // Same preference order as export: the first stored type in `imageTypes` order.
      for type in RepresentationKind.imageTypes {
        guard let row = rows.first(where: { $0.type == type }) else { continue }
        if let hash = row.hash, BlobStore.isHash(hash) {
          let url = blobs.payloadURL(hash)
          if blobs.exists(url) {
            return PreviewSource(textRepresentations: [], imageURL: url, imageData: nil, byteCount: byteCount)
          }
        } else if let data = row.data, !data.isEmpty {
          return PreviewSource(textRepresentations: [], imageURL: nil, imageData: data, byteCount: byteCount)
        }
      }
      return PreviewSource(textRepresentations: [], imageURL: nil, imageData: nil, byteCount: byteCount)
    }

    var text: [Representation] = []
    for row in rows where Self.previewTextTypes.contains(row.type) {
      if let hash = row.hash, BlobStore.isHash(hash) {
        // A deleted-meanwhile blob just drops that format from the preview.
        if let data = try? blobs.read(hash) { text.append(Representation(type: row.type, data: data, pasteboardItem: row.item)) }
      } else if let data = row.data {
        text.append(Representation(type: row.type, data: data, pasteboardItem: row.item))
      }
    }
    return PreviewSource(textRepresentations: text, imageURL: nil, imageData: nil, byteCount: byteCount)
  }
}

import Foundation

/// Slice 3: contrast, empty states and placeholders, and leaks (A026–A028). Colours and
/// wording are not frozen here: contrast is measured from rendered pixels against the SPEC
/// threshold, and empty states are seen as visible labels, never read.
extension Slice3 {
  /// SPEC Look: black text must reach at least 4.5:1 on both panels.
  public static let minimumContrast = 4.5

  static func ratioText(_ ratio: Double) -> String { String(format: "%.2f:1", ratio) }

  // MARK: - A026 (Look): black text reaches 4.5:1 on both panel colours, from pixels.

  /// With two synthetic copies on top, opens the panels and samples rendered pixels: each
  /// panel's background (worst case over its grain) and the darkest pixels of the harness's
  /// own second-newest row (the newest is selected, so its highlight isn't measured). The
  /// contrast of that text against each background must reach 4.5:1, three times.
  @MainActor
  static func a026(_ h: any Slice3Harness) throws -> CheckResult {
    let started = h.clock
    guard h.screenCaptureAllowed else {
      return .skipped("A026", "needs Screen Recording for the terminal running the driver "
                        + "(System Settings → Privacy & Security → Screen Recording)")
    }
    try h.prepare(.textEdit)
    var tally = Tally()
    var lowestImages = Double.infinity
    var lowestText = Double.infinity
    Slice2.trials(3, &tally, h) { trial in
      let sampled = try h.copyText("s3contrast\(Slice2.letter(trial))a")
      _ = try h.copyText("s3contrast\(Slice2.letter(trial))b")
      try h.openPanels()
      defer { try? h.closePanels() }
      guard let luminance = try h.panelLuminance(row: sampled) else { throw HarnessError("could not sample the panels' pixels") }
      lowestImages = min(lowestImages, luminance.imagesRatio)
      lowestText = min(lowestText, luminance.textRatio)
      var failures: [String] = []
      if luminance.imagesRatio < minimumContrast {
        failures.append("text reaches only \(ratioText(luminance.imagesRatio)) on the image panel")
      }
      if luminance.textRatio < minimumContrast {
        failures.append("text reaches only \(ratioText(luminance.textRatio)) on the text panel")
      }
      return failures
    }
    var details: [String: Measure] = [:]
    if lowestImages.isFinite { details["lowestImagesContrast"] = .number(lowestImages) }
    if lowestText.isFinite { details["lowestTextContrast"] = .number(lowestText) }
    return tally.result(id: "A026", planned: 3, required: 3, label: "samples at 4.5:1 or more on both panels",
                        details: details, durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A027 (Q11; Q6 addition 2): empty states and image placeholders.

  /// A query with no match empties both lists and shows an empty-state label in each panel;
  /// clearing it brings the rows back and hides the label. A new large image's tile shows the
  /// placeholder until its thumbnail arrives, and then the thumbnail. If every thumbnail was
  /// ready before the first look, the placeholder part reports `skipped`, not `pass`.
  @MainActor
  static func a027(_ h: any Slice3Harness) throws -> CheckResult {
    let started = h.clock
    try h.prepare(.textEdit)
    var tally = Tally()
    var notRun: [String] = []

    Slice2.trials(3, &tally, h) { trial in
      _ = try h.copyText("s3empty\(Slice2.letter(trial))")
      try h.openPanels()
      defer { try? h.closePanels() }
      guard (h.listStates().textRows ?? 0) > 0 else { throw HarnessError("the text list showed no rows before the search") }
      try h.typeQuery(Slice2.noMatchQuery())
      var state = h.listStates()
      guard Slice2.waitUntil(h, 1.5, { state = h.listStates(); return state.textRows == 0 && state.imageTiles == 0 }) != nil else {
        return ["a query with no match still showed rows or tiles"]
      }
      var failures: [String] = []
      if !state.textEmptyLabel { failures.append("no empty-state label in the text panel on a miss") }
      if !state.imagesEmptyLabel { failures.append("no empty-state label in the image panel on a miss") }
      try h.sendKey(.escape, [])
      let back = Slice2.waitUntil(h, 1.5) {
        let now = h.listStates()
        return (now.textRows ?? 0) > 0 && !now.textEmptyLabel
      }
      if back == nil { failures.append("clearing the query did not bring the rows back") }
      return failures
    }

    var placeholdersSeen = 0
    Slice2.trials(3, &tally, h) { _ in
      let image = try h.copyLargeImage()
      try h.openPanels()
      defer { try? h.closePanels() }
      var seen: [TileImage] = []
      let loaded = try Slice2.waitUntil(h, 10.0) {
        guard let now = try h.newestTileImage(image) else { return false }
        if seen.last != now { seen.append(now) }
        return now == .thumbnail
      }
      guard !seen.isEmpty else { return ["the new image's tile was not found"] }
      guard loaded != nil else { return ["the new image's tile showed no thumbnail within 10 s"] }
      if seen.first == .placeholder { placeholdersSeen += 1 }
      // Once the thumbnail shows, the placeholder must not come back.
      let stays = Slice2.holds(h, 0.5) { (try? h.newestTileImage(image)) == .thumbnail }
      return stays ? [] : ["the thumbnail did not stay once shown"]
    }
    if placeholdersSeen == 0 && tally.passed == tally.attempted {
      notRun.append("the placeholder before a thumbnail (each thumbnail was ready at the first look)")
    }
    return Slice2.finish("A027", tally, planned: 6, notRun: notRun, label: "empty-state and placeholder trials",
                         details: ["placeholdersSeen": .int(placeholdersSeen)], durationMs: elapsedMs(h, since: started))
  }

  // MARK: - A028 (Required tests: leaks): rows and tiles deallocate.

  /// Needs live counts of Orbit's rows and tiles from outside the process. A Release build
  /// offers none, so the ID reports `skipped` with what it needs; it never infers
  /// deallocation from memory use. With such a hook, the counts must fall to zero after the
  /// panels close; scrolling away isn't driven, so that part reports `skipped`.
  @MainActor
  static func a028(_ h: any Slice3Harness) throws -> CheckResult {
    let started = h.clock
    guard h.liveListViews() != nil else {
      return .skipped("A028", "needs a way to count Orbit's live rows and tiles from outside the process; a Release build "
                        + "has none (in-process coverage: App/Tests/EmptyStatesAndLeaksAppProbe.swift)")
    }
    var tally = Tally()
    Slice2.trials(3, &tally, h) { _ in
      try h.openPanels()
      let open = h.liveListViews()
      try h.closePanels()
      guard let open, open.rows + open.tiles > 0 else { throw HarnessError("no live rows or tiles while the panels were open") }
      let released = Slice2.waitUntil(h, 2.0) { h.liveListViews().map { $0.rows + $0.tiles == 0 } ?? false }
      return released != nil ? [] : ["rows or tiles stayed alive after the panels closed"]
    }
    return Slice2.finish("A028", tally, planned: 3, notRun: ["rows and tiles scrolled away (the driver doesn't scroll the lists)"],
                         label: "closes released every row and tile", durationMs: elapsedMs(h, since: started))
  }
}

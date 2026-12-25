import AppKit
import ClipCore

/// "Copy Changed" in the Library's menu for one text. The stored clip stays as it is: the changed text is
/// an ordinary new copy, so every rule about what is saved applies to it.
extension TextChange {
  var menuTitle: String {
    switch self {
    case .capitals: "CAPITALS"
    case .small: "small letters"
    case .title: "Title Letters"
    case .spaces: "Remove Extra Spaces"
    case .link: "Clean Link"
    }
  }

  fileprivate var note: String {
    switch self {
    case .capitals: "Copied in capitals"
    case .small: "Copied in small letters"
    case .title: "Copied in title letters"
    case .spaces: "Copied without extra spaces"
    case .link: "Copied without tracking codes"
    }
  }

  /// Whether the menu offers this for a clip. Decided from its title, which holds the first 1,000
  /// characters, so opening the menu reads nothing. A longer link is looked at whole when it is copied.
  func isOffered(for item: ItemSummary) -> Bool { self != .link || Self.isWebLink(item.title) }
}

@MainActor
extension LibraryViewModel {
  func copyChanged(_ item: ItemSummary, _ change: TextChange) {
    // Taken at the press: anything copied while the text is read and changed is newer and wins.
    let write = onCopyText(), store = storeForIdleRelease, id = item.id
    Task { [weak self] in
      let texts = await Task.detached(priority: .userInitiated) { () -> (was: String, now: String)? in
        guard let text = try? store.exportableTexts(for: [id])[id] else { return nil }
        return (text, change.apply(to: text))
      }.value
      let isJudged = await ClipboardDoor.judged()
      // A clip that was deleted meanwhile, or turned out to be secret, must not come back as a new one. Off the
      // main thread, since a long delete can hold the store for seconds; a delete begun since is in memory.
      let isThere = await Task.detached(priority: .userInitiated) { (try? store.summary(id)) != nil }.value
      guard let self, write(nil) != .superseded else { return }
      guard isThere, !store.isPendingDelete(id) else {
        return showBanner("This clip is no longer in history.", revealURL: nil, isError: true)
      }
      guard isJudged, let texts else { return showBanner("Couldn’t copy this clip", revealURL: nil, isError: true) }
      if change == .link, !TextChange.isWebLink(texts.was) {
        return showBanner("This text isn’t one web link. Nothing was copied.", revealURL: nil, isError: true)
      }
      guard !texts.now.isEmpty else {
        return showBanner("Only spaces in this text. Nothing was copied.", revealURL: nil, isError: true)
      }
      switch write(texts.now) {
      case .superseded: return
      case .failed: showBanner("Couldn’t copy this clip", revealURL: nil, isError: true)
      case .copied:
        // By bytes: Swift counts two spellings of é as equal.
        let isSame = texts.now.utf8.elementsEqual(texts.was.utf8)
        showBanner(isSame ? "Nothing to change. Copied as plain text" : change.note, revealURL: nil, isError: false,
                   hold: AccessibilityPasteHint.displayDuration)
      }
    }
  }
}

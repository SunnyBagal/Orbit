import ClipCore
import Foundation

struct SearchMatch: Equatable, Sendable {
  let id: ItemID
  let title: String
  let copiedAt: Date

  init(id: ItemID, title: String, copiedAt: Date) {
    self.id = id
    self.title = title
    self.copiedAt = copiedAt
  }

  init(_ item: ItemSummary) {
    self.init(id: item.id, title: item.title, copiedAt: item.lastCopiedAt)
  }
}

struct SearchResultPage: Sendable {
  var pins: [SearchMatch] = []
  var unpinned: [SearchMatch] = []
  var next: PageCursor?

  var preferred: SearchMatch? { unpinned.first ?? pins.first }

  var rows: [SearchDisplayRow] {
    guard !pins.isEmpty else { return unpinned.map(SearchDisplayRow.item) }
    return [.heading("Pins")] + pins.map(SearchDisplayRow.item) +
      (unpinned.isEmpty ? [] : [.heading("Matches")] + unpinned.map(SearchDisplayRow.item))
  }

  func contains(_ id: ItemID) -> Bool {
    pins.contains { $0.id == id } || unpinned.contains { $0.id == id }
  }
}

enum SearchDisplayRow {
  case heading(String)
  case item(SearchMatch)

  var match: SearchMatch? {
    if case .item(let match) = self { return match }
    return nil
  }
}

@MainActor
final class SearchInteraction {
  enum ReturnAction: Equatable { case history, paste(ItemID), ignore }
  enum Update { case query(failed: Bool), page(Panel) }
  typealias Load = @Sendable (String, Panel, PageCursor?) throws -> SearchResultPage

  private struct Request: Sendable {
    let id = UUID()
    let query: String
    let panel: Panel?
    let cursor: PageCursor?
  }

  private let load: Load
  private var pages: [Panel: SearchResultPage] = [:]
  private var pageStarts: [Panel: [PageCursor]] = [:]
  private var pending: Request?
  private var active: Task<Void, Never>?
  private var latest: UUID?
  private(set) var query = ""
  private(set) var isLoading = false
  var onUpdate: ((Update) -> Void)?

  init(load: @escaping Load) { self.load = load }

  convenience init(store: ClipStore) {
    self.init { query, panel, cursor in
      let page = try store.search(query, in: panel, after: cursor, limit: 64)
      return SearchResultPage(pins: page.pins.map(SearchMatch.init),
                              unpinned: page.unpinned.items.map(SearchMatch.init), next: page.unpinned.next)
    }
  }

  func page(in panel: Panel) -> SearchResultPage { pages[panel] ?? SearchResultPage() }

  var preferredPanel: Panel? {
    let text = page(in: .text)
    let images = page(in: .images)
    let first = (text.unpinned.isEmpty && images.unpinned.isEmpty)
      ? (text.pins.first, images.pins.first) : (text.unpinned.first, images.unpinned.first)
    guard let image = first.1 else { return first.0 == nil ? nil : .text }
    guard let text = first.0 else { return .images }
    return (image.copiedAt, image.id.rawValue) > (text.copiedAt, text.id.rawValue) ? .images : .text
  }

  func returnAction(selected: ItemID?) -> ReturnAction {
    if query.isEmpty { return .history }
    guard !isLoading, let selected, pages.values.contains(where: { $0.contains(selected) }) else { return .ignore }
    return .paste(selected)
  }

  func setQuery(_ query: String) {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard self.query != query else { return }
    self.query = query
    refresh()
  }

  @discardableResult
  func clearQuery() -> Bool {
    guard !query.isEmpty else { return false }
    setQuery("")
    return true
  }

  func refresh() {
    // A search keeps the rows on screen until its answer replaces them (no empty flash, no jump
    // to the top); `isLoading` stays true meanwhile, so nothing acts on them. Clearing the query
    // drops them: the panel returns to history.
    if query.isEmpty { pages.removeAll() }
    pageStarts.removeAll()
    active?.cancel()
    pending = nil
    latest = nil
    isLoading = false
    if !query.isEmpty { queue(panel: nil, cursor: nil) }
    onUpdate?(.query(failed: false))
  }

  func canTurnPage(_ panel: Panel, forward: Bool) -> Bool {
    guard !isLoading, !query.isEmpty else { return false }
    return forward ? page(in: panel).next != nil : !(pageStarts[panel] ?? []).isEmpty
  }

  func turnPage(_ panel: Panel, forward: Bool) {
    guard canTurnPage(panel, forward: forward) else { return }
    if forward, let next = page(in: panel).next { pageStarts[panel, default: []].append(next) }
    else { pageStarts[panel]?.removeLast() }
    queue(panel: panel, cursor: pageStarts[panel]?.last)
    onUpdate?(.page(panel))
  }

  private func queue(panel: Panel?, cursor: PageCursor?) {
    let request = Request(query: query, panel: panel, cursor: cursor)
    latest = request.id
    pending = request
    isLoading = true
    startQueryIfIdle()
  }

  private func startQueryIfIdle() {
    guard active == nil, let request = pending else { return }
    pending = nil
    let load = self.load
    // ClipCore's synchronous database read cannot be interrupted from the app. Keep at
    // most one active read and one latest request, and discard superseded work at each boundary.
    active = Task.detached(priority: .userInitiated) { [weak self] in
      var loaded: [Panel: SearchResultPage] = [:]
      var failed = false
      for panel in request.panel.map({ [$0] }) ?? Panel.allCases {
        guard !Task.isCancelled else { break }
        do {
          loaded[panel] = try load(request.query, panel, request.cursor)
        } catch {
          failed = true
          loaded[panel] = SearchResultPage()
        }
      }
      await self?.complete(request, with: Task.isCancelled ? [:] : loaded, failed: failed)
    }
  }

  private func complete(_ request: Request, with answers: [Panel: SearchResultPage], failed: Bool) {
    active = nil
    if latest == request.id {
      answers.forEach { pages[$0.key] = $0.value }
      isLoading = false
      onUpdate?(request.panel.map(Update.page) ?? .query(failed: failed))
    }
    startQueryIfIdle()
  }
}

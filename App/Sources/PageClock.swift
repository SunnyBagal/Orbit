import AppKit

/// A page's one-second clock. It runs only while the page's window can be seen, and ticks at once
/// when the window can be seen again.
@MainActor
final class PageClock {
  /// Only probes replace these, to count the ticks and to cover a window.
  static var sleep: @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
  static var canBeSeen: @MainActor (NSWindow) -> Bool = { $0.isVisible && $0.occlusionState.contains(.visible) }

  private let tick: () -> Void
  private weak var window: NSWindow?
  private var task: Task<Void, Never>?

  init(_ tick: @escaping () -> Void) { self.tick = tick }

  func start(in window: NSWindow?) {
    stop()
    guard let window else { return }
    self.window = window
    NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged),
                                           name: NSWindow.didChangeOcclusionStateNotification, object: window)
    if Self.canBeSeen(window) { run() }
  }

  func stop() {
    pause()
    NotificationCenter.default.removeObserver(self)
    window = nil
  }

  private func pause() {
    task?.cancel()
    task = nil
  }

  @objc private func visibilityChanged() {
    guard let window, Self.canBeSeen(window) else { pause(); return }
    guard task == nil else { return }
    run()
    tick()
  }

  private func run() {
    task = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Self.sleep(1) } catch { return }
        guard let self, !Task.isCancelled else { return }
        tick()
      }
    }
  }
}

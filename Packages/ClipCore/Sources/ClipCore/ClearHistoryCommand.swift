import Foundation

/// Menu-bar destructive clear commands and their explicit confirmation prompts
/// (SPEC story 66, A024, issue 119).
public enum ClearCommand: String, CaseIterable, Equatable, Sendable {
  /// Removes unpinned history while keeping pinned items (`ClipStore.clearHistory()`).
  case clearHistory
  /// Removes all history including pinned items (`ClipStore.clearAll()`).
  case clearAll

  public struct Confirmation: Equatable, Sendable {
    public let command: ClearCommand
    public let title: String
    public let message: String
    public let confirmButtonTitle: String
    public let cancelButtonTitle: String
    public let preservesPins: Bool

    public init(
      command: ClearCommand,
      title: String,
      message: String,
      confirmButtonTitle: String,
      cancelButtonTitle: String,
      preservesPins: Bool
    ) {
      self.command = command
      self.title = title
      self.message = message
      self.confirmButtonTitle = confirmButtonTitle
      self.cancelButtonTitle = cancelButtonTitle
      self.preservesPins = preservesPins
    }
  }

  public var menuTitle: String {
    switch self {
    case .clearHistory: "Clear History…"
    case .clearAll: "Clear All…"
    }
  }

  public var failureTitle: String {
    switch self {
    case .clearHistory: "Could Not Clear History"
    case .clearAll: "Could Not Clear All History"
    }
  }

  public var confirmation: Confirmation {
    switch self {
    case .clearHistory:
      Confirmation(
        command: .clearHistory,
        title: "Clear History?",
        message: "This removes all unpinned clipboard history. Pinned items will be kept.",
        confirmButtonTitle: "Clear History",
        cancelButtonTitle: "Cancel",
        preservesPins: true
      )
    case .clearAll:
      Confirmation(
        command: .clearAll,
        title: "Clear All History and Pins?",
        message: "This removes all clipboard history, including pinned items. This cannot be undone.",
        confirmButtonTitle: "Clear All",
        cancelButtonTitle: "Cancel",
        preservesPins: false
      )
    }
  }
}

/// Production dispatch seam for confirmed menu-bar Clear History and Clear All actions
/// (SPEC story 66, A024, issue 119).
///
/// Guarantees:
/// - Always requests confirmation before changing storage; cancelling leaves pinned and
///   unpinned history intact and triggers no post-clear refresh.
/// - Routes confirmed `.clearHistory` to `ClipStore.clearHistory()` (keeping pins) and
///   confirmed `.clearAll` to `ClipStore.clearAll()` (including pins), using ClipCore's
///   existing blob cleanup and WAL erasure checkpointing.
/// - Reports errors using only the command and error type (never clipboard content).
public struct ClearHistoryDispatcher {
  public enum Outcome: Equatable, Sendable {
    case cancelled(ClearCommand)
    case cleared(ClearCommand)
    case failed(command: ClearCommand, errorType: String)
  }

  private let confirm: (ClearCommand.Confirmation) -> Bool
  private let clearHistoryAction: () throws -> Void
  private let clearAllAction: () throws -> Void
  private let onCleared: (ClearCommand) -> Void
  private let onError: (ClearCommand, String) -> Void

  public init(
    store: ClipStore,
    confirm: @escaping (ClearCommand.Confirmation) -> Bool,
    onCleared: @escaping (ClearCommand) -> Void = { _ in },
    onError: @escaping (ClearCommand, String) -> Void = { _, _ in },
    clearHistory: (() throws -> Void)? = nil,
    clearAll: (() throws -> Void)? = nil
  ) {
    self.confirm = confirm
    self.clearHistoryAction = clearHistory ?? { try store.clearHistory() }
    self.clearAllAction = clearAll ?? { try store.clearAll() }
    self.onCleared = onCleared
    self.onError = onError
  }

  @discardableResult
  public func run(_ command: ClearCommand) -> Outcome {
    guard confirm(command.confirmation) else {
      return .cancelled(command)
    }
    do {
      switch command {
      case .clearHistory:
        try clearHistoryAction()
      case .clearAll:
        try clearAllAction()
      }
      onCleared(command)
      return .cleared(command)
    } catch {
      let errorType = String(describing: type(of: error))
      onError(command, errorType)
      return .failed(command: command, errorType: errorType)
    }
  }
}

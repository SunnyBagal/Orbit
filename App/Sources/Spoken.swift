import AppKit
import ClipCore

/// What Orbit says aloud through VoiceOver when nothing that has the focus says it. Never logged or kept.
@MainActor
enum Spoken {
  /// Probes hear with this what is said.
  static var onSay: ((String) -> Void)?
  private static var waiting: Task<Void, Never>?

  static func say(_ text: String, from element: Any? = nil) {
    onSay?(text)
    NSAccessibility.post(element: element ?? NSApp.keyWindow ?? NSApp as Any, notification: .announcementRequested, userInfo: [
      .announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
    ])
  }

  /// For what a held key changes many times a second: says only where it came to rest. `text` is read then.
  static func settle(from element: Any? = nil, _ text: @escaping @MainActor () async -> String?) {
    waiting?.cancel()
    waiting = Task {
      try? await Task.sleep(for: .milliseconds(200))
      guard !Task.isCancelled, let text = await text(), !Task.isCancelled else { return }
      say(text, from: element)
    }
  }
}

extension LibraryCategory {
  /// One clip of this kind, in the words the pages show.
  var kindName: String {
    switch self {
    case .images: "Image"
    case .links: "Web link"
    case .code: "Code"
    case .files: "File"
    default: "Plain text"
    }
  }
}

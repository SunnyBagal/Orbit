import AppKit
import ClipCore

/// "Collect": while it is on, each copy that is saved to the history also joins the end of the paste queue.
///
/// Capture tells which clip a copy became, so what the history skips never gets here. A copy counts by its
/// change count: made before Collect went on it stays out, made before it went off it still gets in, however
/// late it is saved. If it turns out to be secret after all, it leaves the queue again.
///
/// Off at launch, and nothing about it is saved. It has no timer and never looks at the clipboard itself.
@MainActor
final class QueueCollector {
  private(set) var isOn = false
  /// The clipboard's change count now. Set by the app; nil until copies are being saved.
  var clipboard: (() -> Int)?
  /// Shows and speaks a short note.
  var tell: ((PasteNotice) -> Void)?

  private unowned let hub: OrbitWorkspace
  /// Each time it was on: copies after the first of these and up to the second are collected. An earlier time
  /// stays until a later copy is saved.
  private var times: [(after: Int, upTo: Int)] = []
  /// The last copy that was collected. `isAdded`: Collect put its clip in the queue, where it wasn't before.
  private var newest: (copy: Int, clip: String, isAdded: Bool)?

  init(_ hub: OrbitWorkspace) { self.hub = hub }

  func toggle() { if isOn { turnOff() } else { turnOn() } }

  func turnOn() {
    guard !isOn, let now = clipboard?() else { return }
    hub.pasteMode?.turnOff() // one fills the queue, the other empties it
    isOn = true
    times.append((now, .max))
    hub.openedSection(.tool(.queue)) // hovering the notch shows the queue, with its switch
    tell?(PasteNotice(title: "Collect is on.", detail: "What you copy joins the paste queue."))
    hub.pasteModeChanged()
  }

  func turnOff() {
    guard isOn, let time = times.popLast() else { return }
    isOn = false
    if let now = clipboard?(), now > time.after { times.append((time.after, now)) }
    tell?(PasteNotice(title: "Collect is off.", detail: "\(Self.clips(hub.data.queue.count)) in the queue."))
    hub.pasteModeChanged()
  }

  nonisolated static func clips(_ count: Int) -> String { "\(count.formatted(.number)) \(count == 1 ? "clip" : "clips")" }

  /// `clip`: what the copy became, or nil when it isn't for the history. The same copy can come again.
  func copied(_ copy: Int, _ clip: ItemID?) {
    if let newest, newest.copy == copy {
      guard let clip else {
        self.newest = nil
        if newest.isAdded { hub.pasted(newest.clip) }
        return
      }
      return became(clip.rawValue, newest)
    }
    times.removeAll { $0.upTo < copy } // copies come in their order
    guard let clip, times.contains(where: { $0.after < copy }) else { return }
    let isAdded = !hub.data.queue.contains(clip.rawValue)
    newest = (copy, clip.rawValue, isAdded)
    // Not an edit by hand, so Undo stays with the last one.
    if isAdded { hub.update { $0.queue.append(clip.rawValue) } }
  }

  /// The rest of a copy came, and the whole of it is another clip than its first half. That half can equal an
  /// older clip, which keeps only a place that it had before this copy.
  private func became(_ clip: String, _ half: (copy: Int, clip: String, isAdded: Bool)) {
    guard clip != half.clip else { return }
    let queue = hub.data.queue, isNew = !queue.contains(clip)
    if half.isAdded {
      newest = (half.copy, clip, isNew)
      hub.replaceInQueue(half.clip, with: clip)
    } else {
      let joins = isNew && queue.contains(half.clip) // taken out by hand since, it stays out
      newest = (half.copy, clip, joins)
      if joins { hub.update { $0.queue.append(clip) } }
    }
  }

  /// Clips are about to become other ones. One that has a place of its own in the queue keeps it.
  func join(_ clips: [String: String]) {
    guard let was = newest, let now = clips[was.clip], now != was.clip else { return }
    newest = (was.copy, now, was.isAdded && !hub.data.queue.contains(now))
  }

  /// The clip stands in the queue only because Collect put it there.
  func hasAdded(_ clip: String) -> Bool { newest?.clip == clip && newest?.isAdded == true }
}

extension StudyButton {
  /// The switch itself, worded the same in the notch and the Library.
  func showCollect(_ collector: QueueCollector, queued: Int, ink: NSColor) {
    let on = collector.isOn
    title = on ? "Stop collecting" : "Collect"
    glyph = on ? .close : .plus
    textColor = on ? ink : nil
    isEnabled = on || collector.clipboard != nil
    isOn = on
    toolTip = on ? "What you copy in other apps joins the queue. Click to stop." : "Copy several things and each joins the queue by itself"
    setAccessibilityLabel(on ? "Collect, on, \(QueueCollector.clips(queued))" : "Collect")
    setAccessibilityHelp(toolTip)
  }
}

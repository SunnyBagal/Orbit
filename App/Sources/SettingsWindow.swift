import AppKit
import ClipCore
import KeyboardShortcuts
import UniformTypeIdentifiers

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
  private var window: NSWindow?

  func show(settings: AppSettings) {
    settings.refreshRuleStatuses()
    settings.refreshLoginPreference()
    if window == nil {
      let vc = OrbitSettingsViewController(settings: settings, onRevealFolder: { url in
        if FileManager.default.fileExists(atPath: url.path) {
          NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
          NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
      })
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
        styleMask: [.titled, .closable, .resizable],
        backing: .buffered,
        defer: false
      )
      window.title = "Orbit Settings"
      window.appearance = NSAppearance(named: .darkAqua)
      window.backgroundColor = LibraryPalette.canvas
      window.contentMinSize = NSSize(width: 540, height: 420)
      window.isReleasedWhenClosed = false
      window.delegate = self
      window.contentViewController = vc
      window.center()
      self.window = window
    }
    NSApp.activate()
    window?.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    window?.contentViewController = nil
    window?.contentView = nil
    window = nil
  }
}

/// Pure AppKit embedded Settings section rendered inside the Orbit Library window (and the
/// standalone `SettingsWindow` fallback). Uses `CALayer`-backed cards and `KeyboardShortcuts.RecorderCocoa`
/// so opening Settings never loads SwiftUI or AttributeGraph into Orbit's memory footprint.
@MainActor
final class OrbitSettingsViewController: NSViewController {
  enum Tab: Int, CaseIterable {
    case general
    case history
    case exports
    case filters

    var title: String {
      switch self {
      case .general: "General"
      case .history: "History"
      case .exports: "Exports"
      case .filters: "Filters"
      }
    }

    var symbol: String {
      switch self {
      case .general: "gearshape"
      case .history: "clock.arrow.circlepath"
      case .exports: "folder"
      case .filters: "line.3.horizontal.decrease.circle"
      }
    }
  }

  private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
  }

  private final class LayerCardView: NSView {
    private let fillColor: NSColor
    private let strokeColor: NSColor
    private let radius: CGFloat

    override var isFlipped: Bool { true }

    init(fill: NSColor, border: NSColor, cornerRadius: CGFloat = 12) {
      self.fillColor = fill
      self.strokeColor = border
      self.radius = cornerRadius
      super.init(frame: .zero)
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      applyAppearance()
    }

    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { applyAppearance() }
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      applyAppearance()
    }

    private func applyAppearance() {
      layer?.backgroundColor = fillColor.cgColor
      layer?.borderColor = strokeColor.cgColor
      layer?.borderWidth = 1
      layer?.cornerRadius = radius
      layer?.cornerCurve = .continuous
    }
  }

  private final class ActionButton: NSButton {
    var onPress: (() -> Void)?
    private var fillColor: NSColor
    private var strokeColor: NSColor
    private var cornerRadius: CGFloat

    init(
      title: String,
      symbol: String? = nil,
      fontSize: CGFloat = 12,
      weight: NSFont.Weight = .medium,
      textColor: NSColor = NSColor.white.withAlphaComponent(0.92),
      fill: NSColor = LibraryPalette.cardElevated,
      border: NSColor = LibraryPalette.border,
      cornerRadius: CGFloat = 7
    ) {
      self.fillColor = fill
      self.strokeColor = border
      self.cornerRadius = cornerRadius
      super.init(frame: .zero)
      isBordered = false
      bezelStyle = .regularSquare
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      setButtonType(.momentaryChange)
      contentTintColor = textColor
      font = .systemFont(ofSize: fontSize, weight: weight)
      if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
        image = img
        imagePosition = .imageLeft
      }
      attributedTitle = NSAttributedString(
        string: title,
        attributes: [.foregroundColor: textColor, .font: NSFont.systemFont(ofSize: fontSize, weight: weight)]
      )
      target = self
      action = #selector(pressed)
      applyStyle()
    }

    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { applyStyle() }

    func updateStyle(fill: NSColor, border: NSColor, textColor: NSColor, title: String, weight: NSFont.Weight = .medium) {
      fillColor = fill
      strokeColor = border
      contentTintColor = textColor
      attributedTitle = NSAttributedString(
        string: title,
        attributes: [.foregroundColor: textColor, .font: NSFont.systemFont(ofSize: font?.pointSize ?? 12, weight: weight)]
      )
      applyStyle()
    }

    private func applyStyle() {
      layer?.backgroundColor = fillColor.cgColor
      layer?.borderColor = strokeColor.cgColor
      layer?.borderWidth = strokeColor == .clear ? 0 : 1
      layer?.cornerRadius = cornerRadius
      layer?.cornerCurve = .continuous
    }

    @objc private func pressed() {
      onPress?()
    }
  }

  private final class CallbackSwitch: NSSwitch {
    var onToggle: ((Bool) -> Void)?
    init(isOn: Bool, onToggle: @escaping (Bool) -> Void) {
      self.onToggle = onToggle
      super.init(frame: .zero)
      controlSize = .small
      state = isOn ? .on : .off
      target = self
      action = #selector(changed)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func changed() { onToggle?(state == .on) }
  }

  private final class NumericField: NSTextField, NSTextFieldDelegate {
    var onCommit: ((Int) -> Void)?
    init(value: Int, onCommit: @escaping (Int) -> Void) {
      self.onCommit = onCommit
      super.init(frame: .zero)
      stringValue = "\(value)"
      isBordered = false
      drawsBackground = false
      focusRingType = .none
      font = .monospacedSystemFont(ofSize: 13, weight: .regular)
      textColor = .white
      alignment = .right
      delegate = self
    }
    required init?(coder: NSCoder) { nil }
    func controlTextDidEndEditing(_ obj: Notification) {
      if let v = Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
        onCommit?(v)
      }
    }
  }

  private final class InputTextField: NSTextField, NSTextFieldDelegate {
    var onSubmit: (() -> Void)?
    init(placeholder: String, onSubmit: @escaping () -> Void) {
      self.onSubmit = onSubmit
      super.init(frame: .zero)
      placeholderString = placeholder
      isBordered = false
      drawsBackground = false
      focusRingType = .none
      font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
      textColor = .white
      delegate = self
    }
    required init?(coder: NSCoder) { nil }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
      if commandSelector == #selector(NSResponder.insertNewline(_:)) {
        onSubmit?()
        return true
      }
      return false
    }
  }

  private let settings: AppSettings
  private let onRevealFolder: (URL) -> Void
  private var selectedTab: Tab = .general

  private let titleLabel = NSTextField(labelWithString: "Settings")
  private let subtitleLabel = NSTextField(labelWithString: "Changes apply immediately to clipboard capture, retention, and export folders")
  private let tabBar = LayerCardView(fill: LibraryPalette.card, border: LibraryPalette.border, cornerRadius: 11)
  private var tabButtons: [Tab: ActionButton] = [:]
  private let scrollView = NSScrollView()
  private let documentView = FlippedView()

  init(settings: AppSettings, onRevealFolder: @escaping (URL) -> Void) {
    self.settings = settings
    self.onRevealFolder = onRevealFolder
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { nil }

  override func loadView() {
    let root = FlippedView(frame: NSRect(x: 0, y: 0, width: 820, height: 640))
    root.wantsLayer = true
    root.layerContentsRedrawPolicy = .never
    view = root

    titleLabel.font = .systemFont(ofSize: 24, weight: .semibold)
    titleLabel.textColor = .white
    root.addSubview(titleLabel)

    subtitleLabel.font = .systemFont(ofSize: 12.5)
    subtitleLabel.textColor = LibraryPalette.subtleText
    root.addSubview(subtitleLabel)

    root.addSubview(tabBar)
    for tab in Tab.allCases {
      let btn = ActionButton(
        title: " \(tab.title)",
        symbol: tab.symbol,
        fontSize: 12.5,
        weight: .medium,
        textColor: LibraryPalette.subtleText,
        fill: .clear,
        border: .clear,
        cornerRadius: 8
      )
      btn.onPress = { [weak self] in self?.selectTab(tab) }
      tabBar.addSubview(btn)
      tabButtons[tab] = btn
    }

    scrollView.drawsBackground = false
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.borderType = .noBorder
    scrollView.documentView = documentView
    root.addSubview(scrollView)

    refresh()
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    layoutChrome()
    rebuildTabContent()
  }

  func refresh() {
    settings.refreshRuleStatuses()
    settings.refreshLoginPreference()
    updateTabStyles()
    layoutChrome()
    rebuildTabContent()
  }

  private func selectTab(_ tab: Tab) {
    guard selectedTab != tab else { return }
    selectedTab = tab
    updateTabStyles()
    rebuildTabContent()
  }

  private func updateTabStyles() {
    for tab in Tab.allCases {
      guard let btn = tabButtons[tab] else { continue }
      let active = tab == selectedTab
      btn.updateStyle(
        fill: active ? LibraryPalette.selectedFill : .clear,
        border: active ? LibraryPalette.selectedBorder : .clear,
        textColor: active ? .white : LibraryPalette.subtleText,
        title: " \(tab.title)",
        weight: active ? .semibold : .medium
      )
    }
  }

  private func layoutChrome() {
    let w = max(320, view.bounds.width)
    let h = max(240, view.bounds.height)
    titleLabel.frame = NSRect(x: 0, y: 0, width: w, height: 30)
    subtitleLabel.frame = NSRect(x: 0, y: 33, width: w, height: 18)

    let tabBarY: CGFloat = 66
    let tabBarH: CGFloat = 38
    tabBar.frame = NSRect(x: 0, y: tabBarY, width: min(w, 760), height: tabBarH)
    var tx: CGFloat = 5
    for tab in Tab.allCases {
      guard let btn = tabButtons[tab] else { continue }
      let bw = max(96, ceil(btn.intrinsicContentSize.width) + 22)
      btn.frame = NSRect(x: tx, y: 4, width: bw, height: 30)
      tx += bw + 6
    }

    let scrollY = tabBarY + tabBarH + 16
    scrollView.frame = NSRect(x: 0, y: scrollY, width: w, height: max(0, h - scrollY))
  }

  private func rebuildTabContent() {
    documentView.subviews.forEach { $0.removeFromSuperview() }
    let contentWidth = min(max(320, scrollView.bounds.width - 14), 760)
    var y: CGFloat = 0

    func addCard(title: String, subtitle: String, rows: [NSView]) {
      let card = LayerCardView(fill: LibraryPalette.card, border: LibraryPalette.border, cornerRadius: 12)
      let pad: CGFloat = 16
      let innerW = contentWidth - pad * 2
      var cy: CGFloat = pad

      let heading = NSTextField(labelWithString: title)
      heading.font = .systemFont(ofSize: 14, weight: .semibold)
      heading.textColor = .white
      heading.frame = NSRect(x: pad, y: cy, width: innerW, height: 18)
      card.addSubview(heading)
      cy += 20

      let sub = NSTextField(labelWithString: subtitle)
      sub.font = .systemFont(ofSize: 11.5)
      sub.textColor = LibraryPalette.mutedText
      sub.frame = NSRect(x: pad, y: cy, width: innerW, height: 16)
      card.addSubview(sub)
      cy += 24

      for (index, row) in rows.enumerated() {
        row.frame = NSRect(x: pad, y: cy, width: innerW, height: row.frame.height)
        card.addSubview(row)
        cy += row.frame.height
        if index + 1 < rows.count {
          cy += 8
          let line = makeHairline()
          line.frame = NSRect(x: pad, y: cy, width: innerW, height: 1)
          card.addSubview(line)
          cy += 9
        }
      }
      cy += pad
      card.frame = NSRect(x: 0, y: y, width: contentWidth, height: cy)
      documentView.addSubview(card)
      y += cy + 14
    }

    let innerW = contentWidth - 32
    switch selectedTab {
    case .general:
      var kbRows: [NSView] = []
      let recorder = KeyboardShortcuts.RecorderCocoa(for: settings.shortcutName) { [weak self] shortcut in
        self?.settings.handleRecordedShortcut(shortcut)
        self?.rebuildTabContent()
      }
      recorder.frame = NSRect(x: 0, y: 0, width: 148, height: 24)
      kbRows.append(makeControlRow(title: "Open history", control: recorder, width: innerW))
      if let notice = settings.shortcutNotice {
        kbRows.append(makeNoticeRow(notice, width: innerW))
      }
      kbRows.append(makeToggleRow("Paste as plain text by default", isOn: settings.values.plainTextDefault, width: innerW) { [weak self] on in
        self?.settings.values.plainTextDefault = on
      })
      addCard(title: "Keyboard", subtitle: "Global shortcut and default paste formatting", rows: kbRows)

      addCard(title: "Notch Hover", subtitle: "Open the notch panels by resting the pointer at the top edge", rows: [
        makeToggleRow("Open on hover on displays with a notch", isOn: settings.hoverOnNotchedDisplay, width: innerW) { [weak self] on in
          self?.settings.hoverOnNotchedDisplay = on
        },
        makeToggleRow("Open on hover on displays without a notch", isOn: settings.hoverOnUnnotchedDisplay, width: innerW) { [weak self] on in
          self?.settings.hoverOnUnnotchedDisplay = on
        },
        makeNumberRow("Hover dwell (ms)", value: settings.values.hoverDwellMilliseconds, width: innerW) { [weak self] val in
          self?.settings.values.hoverDwellMilliseconds = val
          self?.rebuildTabContent()
        },
      ])

      var startupRows: [NSView] = [
        makeToggleRow("Launch at login", isOn: settings.values.launchAtLogin, width: innerW) { [weak self] on in
          self?.settings.setLaunchAtLogin(on)
          self?.rebuildTabContent()
        },
      ]
      if let notice = settings.loginNotice {
        startupRows.append(makeNoticeRow(notice, width: innerW))
      }
      addCard(title: "Startup", subtitle: "Keep Orbit capturing in the menu bar when you sign in", rows: startupRows)

    case .history:
      var limitRows: [NSView] = [
        makeNumberRow("Unpinned items to keep", value: settings.values.historyLimit, width: innerW) { [weak self] val in
          self?.settings.values.historyLimit = val
          self?.rebuildTabContent()
        },
        makeNumberRow("Disk budget (MB)", value: settings.values.diskBudgetMB, width: innerW) { [weak self] val in
          self?.settings.values.diskBudgetMB = val
          self?.rebuildTabContent()
        },
        makeToggleRow("Expire older unpinned items", isOn: settings.values.expireAfterDays != nil, width: innerW) { [weak self] on in
          self?.settings.values.expireAfterDays = on ? 30 : nil
          self?.rebuildTabContent()
        },
      ]
      if let days = settings.values.expireAfterDays {
        limitRows.append(makeNumberRow("Keep items for (days)", value: days, width: innerW) { [weak self] val in
          self?.settings.values.expireAfterDays = val
          self?.rebuildTabContent()
        })
      }
      addCard(title: "Retention Limits", subtitle: "Pinned clips are always kept regardless of limits", rows: limitRows)

      var privacyRows: [NSView] = [
        makeToggleRow("Clear all history when quitting", isOn: settings.values.clearOnQuit, width: innerW) { [weak self] on in
          self?.settings.values.clearOnQuit = on
        },
        makeToggleRow("Exclude clipboard history from Time Machine", isOn: settings.values.excludeFromBackup, width: innerW) { [weak self] on in
          self?.settings.values.excludeFromBackup = on
          self?.rebuildTabContent()
        },
      ]
      if let notice = settings.storageNotice {
        privacyRows.append(makeNoticeRow(notice, width: innerW))
      }
      addCard(title: "Privacy", subtitle: "Control how clipboard history is persisted on disk", rows: privacyRows)

    case .exports:
      addCard(
        title: "Quick Save Destinations",
        subtitle: "One-click exports write texts to a private 0700 Orbit subfolder and images directly to your chosen folder",
        rows: [
          makeExportRow(
            title: "Secure text (.txt) folder",
            detail: "Orbit saves 0600 files inside Orbit Secure Texts/ (no Spotlight, no Time Machine)",
            url: settings.resolvedSecureTextExportDirectory,
            hasCustomOverride: settings.values.secureTextExportDirectory != nil,
            width: innerW,
            onReset: { [weak self] in
              self?.settings.values.secureTextExportDirectory = nil
              self?.rebuildTabContent()
            },
            onChoose: { [weak self] in self?.chooseExportDirectory(isImages: false) }
          ),
          makeExportRow(
            title: "Saved images folder",
            detail: "Defaults to your macOS Screenshots location or Desktop",
            url: settings.resolvedImageExportDirectory,
            hasCustomOverride: settings.values.imageExportDirectory != nil,
            width: innerW,
            onReset: { [weak self] in
              self?.settings.values.imageExportDirectory = nil
              self?.rebuildTabContent()
            },
            onChoose: { [weak self] in self?.chooseExportDirectory(isImages: true) }
          ),
        ]
      )

    case .filters:
      var appRows: [NSView] = [
        makeToggleRow("Ignore all apps except those listed", isOn: settings.values.ignoreAllAppsExceptListed, width: innerW) { [weak self] on in
          self?.toggleAllowListMode(on)
        },
      ]
      if settings.values.ignoreAllAppsExceptListed {
        appRows.append(
          makeWarningRow(
            "Orbit captures only from the apps below. Copies from every other app are skipped.",
            width: innerW
          )
        )
      }
      appRows.append(
        makeFilterBlock(
          placeholder: "App bundle identifier",
          entries: settings.values.ignoredApps,
          statuses: [:],
          width: innerW,
          onAdd: { [weak self] entry in
            guard let self, !self.settings.values.ignoredApps.contains(entry) else { return }
            self.settings.values.ignoredApps.append(entry)
            self.rebuildTabContent()
          },
          onRemove: { [weak self] idx in
            guard let self, self.settings.values.ignoredApps.indices.contains(idx) else { return }
            self.settings.values.ignoredApps.remove(at: idx)
            self.rebuildTabContent()
          }
        )
      )
      let chooseAppRow = FlippedView(frame: NSRect(x: 0, y: 0, width: innerW, height: 28))
      let chooseBtn = ActionButton(title: "Choose App…")
      chooseBtn.frame = NSRect(x: innerW - 110, y: 0, width: 110, height: 26)
      chooseBtn.onPress = { [weak self] in self?.chooseIgnoredApps() }
      chooseAppRow.addSubview(chooseBtn)
      appRows.append(chooseAppRow)
      addCard(title: "Applications", subtitle: "Skip sensitive apps or capture only from an allowlist", rows: appRows)

      addCard(title: "Ignored Pasteboard Types", subtitle: "UTI types that Orbit will ignore during capture", rows: [
        makeFilterBlock(
          placeholder: "Pasteboard type",
          entries: settings.values.ignoredTypes,
          statuses: [:],
          width: innerW,
          onAdd: { [weak self] entry in
            guard let self, !self.settings.values.ignoredTypes.contains(entry) else { return }
            self.settings.values.ignoredTypes.append(entry)
            self.rebuildTabContent()
          },
          onRemove: { [weak self] idx in
            guard let self, self.settings.values.ignoredTypes.indices.contains(idx) else { return }
            self.settings.values.ignoredTypes.remove(at: idx)
            self.rebuildTabContent()
          }
        ),
      ])

      addCard(title: "Regex Rules", subtitle: "Skip plain text matching any active regular expression", rows: [
        makeFilterBlock(
          placeholder: "Regular expression",
          entries: settings.values.regexRules,
          statuses: settings.regexStatuses,
          trimWhitespace: false,
          width: innerW,
          onAdd: { [weak self] entry in
            guard let self, !self.settings.values.regexRules.contains(entry) else { return }
            self.settings.values.regexRules.append(entry)
            self.settings.refreshRuleStatuses()
            self.rebuildTabContent()
          },
          onRemove: { [weak self] idx in
            guard let self, self.settings.values.regexRules.indices.contains(idx) else { return }
            self.settings.values.regexRules.remove(at: idx)
            self.settings.refreshRuleStatuses()
            self.rebuildTabContent()
          }
        ),
      ])
    }

    documentView.frame = NSRect(x: 0, y: 0, width: contentWidth, height: max(y + 12, scrollView.bounds.height))
  }

  private func makeHairline() -> NSView {
    let v = NSView()
    v.wantsLayer = true
    v.layerContentsRedrawPolicy = .never
    v.layer?.backgroundColor = LibraryPalette.border.cgColor
    return v
  }

  private func makeControlRow(title: String, control: NSView, width: CGFloat) -> NSView {
    let row = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
    let label = NSTextField(labelWithString: title)
    label.font = .systemFont(ofSize: 13)
    label.textColor = NSColor.white.withAlphaComponent(0.9)
    let cw = control.frame.width
    let ch = control.frame.height
    label.frame = NSRect(x: 0, y: 5, width: max(0, width - cw - 12), height: 18)
    control.frame = NSRect(x: width - cw, y: floor((28 - ch) / 2), width: cw, height: ch)
    row.addSubview(label)
    row.addSubview(control)
    return row
  }

  private func makeToggleRow(_ title: String, isOn: Bool, width: CGFloat, onToggle: @escaping (Bool) -> Void) -> NSView {
    let toggle = CallbackSwitch(isOn: isOn, onToggle: onToggle)
    toggle.sizeToFit()
    return makeControlRow(title: title, control: toggle, width: width)
  }

  private func makeNumberRow(_ title: String, value: Int, width: CGFloat, onCommit: @escaping (Int) -> Void) -> NSView {
    let box = LayerCardView(fill: LibraryPalette.canvas, border: LibraryPalette.border, cornerRadius: 7)
    box.frame = NSRect(x: 0, y: 0, width: 92, height: 26)
    let field = NumericField(value: value, onCommit: onCommit)
    field.frame = NSRect(x: 8, y: 4, width: 76, height: 18)
    box.addSubview(field)
    return makeControlRow(title: title, control: box, width: width)
  }

  /// Allowlist mode turns the ignore list inside out: the listed apps become the only ones
  /// captured. One stray click on a plain switch (with a list like Passwords and Keychain
  /// Access) silently stopped all capture, so turning it on asks first and names the apps.
  private func toggleAllowListMode(_ enable: Bool) {
    guard enable else {
      settings.values.ignoreAllAppsExceptListed = false
      rebuildTabContent()
      return
    }
    let apps = settings.values.ignoredApps
    let alert = NSAlert()
    if apps.isEmpty {
      alert.messageText = "Add apps to the list first"
      alert.informativeText = "With no apps listed, Orbit would capture nothing."
      alert.addButton(withTitle: "OK")
      alert.runModal()
      rebuildTabContent()
      return
    }
    alert.messageText = "Capture only from the listed apps?"
    alert.informativeText = "Orbit will skip every copy except those made in:\n\n"
      + apps.joined(separator: "\n")
      + "\n\nTo skip only these apps instead, leave this off."
    alert.alertStyle = .warning
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Capture Only These Apps")
    if alert.runModal() == .alertSecondButtonReturn {
      settings.values.ignoreAllAppsExceptListed = true
    }
    rebuildTabContent()
  }

  private func makeWarningRow(_ text: String, width: CGFloat) -> NSView {
    let amber = NSColor(srgbRed: 0.98, green: 0.72, blue: 0.25, alpha: 1)
    let row = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 20))
    let icon = NSImageView()
    let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    icon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(config)
    icon.contentTintColor = amber
    icon.frame = NSRect(x: 0, y: 2, width: 14, height: 14)
    let label = NSTextField(wrappingLabelWithString: text)
    label.font = .systemFont(ofSize: 11.5, weight: .medium)
    label.textColor = amber
    let labelWidth = max(0, width - 20)
    let measured = label.sizeThatFits(NSSize(width: labelWidth, height: .greatestFiniteMagnitude))
    let rowHeight = max(18, ceil(measured.height) + 2)
    label.frame = NSRect(x: 20, y: 1, width: labelWidth, height: rowHeight - 2)
    row.frame.size.height = rowHeight
    row.addSubview(icon)
    row.addSubview(label)
    return row
  }

  private func makeNoticeRow(_ text: String, width: CGFloat) -> NSView {
    let label = NSTextField(wrappingLabelWithString: text)
    label.font = .systemFont(ofSize: 11.5)
    label.textColor = LibraryPalette.accent
    label.frame = NSRect(x: 0, y: 0, width: width, height: 18)
    return label
  }

  private func makeExportRow(
    title: String,
    detail: String,
    url: URL,
    hasCustomOverride: Bool,
    width: CGFloat,
    onReset: @escaping () -> Void,
    onChoose: @escaping () -> Void
  ) -> NSView {
    let row = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 56))
    let chooseBtn = ActionButton(
      title: "Choose…",
      fill: LibraryPalette.selectedFill,
      border: LibraryPalette.selectedBorder,
      cornerRadius: 7
    )
    let revealBtn = ActionButton(
      title: "Reveal",
      textColor: LibraryPalette.subtleText,
      fill: LibraryPalette.canvas,
      border: LibraryPalette.border,
      cornerRadius: 7
    )
    chooseBtn.onPress = onChoose
    revealBtn.onPress = { [weak self] in self?.onRevealFolder(url) }

    var bx = width
    chooseBtn.frame = NSRect(x: bx - 78, y: 15, width: 78, height: 26)
    bx -= 84
    row.addSubview(chooseBtn)

    if hasCustomOverride {
      let resetBtn = ActionButton(
        title: "Reset",
        textColor: LibraryPalette.subtleText,
        fill: LibraryPalette.canvas,
        border: LibraryPalette.border,
        cornerRadius: 7
      )
      resetBtn.onPress = onReset
      resetBtn.frame = NSRect(x: bx - 58, y: 15, width: 58, height: 26)
      bx -= 64
      row.addSubview(resetBtn)
    }

    revealBtn.frame = NSRect(x: bx - 62, y: 15, width: 62, height: 26)
    bx -= 70
    row.addSubview(revealBtn)

    let textW = max(120, bx)
    let titleLabel = NSTextField(labelWithString: title)
    titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
    titleLabel.textColor = NSColor.white.withAlphaComponent(0.92)
    titleLabel.frame = NSRect(x: 0, y: 0, width: textW, height: 18)

    let pathLabel = NSTextField(labelWithString: (url.path as NSString).abbreviatingWithTildeInPath)
    pathLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    pathLabel.textColor = LibraryPalette.accent
    pathLabel.lineBreakMode = .byTruncatingMiddle
    pathLabel.frame = NSRect(x: 0, y: 20, width: textW, height: 17)

    let detailLabel = NSTextField(labelWithString: detail)
    detailLabel.font = .systemFont(ofSize: 11)
    detailLabel.textColor = LibraryPalette.mutedText
    detailLabel.lineBreakMode = .byTruncatingTail
    detailLabel.frame = NSRect(x: 0, y: 39, width: textW, height: 15)

    row.addSubview(titleLabel)
    row.addSubview(pathLabel)
    row.addSubview(detailLabel)
    return row
  }

  private func makeFilterBlock(
    placeholder: String,
    entries: [String],
    statuses: [String: RegexRuleStatus],
    trimWhitespace: Bool = true,
    width: CGFloat,
    onAdd: @escaping (String) -> Void,
    onRemove: @escaping (Int) -> Void
  ) -> NSView {
    let container = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 0))
    var cy: CGFloat = 0

    if entries.isEmpty {
      let empty = NSTextField(labelWithString: "No rules added yet")
      empty.font = .systemFont(ofSize: 12)
      empty.textColor = LibraryPalette.mutedText
      empty.frame = NSRect(x: 0, y: cy, width: width, height: 18)
      container.addSubview(empty)
      cy += 24
    } else {
      for (idx, entry) in entries.enumerated() {
        let pill = LayerCardView(fill: LibraryPalette.canvas, border: LibraryPalette.border, cornerRadius: 7)
        pill.frame = NSRect(x: 0, y: cy, width: width, height: 30)

        let removeBtn = ActionButton(
          title: "",
          symbol: "minus.circle",
          textColor: LibraryPalette.subtleText,
          fill: .clear,
          border: .clear,
          cornerRadius: 4
        )
        removeBtn.frame = NSRect(x: width - 30, y: 3, width: 24, height: 24)
        removeBtn.onPress = { onRemove(idx) }
        pill.addSubview(removeBtn)

        var rightX = width - 36
        if let status = statuses[entry] {
          let badgeText: String
          let badgeColor: NSColor
          switch status {
          case .ok: badgeText = "Active"; badgeColor = NSColor.systemGreen.withAlphaComponent(0.9)
          case .invalid: badgeText = "Invalid"; badgeColor = .systemOrange
          case .tooSlow: badgeText = "Too slow"; badgeColor = .systemOrange
          }
          let statusLabel = NSTextField(labelWithString: badgeText)
          statusLabel.font = .systemFont(ofSize: 11, weight: .medium)
          statusLabel.textColor = badgeColor
          statusLabel.alignment = .right
          statusLabel.frame = NSRect(x: rightX - 64, y: 7, width: 60, height: 16)
          pill.addSubview(statusLabel)
          rightX -= 70
        }

        let entryLabel = NSTextField(labelWithString: entry)
        entryLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        entryLabel.textColor = NSColor.white.withAlphaComponent(0.9)
        entryLabel.lineBreakMode = .byTruncatingMiddle
        entryLabel.frame = NSRect(x: 10, y: 7, width: max(80, rightX - 14), height: 16)
        pill.addSubview(entryLabel)

        container.addSubview(pill)
        cy += 36
      }
    }

    let inputBox = LayerCardView(fill: LibraryPalette.canvas, border: LibraryPalette.border, cornerRadius: 7)
    inputBox.frame = NSRect(x: 0, y: cy, width: max(120, width - 72), height: 30)
    var fieldRef: InputTextField?
    let commit = {
      guard let raw = fieldRef?.stringValue else { return }
      let trimmed = trimWhitespace ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw
      guard !trimmed.isEmpty else { return }
      fieldRef?.stringValue = ""
      onAdd(trimmed)
    }
    let field = InputTextField(placeholder: placeholder, onSubmit: commit)
    fieldRef = field
    field.frame = NSRect(x: 10, y: 6, width: max(100, inputBox.frame.width - 20), height: 18)
    inputBox.addSubview(field)
    container.addSubview(inputBox)

    let addBtn = ActionButton(title: "Add")
    addBtn.frame = NSRect(x: width - 64, y: cy, width: 64, height: 30)
    addBtn.onPress = commit
    container.addSubview(addBtn)

    cy += 32
    container.frame = NSRect(x: 0, y: 0, width: width, height: cy)
    return container
  }

  private func chooseIgnoredApps() {
    let panel = NSOpenPanel()
    panel.title = "Choose Applications to Ignore"
    panel.prompt = "Add"
    panel.allowedContentTypes = [.application]
    panel.allowsMultipleSelection = true
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
    guard panel.runModal() == .OK else { return }
    let bundleIDs = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
    settings.addIgnoredApps(bundleIDs)
    rebuildTabContent()
  }

  private func chooseExportDirectory(isImages: Bool) {
    let panel = NSOpenPanel()
    panel.title = isImages ? "Choose Saved Images Folder" : "Choose Secure Text Export Folder"
    panel.prompt = "Select"
    panel.allowsMultipleSelection = false
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.directoryURL = isImages ? settings.resolvedImageExportDirectory : settings.resolvedSecureTextExportDirectory
    guard panel.runModal() == .OK, let url = panel.url else { return }
    if isImages {
      settings.values.imageExportDirectory = url.path
    } else {
      settings.values.secureTextExportDirectory = url.path
    }
    rebuildTabContent()
  }
}

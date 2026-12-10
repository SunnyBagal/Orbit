import AppKit
import ClipCore
import KeyboardShortcuts
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
  private var window: NSWindow?

  func show(settings: AppSettings) {
    settings.refreshRuleStatuses()
    settings.refreshLoginPreference()
    if window == nil {
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 580, height: 520),
        styleMask: [.titled, .closable, .resizable],
        backing: .buffered, defer: false
      )
      window.title = "Orbit Settings"
      window.contentMinSize = NSSize(width: 500, height: 400)
      window.isReleasedWhenClosed = false
      window.delegate = self
      window.contentView = NSHostingView(rootView: OrbitSettingsView(settings: settings))
      window.center()
      self.window = window
    }
    NSApp.activate()
    window?.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    window?.contentView = nil
    window = nil
  }
}

/// Embedded Settings section rendered inside the Orbit Library window so users can configure
/// shortcuts, hover behavior, retention limits, export destinations, and filters without
/// spawning a separate floating window.
struct OrbitSettingsSectionView: View {
  enum Tab: String, CaseIterable, Identifiable {
    case general = "General"
    case history = "History"
    case exports = "Exports"
    case filters = "Filters"

    var id: String { rawValue }

    var symbol: String {
      switch self {
      case .general: "gearshape"
      case .history: "clock.arrow.circlepath"
      case .exports: "folder"
      case .filters: "line.3.horizontal.decrease.circle"
      }
    }
  }

  @Bindable var settings: AppSettings
  let onRevealFolder: (URL) -> Void
  @State private var selectedTab: Tab = .general

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      // Section header
      HStack(alignment: .center, spacing: 12) {
        VStack(alignment: .leading, spacing: 3) {
          Text("Settings")
            .font(.system(size: 24, weight: .semibold))
            .foregroundStyle(.white)
          Text("Changes apply immediately to clipboard capture, retention, and export folders")
            .font(.system(size: 12.5))
            .foregroundStyle(LibraryTheme.subtleText)
        }
        Spacer()
      }

      // Minimal orbital segmented tab strip
      HStack(spacing: 6) {
        ForEach(Tab.allCases) { tab in
          let active = selectedTab == tab
          Button {
            selectedTab = tab
          } label: {
            HStack(spacing: 6) {
              Image(systemName: tab.symbol)
                .font(.system(size: 12, weight: .medium))
              Text(tab.rawValue)
                .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                .lineLimit(1)
            }
            .foregroundStyle(active ? .white : LibraryTheme.subtleText)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(active ? LibraryTheme.selectedFill : Color.clear)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(active ? LibraryTheme.selectedBorder : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
        Spacer()
      }
      .padding(4)
      .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(LibraryTheme.card))
      .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))

      // Active settings tab content
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          switch selectedTab {
          case .general:
            generalCards
          case .history:
            historyCards
          case .exports:
            exportsCards
          case .filters:
            filtersCards
          }
        }
        .frame(maxWidth: 760, alignment: .leading)
        .padding(.bottom, 20)
      }
    }
    .onAppear {
      settings.refreshRuleStatuses()
      settings.refreshLoginPreference()
    }
  }

  private var generalCards: some View {
    VStack(alignment: .leading, spacing: 14) {
      settingsCard(title: "Keyboard", subtitle: "Global shortcut and default paste formatting") {
        settingRow(title: "Open history") {
          KeyboardShortcuts.Recorder("", name: settings.shortcutName) { shortcut in
            settings.handleRecordedShortcut(shortcut)
          }
          .labelsHidden()
          .fixedSize()
        }
        if let notice = settings.shortcutNotice {
          noticeText(notice)
        }
        cardDivider
        settingToggle("Paste as plain text by default", isOn: $settings.values.plainTextDefault)
      }

      settingsCard(title: "Notch Hover", subtitle: "Open the notch panels by resting the pointer at the top edge") {
        settingToggle("Open on hover on displays with a notch", isOn: $settings.hoverOnNotchedDisplay)
        cardDivider
        settingToggle("Open on hover on displays without a notch", isOn: $settings.hoverOnUnnotchedDisplay)
        cardDivider
        settingNumberRow("Hover dwell (ms)", value: $settings.values.hoverDwellMilliseconds)
      }

      settingsCard(title: "Startup", subtitle: "Keep Orbit capturing in the menu bar when you sign in") {
        settingToggle(
          "Launch at login",
          isOn: Binding(
            get: { settings.values.launchAtLogin },
            set: settings.setLaunchAtLogin
          )
        )
        if let notice = settings.loginNotice {
          noticeText(notice)
        }
      }
    }
  }

  private var historyCards: some View {
    VStack(alignment: .leading, spacing: 14) {
      settingsCard(title: "Retention Limits", subtitle: "Pinned clips are always kept regardless of limits") {
        settingNumberRow("Unpinned items to keep", value: $settings.values.historyLimit)
        cardDivider
        settingNumberRow(
          "Disk budget (MB)",
          value: $settings.values.diskBudgetMB,
          help: "Minimum \(AppSettings.Values.minimumDiskBudgetMB) MB."
        )
        cardDivider
        settingToggle(
          "Expire older unpinned items",
          isOn: Binding(
            get: { settings.values.expireAfterDays != nil },
            set: { settings.values.expireAfterDays = $0 ? 30 : nil }
          )
        )
        if settings.values.expireAfterDays != nil {
          cardDivider
          settingNumberRow(
            "Keep items for (days)",
            value: Binding(
              get: { settings.values.expireAfterDays ?? 30 },
              set: { settings.values.expireAfterDays = $0 }
            )
          )
        }
      }

      settingsCard(title: "Privacy", subtitle: "Control how clipboard history is persisted on disk") {
        settingToggle("Clear all history when quitting", isOn: $settings.values.clearOnQuit)
        cardDivider
        settingToggle("Exclude clipboard history from Time Machine", isOn: $settings.values.excludeFromBackup)
        if let notice = settings.storageNotice {
          noticeText(notice)
        }
      }
    }
  }

  private var exportsCards: some View {
    VStack(alignment: .leading, spacing: 14) {
      settingsCard(
        title: "Quick Save Destinations",
        subtitle: "One-click exports write texts to a private 0700 Orbit subfolder and images directly to your chosen folder"
      ) {
        exportRow(
          title: "Secure text (.txt) folder",
          detail: "Orbit saves 0600 files inside Orbit Secure Texts/ (no Spotlight, no Time Machine)",
          url: settings.resolvedSecureTextExportDirectory,
          hasCustomOverride: settings.values.secureTextExportDirectory != nil,
          onReset: { settings.values.secureTextExportDirectory = nil },
          onChoose: { chooseExportDirectory(isImages: false) }
        )
        cardDivider
        exportRow(
          title: "Saved images folder",
          detail: "Defaults to your macOS Screenshots location or Desktop",
          url: settings.resolvedImageExportDirectory,
          hasCustomOverride: settings.values.imageExportDirectory != nil,
          onReset: { settings.values.imageExportDirectory = nil },
          onChoose: { chooseExportDirectory(isImages: true) }
        )
      }
    }
  }

  private var filtersCards: some View {
    VStack(alignment: .leading, spacing: 14) {
      settingsCard(title: "Applications", subtitle: "Skip sensitive apps or capture only from an allowlist") {
        settingToggle("Ignore all apps except those listed", isOn: allowListBinding)
        if settings.values.ignoreAllAppsExceptListed {
          Label(
            "Orbit captures only from the apps below. Copies from every other app are skipped.",
            systemImage: "exclamationmark.triangle.fill"
          )
          .font(.system(size: 11.5, weight: .medium))
          .foregroundStyle(Color(red: 0.98, green: 0.72, blue: 0.25))
        }
        cardDivider
        EmbeddedFilterList(fieldLabel: "App bundle identifier", entries: $settings.values.ignoredApps)
        HStack {
          Spacer()
          Button("Choose App…", action: chooseIgnoredApps)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LibraryTheme.cardElevated))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
            .buttonStyle(.plain)
        }
      }

      settingsCard(title: "Ignored Pasteboard Types", subtitle: "UTI types that Orbit will ignore during capture") {
        EmbeddedFilterList(fieldLabel: "Pasteboard type", entries: $settings.values.ignoredTypes)
      }

      settingsCard(title: "Regex Rules", subtitle: "Skip plain text matching any active regular expression") {
        EmbeddedFilterList(
          fieldLabel: "Regular expression",
          entries: $settings.values.regexRules,
          trimWhitespace: false,
          statuses: settings.regexStatuses
        )
      }
    }
  }

  private func settingsCard<Content: View>(
    title: String,
    subtitle: String,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(.white)
        Text(subtitle)
          .font(.system(size: 11.5))
          .foregroundStyle(LibraryTheme.mutedText)
      }
      VStack(alignment: .leading, spacing: 10) {
        content()
      }
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LibraryTheme.card))
    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
  }

  private var cardDivider: some View {
    Rectangle()
      .fill(LibraryTheme.border)
      .frame(height: 1)
  }

  private func settingRow<Control: View>(title: String, @ViewBuilder control: () -> Control) -> some View {
    HStack(spacing: 12) {
      Text(title)
        .font(.system(size: 13))
        .foregroundStyle(.white.opacity(0.9))
      Spacer()
      control()
    }
  }

  /// Allowlist mode turns the ignore list inside out: the listed apps become the only ones
  /// captured. One stray click on a plain switch (with a list like Passwords and Keychain
  /// Access) silently stopped all capture, so turning it on asks first and names the apps.
  private var allowListBinding: Binding<Bool> {
    Binding(
      get: { settings.values.ignoreAllAppsExceptListed },
      set: { enable in
        guard enable else {
          settings.values.ignoreAllAppsExceptListed = false
          return
        }
        let apps = settings.values.ignoredApps
        let alert = NSAlert()
        if apps.isEmpty {
          alert.messageText = "Add apps to the list first"
          alert.informativeText = "With no apps listed, Orbit would capture nothing."
          alert.addButton(withTitle: "OK")
          alert.runModal()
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
      }
    )
  }

  private func settingToggle(_ title: String, isOn: Binding<Bool>) -> some View {
    HStack(spacing: 12) {
      Text(title)
        .font(.system(size: 13))
        .foregroundStyle(.white.opacity(0.9))
      Spacer()
      Toggle("", isOn: isOn)
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
    }
  }

  private func settingNumberRow(_ title: String, value: Binding<Int>, help: String? = nil) -> some View {
    HStack(spacing: 12) {
      Text(title)
        .font(.system(size: 13))
        .foregroundStyle(.white.opacity(0.9))
      Spacer()
      TextField("", value: value, format: .number)
        .textFieldStyle(.plain)
        .font(.system(size: 13, design: .monospaced))
        .foregroundStyle(.white)
        .multilineTextAlignment(.trailing)
        .frame(width: 92)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LibraryTheme.canvas))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
        .help(help ?? "")
    }
  }

  private func noticeText(_ text: String) -> some View {
    Text(text)
      .font(.system(size: 11.5))
      .foregroundStyle(LibraryTheme.accent)
  }

  private func exportRow(
    title: String,
    detail: String,
    url: URL,
    hasCustomOverride: Bool,
    onReset: @escaping () -> Void,
    onChoose: @escaping () -> Void
  ) -> some View {
    HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 3) {
        Text(title)
          .font(.system(size: 13, weight: .medium))
          .foregroundStyle(.white.opacity(0.92))
        Text((url.path as NSString).abbreviatingWithTildeInPath)
          .font(.system(size: 12, design: .monospaced))
          .foregroundStyle(LibraryTheme.accent)
          .lineLimit(1)
          .truncationMode(.middle)
        Text(detail)
          .font(.system(size: 11))
          .foregroundStyle(LibraryTheme.mutedText)
      }
      Spacer(minLength: 8)
      HStack(spacing: 6) {
        Button("Reveal") { onRevealFolder(url) }
          .font(.system(size: 12))
          .foregroundStyle(LibraryTheme.subtleText)
          .padding(.horizontal, 9)
          .padding(.vertical, 5)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LibraryTheme.canvas))
          .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
          .buttonStyle(.plain)
        if hasCustomOverride {
          Button("Reset", action: onReset)
            .font(.system(size: 12))
            .foregroundStyle(LibraryTheme.subtleText)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LibraryTheme.canvas))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
            .buttonStyle(.plain)
        }
        Button("Choose…", action: onChoose)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(.white)
          .padding(.horizontal, 11)
          .padding(.vertical, 5)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LibraryTheme.selectedFill))
          .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(LibraryTheme.selectedBorder, lineWidth: 1))
          .buttonStyle(.plain)
      }
    }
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
  }
}

private struct EmbeddedFilterList: View {
  let fieldLabel: String
  @Binding var entries: [String]
  var trimWhitespace = true
  var statuses: [String: RegexRuleStatus] = [:]
  @State private var draft = ""

  private var newEntry: String {
    trimWhitespace ? draft.trimmingCharacters(in: .whitespacesAndNewlines) : draft
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if entries.isEmpty {
        Text("No rules added yet")
          .font(.system(size: 12))
          .foregroundStyle(LibraryTheme.mutedText)
      } else {
        ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
          HStack(spacing: 8) {
            Text(entry)
              .font(.system(size: 12, design: .monospaced))
              .foregroundStyle(.white.opacity(0.9))
              .lineLimit(1)
              .truncationMode(.middle)
              .help(entry)
            Spacer()
            switch statuses[entry] {
            case .ok?:
              Text("Active")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.green.opacity(0.85))
            case .invalid?:
              ruleWarning("Invalid")
            case .tooSlow?:
              ruleWarning("Too slow")
            case nil:
              EmptyView()
            }
            Button {
              entries.remove(at: index)
            } label: {
              Image(systemName: "minus.circle")
                .font(.system(size: 13))
                .foregroundStyle(LibraryTheme.subtleText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(entry)")
          }
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LibraryTheme.canvas))
          .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
        }
      }

      HStack(spacing: 8) {
        TextField(fieldLabel, text: $draft)
          .textFieldStyle(.plain)
          .font(.system(size: 12.5, design: .monospaced))
          .foregroundStyle(.white)
          .padding(.horizontal, 10)
          .padding(.vertical, 6)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LibraryTheme.canvas))
          .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
          .onSubmit(add)

        Button("Add", action: add)
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(newEntry.isEmpty || entries.contains(newEntry) ? LibraryTheme.mutedText : .white)
          .padding(.horizontal, 12)
          .padding(.vertical, 6)
          .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LibraryTheme.cardElevated))
          .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(LibraryTheme.border, lineWidth: 1))
          .buttonStyle(.plain)
          .disabled(newEntry.isEmpty || entries.contains(newEntry))
      }
    }
  }

  private func ruleWarning(_ title: LocalizedStringKey) -> some View {
    Label(title, systemImage: "exclamationmark.triangle")
      .font(.system(size: 11, weight: .medium))
      .foregroundStyle(.orange)
  }

  private func add() {
    let entry = newEntry
    guard !entry.isEmpty, !entries.contains(entry) else { return }
    entries.append(entry)
    draft = ""
  }
}

private struct OrbitSettingsView: View {
  @Bindable var settings: AppSettings

  var body: some View {
    OrbitSettingsSectionView(settings: settings, onRevealFolder: { url in
      if FileManager.default.fileExists(atPath: url.path) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
      } else {
        NSWorkspace.shared.open(url.deletingLastPathComponent())
      }
    })
    .padding(20)
    .background(LibraryTheme.canvas)
    .preferredColorScheme(.dark)
    .frame(minWidth: 500, minHeight: 400)
  }
}

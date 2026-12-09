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

private struct OrbitSettingsView: View {
  @Bindable var settings: AppSettings

  var body: some View {
    TabView {
      general
        .tabItem { Label("General", systemImage: "gearshape") }
      history
        .tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
      filters
        .tabItem { Label("Filters", systemImage: "line.3.horizontal.decrease.circle") }
    }
    .padding(16)
    .frame(minWidth: 500, minHeight: 400)
  }

  private var general: some View {
    Form {
      Section("Keyboard") {
        KeyboardShortcuts.Recorder("Open history", name: settings.shortcutName) { shortcut in
          settings.handleRecordedShortcut(shortcut)
        }
        if let notice = settings.shortcutNotice {
          Text(notice).font(.callout).foregroundStyle(.secondary)
        }
        Toggle("Paste as plain text by default", isOn: $settings.values.plainTextDefault)
      }
      Section("Hover") {
        Toggle("Open on hover on displays with a notch", isOn: $settings.hoverOnNotchedDisplay)
        Toggle("Open on hover on displays without a notch", isOn: $settings.hoverOnUnnotchedDisplay)
        TextField("Hover dwell (ms)", value: $settings.values.hoverDwellMilliseconds, format: .number)
      }
      Section("Startup") {
        Toggle("Launch at login", isOn: Binding(
          get: { settings.values.launchAtLogin }, set: settings.setLaunchAtLogin
        ))
        if let notice = settings.loginNotice {
          Text(notice).font(.callout).foregroundStyle(.secondary)
        }
      }
    }
    .formStyle(.grouped)
  }

  private var history: some View {
    Form {
      Section("Limits") {
        TextField("Unpinned items to keep", value: $settings.values.historyLimit, format: .number)
        TextField("Disk budget (MB)", value: $settings.values.diskBudgetMB, format: .number)
          .help("Minimum \(AppSettings.Values.minimumDiskBudgetMB) MB.")
        Toggle("Expire older unpinned items", isOn: Binding(
          get: { settings.values.expireAfterDays != nil },
          set: { settings.values.expireAfterDays = $0 ? 30 : nil }
        ))
        if settings.values.expireAfterDays != nil {
          TextField("Keep items for (days)", value: Binding(
            get: { settings.values.expireAfterDays ?? 30 },
            set: { settings.values.expireAfterDays = $0 }
          ), format: .number)
        }
      }
      Section("Privacy") {
        Toggle("Clear all history when quitting", isOn: $settings.values.clearOnQuit)
        Toggle("Exclude clipboard history from Time Machine", isOn: $settings.values.excludeFromBackup)
        if let notice = settings.storageNotice {
          Text(notice).font(.callout).foregroundStyle(.secondary)
        }
      }
      Section("Exports") {
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text("Secure text (.txt) folder")
            Text(abbreviatedPath(settings.resolvedSecureTextExportDirectory))
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
          Spacer()
          if settings.values.secureTextExportDirectory != nil {
            Button("Reset") { settings.values.secureTextExportDirectory = nil }
          }
          Button("Choose…") { chooseExportDirectory(isImages: false) }
        }
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text("Saved images folder")
            Text(abbreviatedPath(settings.resolvedImageExportDirectory))
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
          }
          Spacer()
          if settings.values.imageExportDirectory != nil {
            Button("Reset") { settings.values.imageExportDirectory = nil }
          }
          Button("Choose…") { chooseExportDirectory(isImages: true) }
        }
      }
    }
    .formStyle(.grouped)
  }

  private var filters: some View {
    Form {
      Section("Apps") {
        Toggle("Ignore all apps except those listed", isOn: $settings.values.ignoreAllAppsExceptListed)
        FilterList(fieldLabel: "App bundle identifier", entries: $settings.values.ignoredApps)
        Button("Choose App…", action: chooseIgnoredApps)
      }
      Section("Ignored pasteboard types") {
        FilterList(fieldLabel: "Pasteboard type", entries: $settings.values.ignoredTypes)
      }
      Section("Regex rules") {
        FilterList(fieldLabel: "Regular expression", entries: $settings.values.regexRules,
                   trimWhitespace: false, statuses: settings.regexStatuses)
      }
    }
    .formStyle(.grouped)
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

  private func abbreviatedPath(_ url: URL) -> String {
    (url.path as NSString).abbreviatingWithTildeInPath
  }
}

private struct FilterList: View {
  let fieldLabel: String
  @Binding var entries: [String]
  var trimWhitespace = true
  var statuses: [String: RegexRuleStatus] = [:]
  @State private var draft = ""

  private var newEntry: String {
    trimWhitespace ? draft.trimmingCharacters(in: .whitespacesAndNewlines) : draft
  }

  var body: some View {
    ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
      HStack {
        Text(entry).font(.system(.body, design: .monospaced))
          .lineLimit(2).help(entry)
        Spacer()
        switch statuses[entry] {
        case .ok?: Text("Active").foregroundStyle(.secondary)
        case .invalid?: ruleWarning("Invalid")
        case .tooSlow?: ruleWarning("Too slow")
        case nil: EmptyView()
        }
        Button {
          entries.remove(at: index)
        } label: {
          Image(systemName: "minus.circle")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Remove \(entry)")
      }
    }
    HStack {
      TextField(fieldLabel, text: $draft).onSubmit(add)
      Button("Add", action: add).disabled(newEntry.isEmpty || entries.contains(newEntry))
    }
  }

  private func ruleWarning(_ title: LocalizedStringKey) -> some View {
    Label(title, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
  }

  private func add() {
    let entry = newEntry
    guard !entry.isEmpty, !entries.contains(entry) else { return }
    entries.append(entry)
    draft = ""
  }
}

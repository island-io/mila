import SwiftUI
import AppKit

/// Settings → After meetings → Obsidian: writes each finished recording into
/// a vault as a note.
struct ObsidianRows: View {
    @EnvironmentObject private var settings: ObsidianVaultSettings
    @EnvironmentObject private var store: RecordingStore
    @EnvironmentObject private var exporter: ObsidianExporter

    @State private var lastError: String?
    @State private var backfillResult: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSwitchRow(icon: .folder,
                              title: "Obsidian",
                              detail: "A note in your vault with the summary and action items",
                              showsLine: !settings.enabled,
                              isOn: $settings.enabled)
                .accessibilityIdentifier("obsidian.enabled.toggle")
            if settings.enabled {
                options
                    .padding(.leading, 46)
                    .padding(.bottom, 14)
                SettingsLine()
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(settings.vaultURL.map(displayPath) ?? "Choose your vault to start")
                    .font(Theme.small)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if settings.vaultURL != nil {
                    Button("Show") { revealInFinder() }
                        .buttonStyle(.milaPlain)
                        .accessibilityLabel("Show the vault in Finder")
                    Button("Remove") { settings.clearVault() }
                        .buttonStyle(.milaPlain)
                        .accessibilityLabel("Remove the vault")
                        .accessibilityIdentifier("obsidian.clear.button")
                }
                Button(settings.vaultURL == nil ? "Choose" : "Change") { chooseFolder() }
                    .buttonStyle(.milaNormal)
                    .accessibilityIdentifier("obsidian.chooseFolder.button")
            }
            if settings.vaultURL != nil {
                HStack(spacing: 8) {
                    MilaTextField("Folder inside the vault, or leave empty", text: $settings.subfolder)
                        .accessibilityIdentifier("obsidian.subfolder.field")
                    Button("Browse") { browseSubfolder() }.buttonStyle(.milaNormal)
                }
                HStack(spacing: 10) {
                    Button("Add older recordings") { syncExisting() }
                        .buttonStyle(.milaNormal)
                        .accessibilityIdentifier("obsidian.backfill.button")
                    SettingsNote(backfillResult ?? "Notes that already exist are replaced.")
                }
            }
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Also save to Git").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
                    SettingsNote("Commits and pushes after every note. The vault must already be a Git repository that can push without a password.")
                }
                Spacer(minLength: 8)
                Toggle("Also save to Git", isOn: $settings.gitSyncEnabled)
                    .toggleStyle(MilaSwitchStyle())
                    .labelsHidden()
                    .accessibilityIdentifier("obsidian.gitSync.toggle")
            }
            if settings.gitSyncEnabled {
                SettingsField(label: "Branch") {
                    MilaTextField("main", text: $settings.gitBranch, width: 200)
                        .accessibilityLabel("Branch")
                        .accessibilityIdentifier("obsidian.gitBranch.field")
                }
                if let error = settings.lastSyncError { SettingsWarning("The last push failed: \(error)") }
            }
            if settings.lastResolutionWasStale {
                SettingsWarning("Your vault was moved or renamed. Mila found it again. If notes stop appearing, choose the vault once more.")
            }
            if let lastError { SettingsWarning(lastError) }
        }
    }

    private func displayPath(_ url: URL) -> String {
        let home = NSHomeDirectory()
        let path = url.path
        if path.hasPrefix(home) { return "~" + path.dropFirst(home.count) }
        return path
    }

    private func chooseFolder() {
        lastError = nil
        let panel = NSOpenPanel()
        panel.title = "Choose your Obsidian vault folder"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = settings.vaultURL
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard settings.setVault(url) else {
            lastError = "Mila couldn't keep access to that folder. Some network and cloud folders don't allow it. Choose another."
            return
        }
    }

    private func revealInFinder() {
        guard let url = settings.vaultURL else { return }
        // Open the vault directory itself, matching `StorageSettingsPage`:
        // `activateFileViewerSelecting([url])` highlights the folder inside its
        // parent, but for a folder target the user wants to step _into_ it.
        NSWorkspace.shared.open(url)
    }

    /// Backfill: write every non-trashed recording that has content into the
    /// vault. `exportAll` skips empty ones and kicks a single git sync.
    private func syncExisting() {
        lastError = nil
        let recordings = store.recordings.filter { !$0.isTrashed }
        let count = exporter.exportAll(recordings)
        backfillResult = count == 0
            ? "There is nothing to add."
            : "Added \(count) note\(count == 1 ? "" : "s")."
    }

    /// Pick the destination subfolder with a folder panel constrained to the
    /// vault. Stores the path RELATIVE to the vault (blank when the vault root
    /// is chosen); rejects a folder outside the vault.
    private func browseSubfolder() {
        guard let vault = settings.vaultURL else { return }
        lastError = nil
        let panel = NSOpenPanel()
        panel.title = "Choose a subfolder inside the vault"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = settings.destinationDirectory ?? vault
        guard panel.runModal() == .OK, let chosen = panel.url else { return }

        // Resolve symlinks on both sides so an NSOpenPanel path (which can be
        // /private-prefixed) compares cleanly against the bookmark-resolved
        // vault URL.
        let vaultPath = vault.resolvingSymlinksInPath().path
        let chosenPath = chosen.resolvingSymlinksInPath().path
        if chosenPath == vaultPath {
            settings.subfolder = ""
            return
        }
        let prefix = vaultPath.hasSuffix("/") ? vaultPath : vaultPath + "/"
        guard chosenPath.hasPrefix(prefix) else {
            lastError = "Choose a folder inside the vault (\(vault.lastPathComponent))."
            return
        }
        settings.subfolder = String(chosenPath.dropFirst(prefix.count))
    }
}

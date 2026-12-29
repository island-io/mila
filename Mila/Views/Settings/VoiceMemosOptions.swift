import SwiftUI
import AppKit

/// Which Voice Memos folders Mila imports, shown under the switch in
/// Settings → Recording.
struct VoiceMemosOptions: View {
    @EnvironmentObject private var settings: VoiceMemosSettings
    @EnvironmentObject private var importer: VoiceMemosImporter
    @EnvironmentObject private var store: RecordingStore

    @State private var folders: [VoiceMemosLibrary.Folder] = []
    @State private var unfiledCount = 0
    @State private var loadError: String?
    @State private var isLoading = false

    /// Folder ids (a `ZFOLDER.ZUUID`, or `unfiledPreviewID` for the unfiled
    /// bucket) the user expanded to preview contents (issue #57, part 2).
    @State private var expandedFolderIDs: Set<String> = []
    /// Cached preview memos per folder id — the first `previewLimit` titles,
    /// loaded lazily on expand so the user can review a folder WITHOUT syncing.
    @State private var previews: [String: [VoiceMemosLibrary.Memo]] = [:]
    /// Folder ids with a preview load in flight (drives the row's spinner).
    @State private var loadingPreviews: Set<String> = []
    /// Folder ids whose last preview load FAILED. Tracked separately from
    /// `previews` so a read error isn't cached as an empty folder (which would
    /// suppress retries and show a false "No recordings"); re-expanding retries.
    @State private var previewErrors: Set<String> = []
    /// Bumped on every `loadFolders` (rescan / settings change). Async folder
    /// and preview loads capture the current value and drop their results if a
    /// newer load has started since, so a stale `Task` can't clobber fresh state.
    @State private var loadGeneration = 0
    /// Set when de-selecting a folder that still has imported recordings, to
    /// drive the "remove its recordings?" confirmation (issue #57, part 1).
    @State private var pendingCleanup: PendingCleanup?

    /// Stable key for the unfiled bucket in the preview/expansion dictionaries
    /// (it has no real folder UUID). Reuses the same sentinel the importer
    /// stamps onto unfiled imports so the two never disagree.
    private var unfiledPreviewID: String { Recording.voiceMemoUnfiledFolderID }

    /// Cap on how many memo titles a preview loads/shows — enough to review a
    /// folder without reading/rendering thousands of rows.
    private let previewLimit = 50

    private struct PendingCleanup: Identifiable {
        let folderID: String
        let name: String
        let count: Int
        var id: String { folderID }
    }

    /// Reader over the folder the user granted (falling back to the standard
    /// location, which is what a legacy Full-Disk-Access user already sees).
    private var library: VoiceMemosLibrary {
        VoiceMemosLibrary(recordingsDirectory: settings.grantedFolderURL
                          ?? VoiceMemosLibrary.defaultRecordingsDirectory)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch library.availability {
            case .available:
                folderList
                startDate
                status
            case .databaseMissing:
                // The folder can be read but has no library: iCloud is off,
                // or it is the wrong folder.
                SettingsWarning(text: "No Voice Memos on this Mac. Turn on Voice Memos in iCloud on your iPhone and this Mac.") {
                    Button("Look again") { Task { await loadFolders() } }.buttonStyle(.milaNormal)
                }
            case .accessDenied:
                SettingsWarning(text: loadError ?? "Mila needs your permission to read the Voice Memos folder. It gets that one folder, not the whole disk.") {
                    Button("Give access") { grantAccess() }.buttonStyle(.milaNormal)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: settings.grantedFolderURL?.path ?? "") { await loadFolders() }
        .confirmationDialog(
            "Remove imported recordings?",
            isPresented: Binding(
                get: { pendingCleanup != nil },
                set: { if !$0 { pendingCleanup = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingCleanup
        ) { cleanup in
            Button("Move \(cleanup.count) to Trash", role: .destructive) {
                store.softDeleteVoiceMemos(fromFolderID: cleanup.folderID)
                pendingCleanup = nil
            }
            Button("Keep them", role: .cancel) { pendingCleanup = nil }
        } message: { cleanup in
            Text("\(cleanup.count) recording\(cleanup.count == 1 ? "" : "s") came from “\(cleanup.name)”. You can restore them from the Trash.")
        }
    }

    /// Run the folder-grant open panel, pre-pointed at the standard Voice
    /// Memos location, and persist the resulting security-scoped bookmark.
    private func grantAccess() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = VoiceMemosSettings.suggestedFolder
        panel.message = "Grant Mila access to your iPhone Voice Memos recordings folder."
        panel.prompt = "Grant Access"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if settings.grantFolder(url) {
            Task { await loadFolders() }
            importer.rescan()
        } else {
            loadError = "Couldn't save access to that folder. Please try again."
        }
    }

    // MARK: Folders

    private var folderList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Folders to import").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.ink)
                Spacer()
                Button("Look for new recordings") {
                    Task { await loadFolders() }
                    importer.rescan()
                }
                .buttonStyle(.milaPlain)
                .disabled(isLoading || importer.isSyncing)
            }
            if let loadError { SettingsWarning(loadError) }
            // Bounded: someone may have hundreds of folders.
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    folderGroup(id: unfiledPreviewID, name: "No folder", count: unfiledCount,
                                icon: .tray, isUnfiled: true)
                    ForEach(folders) { folder in
                        folderGroup(id: folder.uuid, name: folder.name, count: folder.count,
                                    icon: .folder, isUnfiled: false)
                    }
                }
            }
            .frame(height: min(220, CGFloat(folders.count + 1) * 40 + (expandedFolderIDs.isEmpty ? 0 : 140)))
            .groupedList()
            if !settings.hasSelection {
                SettingsNote("Choose at least one folder.")
            }
        }
    }

    @ViewBuilder
    private func folderGroup(id: String, name: String, count: Int, icon: MilaIcon, isUnfiled: Bool) -> some View {
        let isOpen = expandedFolderIDs.contains(id)
        HStack(spacing: 8) {
            Button { toggleExpand(id: id, isUnfiled: isUnfiled) } label: {
                MilaIcon.right.view(size: 13)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .foregroundStyle(Theme.muted)
                    .frame(width: 18, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Kept as a space for an empty folder, so the rows line up.
            .disabled(count == 0)
            .opacity(count == 0 ? 0 : 1)
            .accessibilityLabel(isOpen ? "Hide recordings in \(name)" : "Show recordings in \(name)")
            icon.view(size: 16).foregroundStyle(Theme.muted)
            Text(name).font(Theme.text).foregroundStyle(Theme.ink).lineLimit(1)
            Spacer(minLength: 8)
            Text("\(count)").font(Theme.small).monospacedDigit().foregroundStyle(Theme.muted)
            Toggle(name, isOn: selectionBinding(folderID: id, isUnfiled: isUnfiled, displayName: name))
                .toggleStyle(MilaSwitchStyle())
                .labelsHidden()
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .overlay(alignment: .bottom) { SettingsLine() }

        if isOpen { previewRows(for: id, total: count) }
    }

    @ViewBuilder
    private func previewRows(for id: String, total: Int) -> some View {
        Group {
            if loadingPreviews.contains(id) {
                ProgressView().controlSize(.small)
            } else if previewErrors.contains(id) {
                Text("Mila couldn't read these. Close and open the folder to try again.")
            } else if let memos = previews[id] {
                ForEach(memos) { memo in
                    HStack {
                        Text(memo.title).lineLimit(1)
                        Spacer()
                        Text(memo.date, format: .dateTime.month().day().year())
                    }
                }
                if total > memos.count { Text("and \(total - memos.count) more") }
            }
        }
        .font(Theme.small)
        .foregroundStyle(Theme.muted)
        .padding(.leading, 62)
        .padding(.trailing, 12)
        .padding(.vertical, 4)
    }

    // MARK: Date and status

    private var startDate: some View {
        HStack(spacing: 10) {
            Text("Only recordings after").font(Theme.text).foregroundStyle(Theme.ink)
            DatePicker("Only recordings after", selection: $settings.startDate, in: ...Date(),
                       displayedComponents: .date)
                .datePickerStyle(.field)
                .labelsHidden()
                .fixedSize()
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var status: some View {
        if importer.isSyncing {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                SettingsNote("Importing")
            }
        } else if let error = importer.lastError {
            SettingsWarning(error)
        } else if let date = importer.lastSyncDate {
            SettingsNote("Last checked \(date.formatted(date: .abbreviated, time: .shortened)), \(importer.totalImported) imported since Mila opened."
                         + (lastScanDetail.map { " " + $0 } ?? ""))
        }
    }

    /// Toggle a folder's inline preview, lazily loading its memo titles the
    /// first time it's expanded.
    private func toggleExpand(id: String, isUnfiled: Bool) {
        if expandedFolderIDs.contains(id) {
            expandedFolderIDs.remove(id)
        } else {
            expandedFolderIDs.insert(id)
            loadPreview(id: id, isUnfiled: isUnfiled)
        }
    }

    /// Read a folder's memo titles off the main actor and cache them. Reuses
    /// the read-only library reader — no import, no queueing.
    private func loadPreview(id: String, isUnfiled: Bool) {
        // Don't start a preview while a folder refresh is in flight — it would
        // capture the refresh's generation and cache a snapshot the refresh's
        // own end-of-load pass would then suppress. `loadFolders` re-loads
        // previews for expanded folders once the refresh finishes.
        guard !isLoading, previews[id] == nil, !loadingPreviews.contains(id) else { return }
        loadingPreviews.insert(id)
        previewErrors.remove(id)
        let lib = library
        let limit = previewLimit
        let gen = loadGeneration
        Task {
            let loaded: [VoiceMemosLibrary.Memo]?
            do {
                loaded = try await Task.detached(priority: .userInitiated) {
                    let memos = try lib.recordings(
                        folderUUIDs: isUnfiled ? [] : [id],
                        includeUnfiled: isUnfiled)
                    return Array(memos.sorted { $0.date > $1.date }.prefix(limit))
                }.value
            } catch {
                loaded = nil
            }
            // Drop stale results: a rescan/settings change started a newer load.
            guard gen == loadGeneration else { return }
            loadingPreviews.remove(id)
            if let loaded {
                previews[id] = loaded
            } else {
                // Don't cache the failure as an empty folder — flag it so the
                // row shows a retryable error instead of a false "No recordings".
                previewErrors.insert(id)
            }
        }
    }

    /// One-line "why were some skipped" summary of the most recent scan, or
    /// nil when nothing was skipped.
    private var lastScanDetail: String? {
        let s = importer.lastSummary
        var parts: [String] = []
        if s.failedImport > 0 { parts.append("\(s.failedImport) failed to import") }
        if s.skippedOlder > 0 { parts.append("\(s.skippedOlder) before start date") }
        if s.skippedMissing > 0 { parts.append("\(s.skippedMissing) not downloaded from iCloud yet") }
        if s.skippedShort > 0 { parts.append("\(s.skippedShort) too short") }
        if s.skippedComposition > 0 { parts.append("\(s.skippedComposition) multi-take") }
        guard !parts.isEmpty else { return nil }
        return "Left out: " + parts.joined(separator: ", ") + "."
    }

    /// Selection toggle for a folder (or the unfiled bucket). Turning it OFF
    /// stops future imports immediately, then — if that folder already
    /// imported recordings — arms the cleanup confirmation so de-selecting can
    /// actually reverse the sync (issue #57, part 1).
    private func selectionBinding(folderID: String,
                                  isUnfiled: Bool,
                                  displayName: String) -> Binding<Bool> {
        Binding(
            get: {
                isUnfiled ? settings.includeUnfiled : settings.selectedFolderUUIDs.contains(folderID)
            },
            set: { newValue in
                if newValue {
                    if isUnfiled { settings.includeUnfiled = true }
                    else { settings.setFolder(folderID, selected: true) }
                    return
                }
                // De-selecting: stop future imports right away.
                if isUnfiled { settings.includeUnfiled = false }
                else { settings.setFolder(folderID, selected: false) }
                // Then offer to remove what this folder already imported. The
                // cleanup keys on the recorded origin (a real ZUUID, or the
                // unfiled sentinel), independent of this display name.
                let cleanupID = isUnfiled ? Recording.voiceMemoUnfiledFolderID : folderID
                let matches = store.voiceMemoRecordings(fromFolderID: cleanupID).count
                if matches > 0 {
                    pendingCleanup = PendingCleanup(folderID: cleanupID,
                                                    name: displayName,
                                                    count: matches)
                }
            }
        )
    }

    private func loadFolders() async {
        loadGeneration &+= 1
        let gen = loadGeneration
        isLoading = true
        loadError = nil
        // Drop cached previews so a rescan reflects the current library; keep
        // the user's expansion choices and re-load previews for what's open.
        // Also clear in-flight/error preview state so a rescan can re-load a
        // folder that was previously loading or had failed.
        previews.removeAll()
        loadingPreviews.removeAll()
        previewErrors.removeAll()
        let lib = library
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                (folders: try lib.folders(), unfiled: try lib.unfiledCount())
            }.value
            // A newer load started while this one was in flight — drop stale
            // results and let that newer load own `isLoading`.
            guard gen == loadGeneration else { return }
            folders = loaded.folders
            unfiledCount = loaded.unfiled
            // Clear `isLoading` BEFORE kicking off preview loads: `loadPreview`
            // refuses to start while a refresh is in flight (so a user expand
            // mid-refresh can't cache a snapshot the refresh would then suppress),
            // and this end-of-refresh pass is what loads previews for open folders.
            isLoading = false
            for id in expandedFolderIDs {
                loadPreview(id: id, isUnfiled: id == unfiledPreviewID)
            }
        } catch {
            guard gen == loadGeneration else { return }
            // Drop stale data so a failed refresh can't leave the user
            // interacting with folder choices that no longer reflect the DB.
            folders = []
            unfiledCount = 0
            loadError = error.localizedDescription
            isLoading = false
        }
    }
}

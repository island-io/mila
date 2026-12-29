import SwiftUI

/// Settings → Speakers: telling voices apart, remembering them, and names.
struct SpeakersSettingsPage: View {
    @EnvironmentObject private var diarization: DiarizationSettings

    var body: some View {
        SettingsPage(title: SettingsTab.speakers.title) {
            TellSpeakersApartRow(diarization: diarization, bootstrap: diarization.bootstrap)
            VoiceMemoryRows(diarization: diarization)
                .id(SettingsAnchor.voiceRecognition)
            YourNameRow()
            KnownNamesSection()
        }
    }
}

// MARK: - Tell speakers apart

private struct TellSpeakersApartRow: View {
    @ObservedObject var diarization: DiarizationSettings
    @ObservedObject var bootstrap: DiarizationBootstrap

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSwitchRow(title: "Tell speakers apart",
                              detail: status,
                              managed: diarization.isManaged(.diarizationEnabled) ? .diarizationEnabled : nil,
                              showsLine: false,
                              isOn: $diarization.isEnabled)
                .accessibilityIdentifier("speakers.enable.toggle")
            if case .downloadingTorch(let progress) = bootstrap.stage, diarization.hasBundledRuntime {
                ProgressView(value: progress)
                    .tint(Theme.fill)
                    .padding(.bottom, 14)
                    .accessibilityIdentifier("speakers.bootstrap.card")
            }
            if let problem {
                SettingsWarning(text: problem) {
                    Button {
                        Task { await tryAgain() }
                    } label: {
                        if diarization.isHealthChecking {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Try again")
                        }
                    }
                    .buttonStyle(.milaNormal)
                    .disabled(diarization.isHealthChecking)
                }
                .accessibilityIdentifier("speakers.health.card")
            }
            SettingsLine()
        }
        // For UI tests: says "ok" once the check has passed.
        .background {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityIdentifier("speakers.health.ok.probe")
                .accessibilityLabel(diarization.healthCheckResult?.ok == true ? "ok" : "not_ok")
                .accessibilityHidden(!CommandLine.arguments.contains { $0.hasPrefix("--ui-test") })
        }
    }

    private var isSettingUp: Bool {
        guard diarization.hasBundledRuntime else { return false }
        switch bootstrap.stage {
        case .ready, .notStarted, .failed: return false
        default: return true
        }
    }

    private var status: String {
        guard diarization.isEnabled else { return "Shows who said what in the transcript." }
        if isSettingUp {
            if case .downloadingTorch(let progress) = bootstrap.stage {
                return "Downloading what it needs, \(Int(progress * 100))%. This happens once."
            }
            return "Getting ready. This happens once."
        }
        if diarization.isHealthChecking { return "Checking that it works" }
        return "Shows who said what in the transcript."
    }

    private var problem: String? {
        if diarization.hasBundledRuntime, case .failed(let reason) = bootstrap.stage {
            return "Mila couldn't finish setting this up: \(reason)"
        }
        guard diarization.isEnabled, !isSettingUp,
              let result = diarization.healthCheckResult, !result.ok else { return nil }
        // Installing the parts again can't fix this one; the app itself has
        // to be replaced.
        if result.code == "codesign_blocked" {
            return "macOS blocked a part of Mila. Download Mila again from the official page and install it."
        }
        guard let error = result.error, !error.isEmpty else { return "Telling speakers apart isn't working." }
        return "Telling speakers apart isn't working.\n\(error)"
    }

    private func tryAgain() async {
        if case .failed = bootstrap.stage {
            await bootstrap.bootstrapIfNeeded()
        } else {
            await diarization.runHealthCheck()
        }
    }
}

// MARK: - Voices

/// Remembering voices between recordings, and every way to delete what is
/// already saved. What is stored is told in full before anyone turns it on.
private struct VoiceMemoryRows: View {
    @ObservedObject var diarization: DiarizationSettings
    @EnvironmentObject private var settings: VoiceRecognitionSettings
    @EnvironmentObject private var profileStore: SpeakerProfileStore
    @State private var confirmingDeleteAll = false
    @State private var pendingDeletion: VoiceProfile?
    @State private var deletionProblem: String?
    /// Only a Settings window in front replaces the main window's banner (#342).
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSwitchRow(title: "Recognize voices next time",
                              detail: "Remembers how a person sounds once you name them",
                              showsLine: false,
                              isOn: $settings.isEnabled)
                .accessibilityIdentifier("speakers.voiceRecognition.toggle")
            SettingsNote("When you name a speaker, Mila saves 256 numbers that describe the voice. They can't be played back, but they are enough to know the same person later. They stay on this Mac, in speaker-profiles.json, unless you share a recording and choose to include voices, and are left out of problem reports. They describe everyone you name, not only you, so turn this on only if that is yours to decide.")
                .padding(.bottom, 14)
            if settings.isEnabled, !diarization.isConfigured {
                SettingsNote("Waiting for “Tell speakers apart”. Until that works, no voices are saved.")
                    .padding(.bottom, 14)
                    .accessibilityIdentifier("speakers.voiceRecognition.waiting")
            }
            if let notice = profileStore.damagedProfilesNotice {
                damagedNotice(notice)
                    // Said here, so the main window doesn't have to.
                    .onChange(of: profileStore.damagedProfilesAnnouncement, initial: true) { _, _ in
                        hideAnnouncementIfInFront()
                    }
                    .onChange(of: controlActiveState) { _, _ in hideAnnouncementIfInFront() }
            }
            SettingsLine()
            savedVoices
            if let deletionProblem {
                SettingsWarning(text: deletionProblem) {
                    Button("Dismiss") { self.deletionProblem = nil }.buttonStyle(.milaNormal)
                }
                .accessibilityIdentifier("speakers.voiceRecognition.deletionProblem")
            }
        }
        // "Show in Finder" sends people off to fix the file; look again when
        // they return (#336).
        .onAppear { profileStore.recheckDamagedProfiles() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            profileStore.recheckDamagedProfiles()
        }
    }

    // MARK: Saved voices

    @ViewBuilder
    private var savedVoices: some View {
        // The file isn't read while this is off, so there is nothing to list,
        // but it is still there and can still be deleted.
        if settings.isEnabled {
            ForEach(sortedProfiles) { profile in
                SettingsRow(title: profile.name, detail: "Voice saved") {
                    RemoveButton(label: "Forget \(profile.name)'s voice") {
                        deletionProblem = nil
                        pendingDeletion = profile
                    }
                    .accessibilityIdentifier("speakers.voiceRecognition.profile.delete.\(profile.name)")
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("speakers.voiceRecognition.profile.row.\(profile.name)")
            }
            .alert(pendingDeletion.map { "Forget \($0.name)'s voice?" } ?? "",
                   isPresented: Binding(get: { pendingDeletion != nil },
                                        set: { if !$0 { pendingDeletion = nil } }),
                   presenting: pendingDeletion) { profile in
                Button("Forget", role: .destructive) {
                    let outcome = profileStore.deleteProfile(id: profile.id)
                    deletionProblem = voiceDeletionProblem(outcome, name: profile.name)
                }
                Button("Cancel", role: .cancel) {}
            } message: { profile in
                Text("Mila won't recognize \(profile.name) in new recordings until you name them again. Names already on your recordings stay. You can't undo this.")
            }
        }
        if profileStore.hasStoredProfilesOnDisk {
            SettingsRow(title: "Forget every voice", detail: storedDetail) {
                Button("Delete") { confirmingDeleteAll = true }
                    .buttonStyle(.milaNormal)
                    .accessibilityIdentifier("speakers.voiceRecognition.delete")
            }
            .alert("Forget every voice?", isPresented: $confirmingDeleteAll) {
                Button("Delete", role: .destructive) { profileStore.deleteAllProfiles() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This deletes speaker-profiles.json with every saved voice. Names already on your recordings stay, but nobody is recognized in new ones. You can't undo this.")
            }
        }
    }

    private var sortedProfiles: [VoiceProfile] {
        profileStore.profiles.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private var storedDetail: String {
        if settings.isEnabled {
            let count = profileStore.profiles.count
            return count == 1 ? "1 voice saved on this Mac" : "\(count) voices saved on this Mac"
        }
        if case .unreadable = profileStore.damagedProfilesNotice {
            return "Voice files are still on this Mac. They stay until you delete them."
        }
        return "Voices you saved before are still on this Mac. Turning the switch on uses them again."
    }

    // MARK: Damaged file

    private func hideAnnouncementIfInFront() {
        guard controlActiveState == .key, profileStore.damagedProfilesAnnouncement != nil else { return }
        profileStore.hideDamagedProfilesAnnouncement()
    }

    private func damagedNotice(_ notice: SpeakerProfileStore.DamagedProfilesNotice) -> some View {
        SettingsWarning(text: message(for: notice)) {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([notice.fileURL]) }
                .buttonStyle(.milaNormal)
                .accessibilityIdentifier("speakers.voiceRecognition.damaged.showInFinder")
            if case .setAside = notice {
                Button("Dismiss") { profileStore.dismissDamagedProfilesNotice() }
                    .buttonStyle(.milaPlain)
                    .accessibilityIdentifier("speakers.voiceRecognition.damaged.dismiss")
            }
        }
        .accessibilityIdentifier("speakers.voiceRecognition.damaged")
    }

    private func message(for notice: SpeakerProfileStore.DamagedProfilesNotice) -> String {
        switch notice {
        case .unreadable(let file):
            return "Mila can't read your saved voices (\(file.lastPathComponent)), so it won't recognize anyone in it. The file is untouched. Before Mila saves a new voice, it keeps this file as a backup."
        case .setAside(let backup):
            return "Mila couldn't read your older saved voices, so it no longer recognizes those people. The file was kept as a backup: \(backup.lastPathComponent)."
        }
    }
}

/// What to say when a voice wasn't fully deleted. Nil when it was.
private func voiceDeletionProblem(_ outcome: SpeakerProfileStore.ProfileDeletionOutcome,
                                  name: String) -> String? {
    switch outcome {
    case .deleted, .nothingToDelete:
        return nil
    case .deletedForThisSessionOnly:
        return "Mila stopped recognizing \(name) for now, but couldn't save that to speaker-profiles.json, so the voice comes back the next time Mila starts."
    case .profileFileUnreadable:
        return "Mila couldn't delete \(name)'s voice: speaker-profiles.json can't be read, so it was left alone. “Forget every voice” removes all of them."
    case .notDeleted:
        return "Mila couldn't delete \(name)'s voice: speaker-profiles.json can't be changed. It is still on this Mac."
    }
}

private struct RemoveButton: View {
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { MilaIcon.close.view(size: 14) }
            .buttonStyle(.milaPlain)
            .accessibilityLabel(label)
            .help(label)
    }
}

// MARK: - Names

/// Who "me" is (#348). Suggested for the single voice in a recording from
/// this Mac's microphone, and used by the summary's `{{MY_NAME}}`.
private struct YourNameRow: View {
    @EnvironmentObject private var identity: SpeakerIdentitySettings
    @EnvironmentObject private var directory: SpeakerDirectory
    @EnvironmentObject private var profileStore: SpeakerProfileStore
    /// Saved on Return or when leaving the field, not per letter: the
    /// settings object redraws every window (#280).
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        SettingsRow(title: "Your name",
                    detail: "Mila suggests it when a recording from your microphone has one voice.") {
            TextField("Your name", text: $draft)
                .focused($focused)
                .milaField(isFocused: focused)
                .frame(width: 200)
                .onSubmit(commit)
                .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
                .accessibilityIdentifier("speakers.myName.field")
        }
        .onAppear { draft = identity.myName }
        .onDisappear(perform: commit)
    }

    private func commit() {
        identity.setMyName(draft, in: directory) { profileStore.storedVoice(forSpeakerNamed: $0) != .notStored }
        draft = identity.myName
    }
}

/// The names offered when you click a speaker in a transcript.
private struct KnownNamesSection: View {
    @EnvironmentObject private var directory: SpeakerDirectory
    @EnvironmentObject private var profileStore: SpeakerProfileStore
    @State private var newName = ""
    /// What was typed is a label such as "Speaker A".
    @State private var isLabel = false
    @State private var pending: PendingRemoval?
    @State private var removalProblem: String?

    /// A name with a saved voice behind it, or one Mila can't check. Removing
    /// it asks first; a plain name just goes.
    private struct PendingRemoval {
        let name: String
        let voice: SpeakerProfileStore.StoredVoice
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsHeading("Names you use")
            SettingsNote("Mila offers these when you click a speaker in a transcript. Removing a name also forgets that person's voice. Recordings stay as they are.")
                .padding(.bottom, 8)
            ForEach(directory.names, id: \.self) { name in
                HStack {
                    Text(name).font(Theme.text).foregroundStyle(Theme.ink)
                    Spacer()
                    RemoveButton(label: "Remove \(name)") { remove(name) }
                        .accessibilityIdentifier("speakers.known.remove.\(name)")
                }
                .padding(.vertical, 4)
                .overlay(alignment: .bottom) { SettingsLine() }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("speakers.known.row.\(name)")
            }
            if let removalProblem {
                SettingsWarning(text: removalProblem) {
                    Button("Dismiss") { self.removalProblem = nil }.buttonStyle(.milaNormal)
                }
                .accessibilityIdentifier("speakers.known.voiceDeletionProblem")
            }
            HStack(spacing: 8) {
                MilaTextField("Add a name", text: $newName, width: 240)
                    .onSubmit(add)
                    .onChange(of: newName) { isLabel = false }
                    .accessibilityIdentifier("speakers.known.addField")
                Button("Add", action: add)
                    .buttonStyle(.milaNormal)
                    .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("speakers.known.addButton")
            }
            .padding(.top, 12)
            if isLabel {
                SettingsNote("That's a label Mila gives to people it can't name, not a name. Type the person's name.")
                    .padding(.top, 6)
            }
        }
        .alert(pending.map(title(for:)) ?? "",
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { removal in
            Button("Remove", role: removal.voice == .unknown ? nil : .destructive) { confirm(removal) }
            Button("Cancel", role: .cancel) {}
        } message: { Text(message(for: $0)) }
    }

    private func add() {
        if directory.add(newName) != nil { newName = "" } else { isLabel = SpeakerLabels.isGeneric(newName) }
    }

    /// Names and voices are kept separately, and only the voices are used to
    /// recognize people, so removing just the name kept labelling them (#358).
    private func remove(_ name: String) {
        removalProblem = nil
        let voice = profileStore.storedVoice(forSpeakerNamed: name)
        if voice == .notStored {
            directory.remove(name)
        } else {
            pending = PendingRemoval(name: name, voice: voice)
        }
    }

    private func confirm(_ removal: PendingRemoval) {
        let outcome = profileStore.forgetSpeaker(named: removal.name)
        directory.remove(removal.name)
        // The question already said an unreadable file stops the delete.
        if removal.voice == .unknown, outcome == .profileFileUnreadable { return }
        removalProblem = voiceDeletionProblem(outcome, name: removal.name)
    }

    private func title(for removal: PendingRemoval) -> String {
        removal.voice == .unknown ? "Remove \(removal.name)?" : "Remove \(removal.name) and forget their voice?"
    }

    private func message(for removal: PendingRemoval) -> String {
        removal.voice == .unknown
            ? "Mila can't read speaker-profiles.json right now, so it can't tell if \(removal.name) has a saved voice, and can't delete one. Only the name is removed. “Forget every voice” removes all voices."
            : "Mila won't recognize \(removal.name) in new recordings. Names already on your recordings stay. You can't undo this."
    }
}

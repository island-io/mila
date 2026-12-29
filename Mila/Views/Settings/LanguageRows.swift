import SwiftUI

/// The last item of every language menu.
struct MoreLanguagesButton: View {
    static let title = "More languages\u{2026}"
    var action: () -> Void = { SettingsNavigation.shared.show(.languages) }

    var body: some View {
        Button(Self.title, action: action)
            .accessibilityIdentifier("language.more")
    }
}

/// Settings → Recording: which languages the menus show.
struct LanguageRows: View {
    @EnvironmentObject private var settings: RecordingLanguageSettings
    @EnvironmentObject private var models: ModelManager
    @EnvironmentObject private var server: RemoteTranscriptionSettings
    @State private var isAdding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: "Languages",
                        detail: "Hebrew and English are always in the language menus. Add the others you speak.") {
                Button("Add a language") { isAdding = true }
                    .buttonStyle(.milaNormal)
                    .accessibilityIdentifier("languages.add")
            }
            ForEach(settings.added) { language in
                SettingsRow(title: language.displayName, detail: language.details) {
                    Button("Remove") { settings.remove(language) }
                        .buttonStyle(.milaPlain)
                        .accessibilityLabel("Remove \(language.displayName)")
                        .accessibilityIdentifier("languages.remove.\(language.rawValue)")
                }
            }
            ForEach(settings.suggested.prefix(2)) { language in
                SettingsRow(title: "Do you speak \(language.displayName)?", detail: "It is one of this Mac's languages.") {
                    Button("Add") { settings.add(language) }
                        .buttonStyle(.milaNormal)
                        .accessibilityLabel("Add \(language.displayName)")
                        .accessibilityIdentifier("languages.suggested.\(language.rawValue)")
                }
            }
            modelStatus
        }
        .sheet(isPresented: $isAdding) { AddLanguageSheet(onPick: settings.add) }
    }

    /// Every added language needs the model English uses. Only said when it
    /// isn't there.
    @ViewBuilder
    private var modelStatus: some View {
        let model = WhisperModel.openaiTurbo
        if !settings.added.isEmpty, !server.isActive, !models.isInstalled(model) {
            if models.downloads[model.name] != nil {
                SettingsNote("The speech model for these languages is downloading.").padding(.vertical, 10)
            } else {
                SettingsWarning(text: "The speech model for these languages isn't on this Mac.") {
                    Button("Download \(model.downloadSize)") { models.download(model) }.buttonStyle(.milaNormal)
                }
            }
        }
    }
}

extension RecordingLanguage {
    /// Its own name, and a warning when the model isn't good at it.
    var details: String? {
        let parts = [nativeName == displayName ? nil : nativeName,
                     accuracy == .poor ? "May have many mistakes" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Every language Mila knows, with a search. The ones it is good at come first.
struct AddLanguageSheet: View {
    let onPick: (RecordingLanguage) -> Void

    @EnvironmentObject private var settings: RecordingLanguageSettings
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    struct Group: Identifiable {
        let title: String
        let languages: [RecordingLanguage]
        var id: String { title }
    }

    static func groups(search: String, settings: RecordingLanguageSettings) -> [Group] {
        let taken = Set(settings.choices)
        let found = RecordingLanguage.all.filter { !taken.contains($0) && $0.matches(search) }
        return [Group(title: "Works best", languages: found.filter { $0.accuracy == .good }),
                Group(title: "Other languages", languages: found.filter { $0.accuracy != .good })]
            .filter { !$0.languages.isEmpty }
    }

    static func nothingFound(search: String, settings: RecordingLanguageSettings) -> String {
        settings.choices.first { $0.matches(search) }.map { "\($0.displayName) is already in your languages." }
            ?? "No language with that name."
    }

    var body: some View {
        let groups = Self.groups(search: search, settings: settings)
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a language")
                .font(Theme.sectionHeading)
                .accessibilityAddTraits(.isHeader)
            MilaTextField("Search", text: $search)
                .onSubmit { if !search.isEmpty, let first = groups.first?.languages.first { pick(first) } }
                .accessibilityLabel("Search languages")
                .accessibilityIdentifier("languages.search")
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { group in
                        Text(group.title)
                            .font(Theme.small)
                            .foregroundStyle(Theme.muted)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.horizontal, 12)
                            .padding(.top, 12)
                            .padding(.bottom, 4)
                        ForEach(group.languages) { language in
                            LanguageButton(language: language) { pick(language) }
                        }
                    }
                    if groups.isEmpty {
                        Text(Self.nothingFound(search: search, settings: settings))
                            .font(Theme.text)
                            .foregroundStyle(Theme.muted)
                            .padding(12)
                    }
                }
                .padding(.bottom, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 340)
            .groupedList()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.milaNormal)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .milaDialog(width: 420)
    }

    private func pick(_ language: RecordingLanguage) {
        onPick(language)
        dismiss()
    }
}

private struct LanguageButton: View {
    let language: RecordingLanguage
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(language.displayName).foregroundStyle(Theme.ink)
                Spacer(minLength: 8)
                if let details = language.details {
                    Text(details).font(Theme.small).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            .font(Theme.text)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(isHovering ? Theme.hover : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityIdentifier("languages.pick.\(language.rawValue)")
    }
}

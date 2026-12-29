import SwiftUI

/// Settings → AI → Model.
struct AIModelRow: View {
    @EnvironmentObject private var settings: LLMSettings
    @EnvironmentObject private var liveAI: LiveAISettings
    /// What the program or server says it has. Asked for only here.
    @State private var live: [AIModel] = []
    /// The model Claude really uses, when that isn't the one shown.
    @State private var other: String?
    @State private var isTyping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(title: "Model", detail: detail, managed: isManaged ? .liveAIModel : nil, showsLine: false) {
                SettingsMenu(label: "Model", value: value) {
                    Picker("Model", selection: Binding(get: { chosen }, set: choose)) {
                        ForEach(models) { model in
                            Text(model.id == recommended ? "\(model.name) (recommended)" : model.name).tag(model.id)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    Divider()
                    Button("Another model…") { isTyping = true }
                }
                .disabled(isManaged || isInOptions)
                .accessibilityIdentifier("ai.model")
            }
            if let other {
                SettingsWarning("Claude answers with \(AIModels.name(of: other, in: builtIn)) here, not \(value). Your Claude settings or your organization decide that.")
                    .accessibilityIdentifier("ai.model.other")
            }
            SettingsLine()
        }
        .task(id: Source(settings)) {
            live = []
            // The path and the address can still be half typed.
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            let found = await AIModels.live(settings.tool, executablePath: settings.executablePath,
                                            address: settings.openAIBaseURL, key: settings.openAIAPIKey)
            if !Task.isCancelled { live = found }
        }
        .task(id: Asked(settings, managed: isManaged ? liveAI.model : nil)) {
            other = nil
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            let answering = await settings.otherModelAnswering(liveAI: liveAI)
            if !Task.isCancelled { other = answering }
        }
        .sheet(isPresented: $isTyping) {
            AIModelDialog(ai: isEndpoint ? "your service" : settings.tool.assistantName, models: live) { id in
                if let id { choose(id) }
                isTyping = false
            }
        }
    }

    /// Where the list comes from.
    private struct Source: Equatable {
        let tool: LLMTool, path: String, address: String, key: String

        @MainActor init(_ settings: LLMSettings) {
            tool = settings.tool
            path = settings.executablePath
            address = settings.openAIBaseURL
            key = settings.openAIAPIKey
        }
    }

    private struct Asked: Equatable {
        let tool: LLMTool, path: String, model: String, managed: String?, options: String

        @MainActor init(_ settings: LLMSettings, managed: String?) {
            tool = settings.tool
            path = settings.executablePath
            model = settings.modelName
            self.managed = managed
            options = settings.extraArgs
        }
    }

    // MARK: - What is chosen

    private var isEndpoint: Bool { settings.isOpenAICompatible }
    /// The organization's profile sets it.
    private var isManaged: Bool { !isEndpoint && liveAI.isManaged(.liveAIModel) }
    private var isInOptions: Bool { !isEndpoint && settings.extraArgsNameModel }

    private var builtIn: [AIModel] { AIModels.builtIn(settings.tool, provider: settings.openAIProvider) }
    private var models: [AIModel] { AIModels.menu(builtIn, live: live, chosen: chosen) }
    private var recommended: String? { builtIn.first.flatMap { $0.id.isEmpty ? nil : $0.id } }

    /// Programs keep Mila's default as "nothing chosen", so a better default
    /// in a later version reaches everyone who didn't pick one.
    private var chosen: String {
        if isEndpoint { return settings.openAIModelName }
        if isManaged { return liveAI.model }
        return settings.modelName.isEmpty ? builtIn.first?.id ?? "" : settings.modelName
    }

    private func choose(_ id: String) {
        if isEndpoint {
            settings.openAIModelName = id
        } else {
            settings.modelName = id == builtIn.first?.id ? "" : id
        }
    }

    private var value: String {
        if isInOptions, !isManaged { return "From your extra options" }
        if chosen.isEmpty, isEndpoint || isManaged { return isManaged ? "Automatic" : "Choose a model" }
        return AIModels.name(of: chosen, in: models)
    }

    private var detail: String? {
        if isManaged { return nil }
        return isInOptions ? "Set under Advanced" : "For summaries, names and drawings"
    }
}

/// Any other model, by its name.
private struct AIModelDialog: View {
    let ai: String
    let models: [AIModel]
    /// With nil when nothing was picked.
    let done: (String?) -> Void

    @State private var text = ""

    private var matches: [AIModel] {
        text.isEmpty ? models : models.filter {
            $0.id.localizedCaseInsensitiveContains(text) || $0.name.localizedCaseInsensitiveContains(text)
        }
    }

    private var typed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DialogTitle(title: "Another model",
                        detail: models.isEmpty ? "Type the name the way \(ai) writes it."
                                               : "Search, or type the name the way \(ai) writes it.")
            MilaTextField("Model name", text: $text)
                .onSubmit(use)
                .accessibilityLabel("Model name")
                .accessibilityIdentifier("ai.model.name")
                .padding(.top, 16)
            if !models.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(matches) { model in
                            Button { done(model.id) } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(model.name).font(Theme.text).foregroundStyle(Theme.ink)
                                    if model.name != model.id {
                                        Text(model.id).font(Theme.small).foregroundStyle(Theme.muted)
                                    }
                                }
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 220)
                .padding(.top, 10)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel") { done(nil) }
                    .buttonStyle(.milaNormal)
                    .keyboardShortcut(.cancelAction)
                Button("Use this model", action: use)
                    .buttonStyle(.milaPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(typed.isEmpty)
                    .accessibilityIdentifier("ai.model.use")
            }
            .padding(.top, 20)
        }
        .milaDialog(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func use() {
        // Return in an empty field does nothing.
        if !typed.isEmpty { done(typed) }
    }
}

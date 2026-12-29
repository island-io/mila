import SwiftUI

/// The "Visuals" tab of a recording.
struct PastVisuals: View {
    let recording: Recording
    @EnvironmentObject private var hub: VisualsHub

    var body: some View {
        Content(visuals: hub.controller(for: recording))
            .onDisappear { hub.leave(recording.id) }
    }

    private struct Content: View {
        @ObservedObject var visuals: VisualsController
        @EnvironmentObject private var hub: VisualsHub
        @EnvironmentObject private var llmSettings: LLMSettings
        @Environment(\.openSettings) private var openSettings

        var body: some View {
            // Doesn't scroll: the drawing takes the height there is, so the
            // buttons under it always show.
            Group {
                if visuals.hasSlides || visuals.isBusy { board } else { invitation }
            }
            .pageColumn()
            .padding(.bottom, 16)
            .frame(maxHeight: .infinity, alignment: .top)
            .onExitCommand { visuals.cancelTalking() }
        }

        /// What a slide needs at the full width of the column.
        private static let stageHeight = 704 * SlideMetrics.size.height / SlideMetrics.size.width

        private var board: some View {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 4) {
                    ScrollView(.horizontal) { HStack(spacing: 4) { SlideTabs(visuals: visuals) } }
                        .scrollIndicators(.never)
                    Button { hub.present(visuals) } label: {
                        HStack(spacing: 7) {
                            MilaIcon.screen.view(size: 16)
                            Text("Present")
                        }
                    }
                    .buttonStyle(.milaNormal)
                    .disabled(!visuals.hasSlides)
                    .fixedSize()
                }
                SlideStage(visuals: visuals)
                    .frame(maxWidth: .infinity, maxHeight: Self.stageHeight)
                VisualsCaption(visuals: visuals)
                if hub.canDraw { VisualsControls(visuals: visuals, place: .past) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("visuals.board")
        }

        private var invitation: some View {
            HStack(spacing: 12) {
                MilaIcon.flow.view(size: 18).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not visualized yet").fontWeight(.semibold).foregroundStyle(Theme.ink)
                    Text(verbatim: message).foregroundStyle(failure == nil ? Theme.muted : Theme.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(Theme.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                if llmSettings.isConfigured {
                    Button("Visualize") { visuals.draw() }
                        .buttonStyle(.milaPrimary)
                        .disabled(visuals.lines().isEmpty)
                        .accessibilityIdentifier("visuals.first")
                } else {
                    Button("Connect AI") {
                        SettingsNavigation.shared.pendingTab = .ai
                        openSettings()
                    }
                    .buttonStyle(.milaNormal)
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 13)
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous).strokeBorder(Theme.line))
        }

        private var failure: String? {
            if case .failed(let message) = visuals.state { return message }
            return nil
        }

        private var message: String {
            if let failure { return failure }
            guard llmSettings.isConfigured else { return "Connect AI and Mila can draw this conversation." }
            if visuals.lines().isEmpty { return "There is no transcript to draw yet." }
            return "\(llmSettings.tool.assistantName) can draw this conversation from its transcript."
        }
    }
}

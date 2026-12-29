import SwiftUI

/// The drawing of the running recording, beside its transcript.
struct LiveCanvas: View {
    @ObservedObject var visuals: VisualsController
    @Binding var showsTranscript: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 4) {
                ScrollView(.horizontal) { HStack(spacing: 4) { SlideTabs(visuals: visuals) } }
                    .scrollIndicators(.never)
                if !showsTranscript {
                    Button("Show transcript") { showsTranscript = true }
                        .buttonStyle(.milaPlain)
                        .fixedSize()
                        // It can take the drawing's place, "Done talking" included.
                        .disabled(visuals.isListening)
                }
                Button { visuals.isOpen = false } label: { MilaIcon.close.view(size: 15) }
                    .buttonStyle(.milaIcon)
                    .help("Close the drawing")
                    .accessibilityLabel("Close the drawing")
            }
            .frame(height: Theme.Height.button)
            SlideStage(visuals: visuals)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VisualsCaption(visuals: visuals)
            LiveVisualsControls(visuals: visuals, place: .live)
        }
        .padding(EdgeInsets(top: 14, leading: 18, bottom: 16, trailing: 18))
        .onExitCommand { visuals.cancelTalking() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("visuals.canvas")
    }
}

/// The controls with the count of new lines. A leaf: the transcript changes
/// all the time, the drawing doesn't.
struct LiveVisualsControls: View {
    @ObservedObject var visuals: VisualsController
    let place: VisualsPlace
    @EnvironmentObject private var transcriber: LiveTranscriber

    var body: some View {
        VisualsControls(visuals: visuals, place: place,
                        newLines: visuals.newLineCount(in: transcriber.segments.lazy.map(\.startSeconds)))
    }
}

/// The toolbar's button for drawings: draws, then shows the drawing, then
/// presents it.
struct LiveVisualsButton: View {
    /// Just the icon, in a narrow window.
    var compact = false
    @EnvironmentObject private var hub: VisualsHub
    @EnvironmentObject private var llmSettings: LLMSettings

    var body: some View {
        if hub.canDraw { Content(hub: hub, visuals: hub.live, compact: compact) }
    }

    private struct Content: View {
        let hub: VisualsHub
        @ObservedObject var visuals: VisualsController
        let compact: Bool
        @EnvironmentObject private var transcriber: LiveTranscriber
        @EnvironmentObject private var actions: QuickActionsController

        var body: some View {
            let title = visuals.isOpen ? "Present" : visuals.hasSlides ? "Show drawing" : "Visualize"
            Button {
                if visuals.isOpen {
                    hub.present(visuals)
                } else {
                    visuals.isOpen = true
                    if !visuals.hasSlides { visuals.draw() }
                }
            } label: {
                HStack(spacing: 7) {
                    (visuals.isOpen ? MilaIcon.screen : .flow).view(size: 16)
                    if !compact { Text(title) }
                }
            }
            .buttonStyle(.milaNormal)
            // Until the previous recording lets go, the transcript is its.
            .disabled(actions.isAwaitingLivePipeline
                      || (visuals.isOpen ? !visuals.hasSlides : transcriber.segments.isEmpty && !visuals.hasSlides))
            .accessibilityLabel(title)
            .help(visuals.isOpen ? "Show only the drawing, in its own window" : "Draw this conversation")
            .accessibilityIdentifier("liveAI.visualize")
        }
    }
}

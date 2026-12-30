import SwiftUI
import AppKit

/// The drawing alone in a window of its own, to share in a call: no
/// transcript, no notes, no notices.
struct PresentView: View {
    @ObservedObject var visuals: VisualsController
    let exit: () -> Void
    @EnvironmentObject private var llmSettings: LLMSettings

    var body: some View {
        VStack(spacing: 0) {
            SlideStage(visuals: visuals, isFramed: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 12) {
                if visuals.isLive { RecordingClock() }
                if visuals.slides.count > 1 { HStack(spacing: 4) { SlideTabs(visuals: visuals, iconsOnly: true) } }
                VisualsCaption(visuals: visuals, isOneLine: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
                if llmSettings.isConfigured {
                    if visuals.isLive {
                        LiveVisualsControls(visuals: visuals, place: .present)
                    } else {
                        VisualsControls(visuals: visuals, place: .present)
                    }
                }
                Button("Exit", action: exit)
                    .buttonStyle(.milaPlain)
                    .accessibilityIdentifier("visuals.present.exit")
            }
            .padding(EdgeInsets(top: 10, leading: 18, bottom: 14, trailing: 18))
        }
        .background(Theme.slide)
    }
}

/// Opens, reuses and closes the one Present window.
@MainActor
final class VisualsPresenter: NSObject, NSWindowDelegate {
    private var window: PresentWindow?
    private weak var shown: VisualsController?

    func isShowing(_ controller: VisualsController) -> Bool { window != nil && shown === controller }

    func show(_ controller: VisualsController, session: RecordingSession, transcriber: LiveTranscriber, llm: LLMSettings) {
        if isShowing(controller) {
            window?.makeKeyAndOrderFront(nil)
            return
        }
        close()
        let window = PresentWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 720),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                   backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier(PresentWindow.windowID)
        // What a call's window list shows.
        window.title = "Mila drawing"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Theme.slideNSColor
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentMinSize = NSSize(width: 860, height: 480)
        window.contentView = NSHostingView(rootView: PresentView(visuals: controller, exit: { [weak self] in self?.close() })
            .environmentObject(session)
            .environmentObject(session.meters)
            .environmentObject(transcriber)
            .environmentObject(llm))
        window.onEscape = { [weak self, weak controller] in
            // The first Escape is for the microphone.
            if controller?.isListening == true { controller?.cancelTalking() } else { self?.close() }
        }
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("visuals.present")
        self.window = window
        shown = controller
        window.makeKeyAndOrderFront(nil)
    }

    func close(_ controller: VisualsController) {
        if shown === controller { close() }
    }

    private func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        window = nil
        shown = nil
    }
}

final class PresentWindow: NSWindow {
    static let windowID = "visuals.present"
    var onEscape: () -> Void = {}

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53, attachedSheet == nil { return onEscape() }
        super.sendEvent(event)
    }
}

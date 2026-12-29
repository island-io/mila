import AppKit
import Combine

/// Holds the drawing of the running recording and those of past ones, so a
/// drawing keeps going when the user looks at another page.
///
/// App-level, so it publishes nothing (#280). Views observe the controllers.
@MainActor
final class VisualsHub: ObservableObject {
    let live: VisualsController
    private var past: [UUID: VisualsController] = [:]
    private let presenter = VisualsPresenter()

    private let store: RecordingStore
    private let transcriber: LiveTranscriber
    private let transcription: TranscriptionService
    private let session: RecordingSession
    private let llm: LLMSettings
    private let liveAI: LiveAISettings
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var linesRemoved: AnyCancellable?

    init(store: RecordingStore, transcriber: LiveTranscriber, transcription: TranscriptionService,
         session: RecordingSession, language: RecordingLanguageSettings, llm: LLMSettings, liveAI: LiveAISettings) {
        self.store = store
        self.transcriber = transcriber
        self.transcription = transcription
        self.session = session
        self.llm = llm
        self.liveAI = liveAI
        live = VisualsController(
            isLive: true,
            capture: LiveTalk(transcriber: transcriber, transcription: transcription,
                              isPaused: { session.state == .paused },
                              language: { language.current.rawValue }),
            ask: VisualsAI.ask(llm: llm, liveAI: liveAI))
        live.explain = { VisualsAI.explain($0, tool: llm.tool) }
        live.lines = {
            let names = transcriber.speakerNames, code = language.current.rawValue
            return transcriber.segments.map { segment in
                VisualsLine(start: segment.startSeconds,
                            speaker: segment.speaker?.displaySpeakerName(names: names, language: code), text: segment.text)
            }
        }
        transcriber.onSegmentRemoved = { [weak live] in live?.linesRemoved(from: $0) }
        linesRemoved = store.transcriptLinesRemoved.sink { [weak self] in self?.past[$0]?.linesRemoved() }
        closeMicrophoneWhenAway()
    }

    /// Whether an AI is connected and the organization lets it draw.
    var canDraw: Bool { llm.isConfigured && liveAI.allowsVisuals }

    // MARK: The running recording

    /// A recording started: nothing of the last one stays.
    func startLive() {
        presenter.close(live)
        live.reset()
    }

    /// The recording stopped. Returns what to save as `Recording.visuals`,
    /// nil when nothing was drawn. Call it once the capture has stopped, while
    /// building the `Recording`.
    func endLive() -> VisualBoard? {
        presenter.close(live)
        defer { transcriber.forgetTalks() }
        return live.finish()
    }

    // MARK: Past recordings

    /// The same one until `leave`, so a page that comes back finds its drawing.
    func controller(for recording: Recording) -> VisualsController {
        if let known = past[recording.id] { return known }
        let id = recording.id
        let controller = VisualsController(
            isLive: false,
            board: recording.visuals ?? VisualBoard(),
            capture: MicrophoneTalk(transcription: transcription,
                                    isRecording: { [session] in session.state != .idle },
                                    language: { [store] in
                                        store.recordings.first { $0.id == id }?.transcriptLanguage ?? recording.language
                                    }),
            ask: VisualsAI.ask(llm: llm, liveAI: liveAI))
        controller.explain = { [llm] in VisualsAI.explain($0, tool: llm.tool) }
        controller.lines = { [store] in
            guard let recording = store.recordings.first(where: { $0.id == id }) else { return [] }
            return recording.segments.map { segment in
                VisualsLine(start: segment.start,
                            speaker: segment.speaker?.displaySpeakerName(names: recording.speakerNames,
                                                                         language: recording.transcriptLanguage),
                            text: segment.text)
            }
        }
        controller.onChange = { [store] in store.setVisuals($0, recordingID: id) }
        past[id] = controller
        return controller
    }

    /// The recording's page closed. A drawing under way goes on and is saved.
    func leave(_ id: UUID) {
        guard let controller = past[id] else { return }
        controller.cancelTalking()
        if !controller.isBusy, !presenter.isShowing(controller) { past[id] = nil }
    }

    // MARK: Present

    func present(_ controller: VisualsController) {
        presenter.show(controller, session: session, transcriber: transcriber, llm: llm)
    }

    /// No open microphone behind a locked screen or into a sleep.
    private func closeMicrophoneWhenAway() {
        let centers: [(NotificationCenter, Notification.Name)] = [
            (NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification),
            (DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked")),
        ]
        observers = centers.map { center, name in
            (center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.past.values.forEach { $0.cancelTalking() } }
            })
        }
    }
}

import Foundation
import TranscriptionCore

/// "Say a change" during a recording: the words are taken out of the running
/// recording's audio, so they never become part of the meeting's transcript.
@MainActor
final class LiveTalk: TalkCapture {
    private let transcriber: LiveTranscriber
    private let transcription: TranscriptionService
    private let isPaused: () -> Bool
    private let language: () -> String
    /// The last word is still on its way when the user clicks.
    private let tail: Duration = .milliseconds(350)
    static let pausedProblem = TalkProblem(message: "The recording is paused. Resume it to say a change.")

    init(transcriber: LiveTranscriber, transcription: TranscriptionService,
         isPaused: @escaping () -> Bool, language: @escaping () -> String) {
        self.transcriber = transcriber
        self.transcription = transcription
        self.isPaused = isPaused
        self.language = language
    }

    var talks: [TalkRange] { transcriber.talkRanges }

    func start() async throws {
        guard !isPaused() else { throw Self.pausedProblem }
        guard transcriber.beginTalk() else { throw TalkProblem(message: "Mila isn't listening yet. Try again in a moment.") }
    }

    func finish() async throws -> String {
        try? await Task.sleep(for: tail)
        // Cancelled meanwhile: that ended the talk, and another may be open.
        guard !Task.isCancelled else { return "" }
        return try await transcription.words(in: transcriber.endTalk(), language: language(),
                                             speechGate: transcriber.speechGate)
    }

    func cancel() { transcriber.endTalk() }
}

/// "Say a change" on a past recording: opens the microphone for a moment, the
/// way dictation does.
@MainActor
final class MicrophoneTalk: TalkCapture {
    private let transcription: TranscriptionService
    private let isRecording: () -> Bool
    private let language: () -> String
    private var session: Session?

    init(transcription: TranscriptionService, isRecording: @escaping () -> Bool, language: @escaping () -> String) {
        self.transcription = transcription
        self.isRecording = isRecording
        self.language = language
    }

    var talks: [TalkRange] { [] }

    func start() async throws {
        guard !isRecording() else {
            throw TalkProblem(message: "A recording is running, and your words would end up in it. Stop it first.")
        }
        let session = Session()
        self.session = session
        do {
            try await session.start()
        } catch {
            if self.session === session { self.session = nil }
            throw error
        }
    }

    func finish() async throws -> String {
        guard let session else { return "" }
        let samples = await session.finish()
        if self.session === session { self.session = nil }
        return try await transcription.words(in: samples, language: language(), speechGate: nil)
    }

    func cancel() {
        session?.cancel()
        session = nil
    }

    /// One time the microphone is open.
    @MainActor
    private final class Session {
        private let recorder = MicrophoneRecorder()
        private let token = CaptureStartCancellation()
        private var starting: Task<Void, Error>?
        private var reading: Task<Void, Never>?
        private var samples: [Float] = []

        func start() async throws {
            let task = Task { @MainActor [self] in
                guard await recorder.requestAccess() else {
                    throw TalkProblem(message: "Mila isn't allowed to use the microphone. Turn it on in System Settings, Privacy & Security.")
                }
                try await recorder.start(cancellation: token)
                guard !token.isCancelled else {
                    await recorder.stop()
                    throw CancellationError()
                }
                reading = Task { [recorder] in
                    for await buffer in recorder.audioStream {
                        samples.append(contentsOf: AudioConvert.samples(from: buffer))
                    }
                }
            }
            starting = task
            try await task.value
        }

        func finish() async -> [Float] {
            _ = try? await starting?.value
            try? await Task.sleep(for: .milliseconds(200))
            // Bounded: closing the microphone can get stuck in CoreAudio.
            _ = await DictationController.waitAtMost(DictationController.recorderTeardownDeadline) { [recorder] in
                await recorder.stop()
            }
            reading?.cancel()
            return samples
        }

        func cancel() {
            token.cancel()
            reading?.cancel()
            samples = []
            Task { await recorder.stop() }
        }
    }
}

private extension TranscriptionService {
    /// What was said in `samples`, with the engine the user chose. Empty when
    /// there was no speech.
    func words(in samples: [Float], language: String, speechGate: SileroVAD?) async throws -> String {
        let length = Double(samples.count) / WhisperAudioFormat.sampleRate
        guard length > 0.25, !AudioSignal.isSilent(samples) else { return "" }
        if let speechGate, await speechGate.containsSpeech(samples) == false { return "" }
        switch await transcribeLiveSegments(samples: LiveTranscriber.paddedUtterance(samples), language: language, audioCtx: 0) {
        case .transcribed(let segments):
            // Whatever "was said" in the added silence wasn't.
            return segments.filter { $0.start < length }.map(\.text).joined(separator: " ")
        case .skipped:
            return ""
        case .connectionUnavailable:
            throw TalkProblem(message: "Mila can't reach the transcription server, so it couldn't hear the change.")
        case .failed:
            throw TalkProblem(message: "Mila couldn't turn that into text.")
        }
    }
}

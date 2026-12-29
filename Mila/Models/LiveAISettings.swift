import Foundation
import Combine

/// Settings for the live transcript, and for how the AI writes: its language,
/// the summary prompt and the notes for the current meeting.
///
/// "Live AI" is the feature's old name. The keys keep it, because
/// configuration profiles and `.milaconfig` files use them.
@MainActor
final class LiveAISettings: ObservableObject {
    // `enabled` and `model` are manageable by a configuration profile
    // (`ManagedSettings`): computed over private `@Published` storage so a
    // locked write is refused before anything is stored, published or
    // persisted.
    @Published private var storedEnabled: Bool
    @Published private var storedModel: String

    var enabled: Bool {
        get { storedEnabled }
        set {
            guard !isManaged(.liveAIEnabled) else { return }
            storedEnabled = newValue
            defaults.set(newValue, forKey: Keys.enabled)
        }
    }

    /// Drawing a conversation is what is left of "Live AI", so an organization
    /// that turned Live AI off doesn't get it. The user's own old switch
    /// doesn't count: drawings are made only on a click.
    var allowsVisuals: Bool { managed.liveAIEnabled != false }

    /// The administrator-forced fields, if any. Empty (`ManagedSettings.empty`)
    /// unless `MilaApp` passes the system's managed preferences. Only
    /// `enabled` and `model` are manageable — the same two a `.milaconfig`
    /// carries.
    private let managed: ManagedSettings

    /// Whether a configuration profile locks `field` (see `ManagedSettings`).
    func isManaged(_ field: ManagedField) -> Bool { managed.isManaged(field) }

    /// Snapshot of the host Mac's hardware identity. Injected in tests
    /// (so `isLiveAIAvailable` can be exercised without a real
    /// MacBook Air); defaults to `SystemCapabilities.live` in
    /// production. The choice is made at init time and never
    /// reassigned — hardware doesn't change at runtime.
    let capabilities: SystemCapabilities

    /// Model name passed to the CLI as `--model <value>`. Empty string ==
    /// "let the CLI pick" — typically the CLI's last-configured model. The
    /// UI nudges the user toward a cheap model via the placeholder.
    var model: String {
        get { storedModel }
        set {
            guard !isManaged(.liveAIModel) else { return }
            storedModel = newValue
            defaults.set(newValue, forKey: Keys.model)
        }
    }

    /// Tick frequency in seconds. The Live transcriber + LLM run on this
    /// cadence; lowering it costs more LLM calls (and more whisper CPU).
    @Published var chunkSeconds: Double {
        didSet { defaults.set(chunkSeconds, forKey: Keys.chunkSeconds) }
    }

    /// When true, the live transcriber routes audio through a VAD
    /// instead of cutting on a fixed time interval. Whisper runs once
    /// per detected utterance (on silence ≥400ms), capped at 25s for
    /// monologues. Off by default for now — opt-in beta until we've
    /// tuned the RMS threshold against real recordings.
    @Published var useVAD: Bool {
        didSet { defaults.set(useVAD, forKey: Keys.useVAD) }
    }

    /// When true (and `useVAD` is on), each RMS-detected utterance is
    /// re-checked by the bundled Silero neural VAD before it reaches
    /// whisper. Utterances that contain no actual human speech (room
    /// noise, music, keyboard, AC hum that cleared the energy cutoff)
    /// are dropped, which kills the "whisper hallucinates filler on
    /// silence/noise" problem (e.g. the Hebrew `תודה רבה אדוני יושב
    /// ראש הכנסת`). On by default — the model is ~0.9 MB and the check
    /// is a few ms per utterance, and it *saves* CPU by skipping
    /// whisper on noise-only segments. Escape hatch for the rare case
    /// where it clips genuinely quiet speech. Only meaningful when
    /// `useVAD` is on (the fixed-timer path has no per-utterance gate).
    @Published var useNeuralVAD: Bool {
        didSet { defaults.set(useNeuralVAD, forKey: Keys.useNeuralVAD) }
    }

    /// When true, the recording UI stays on the Home screen (just a
    /// Stop button) instead of switching to the
    /// live page (`LiveRecordingView`). Transcription + summary continue to run in the
    /// background and are saved when the recording stops. Useful for
    /// lower-power Macs (MacBook Air etc.) where the live pane's
    /// continuous rendering competes with whisper for CPU.
    @Published var backgroundMode: Bool {
        didSet { defaults.set(backgroundMode, forKey: Keys.backgroundMode) }
    }

    /// Whether recordings are transcribed live, while they run. Default ON.
    /// OFF is the low-CPU mode: a recording only captures audio — no live
    /// whisper, no live speaker-diarization daemon (~1 GB of pyannote/torch),
    /// no Live AI loop — and is transcribed by the ordinary batch pass after
    /// Stop. Unlike `backgroundMode`, which only hides the live pane, this
    /// actually takes the work off the CPU during the call.
    ///
    /// Read once per recording, at record start (see
    /// `QuickActionsController.recordingRunsLivePipeline`); flipping it
    /// mid-recording applies to the next one.
    @Published var transcribeWhileRecording: Bool {
        didSet { defaults.set(transcribeWhileRecording, forKey: Keys.transcribeWhileRecording) }
    }

    /// Override that lets a user opt into Live AI on hardware the
    /// auto-detect rules excluded (MacBook Air etc.). Off by default —
    /// the auto-detect is right for most users. Surfaced as an
    /// "Override hardware gate" toggle inside the "Disabled on this
    /// Mac" notice block in Settings so it's only visible when
    /// relevant. With ANE encoder offload landed, the actual realtime
    /// budget on Airs is much closer to fast Macs than when the gate
    /// was first added; this toggle lets us collect signal without
    /// flipping the default for everyone.
    @Published var forceLiveAIOnLowEndHardware: Bool {
        didSet { defaults.set(forceLiveAIOnLowEndHardware, forKey: Keys.forceLowEnd) }
    }

    /// Speaker-similarity cosine threshold. ≥ this is the same speaker;
    /// below is a new speaker. 0.75 is a reasonable starting point for
    /// pyannote/embedding output.
    @Published var speakerSimilarityThreshold: Double {
        didSet { defaults.set(speakerSimilarityThreshold, forKey: Keys.simThreshold) }
    }

    /// Background notes for the CURRENT meeting only — an agenda, a list
    /// of attendees, acronyms the model won't know. Injected into every
    /// summary as a clearly-labelled non-transcript block (see
    /// `AIAnswer.prompt(_:withNotes:)`) and cleared by
    /// `QuickActionsController.stopRecording` when the recording ends.
    ///
    /// Deliberately NOT persisted to `UserDefaults` and deliberately not
    /// part of `prompt`. Both properties are what makes this safe:
    /// users used to paste the agenda into the `prompt` editor in
    /// Settings, which is a permanent template — so every LATER recording
    /// was told the previous meeting's agenda was its context and the
    /// model produced a blended "previous call + this call" summary plus
    /// action items lifted straight from the stale agenda (stamped
    /// `timestamp_seconds: 0`, since they were never said out loud).
    /// In-memory + cleared-at-stop means a meeting's context can never
    /// reach another meeting, even across an app relaunch: after a quit
    /// during a recording, `RecordingNote` gives it to that recording's
    /// summary and never back to this field.
    @Published var meetingContext: String = ""

    /// Output language for the LLM's summary and action items.
    /// Default English. The recording can still be in any language —
    /// this only controls what the AI's commentary comes back in.
    @Published var outputLanguage: OutputLanguage {
        didSet { defaults.set(outputLanguage.rawValue, forKey: Keys.outputLanguage) }
    }

    /// Whether this Mac is fast enough on its own, before the user's override.
    var isHardwareCapable: Bool { capabilities.isLiveAIRecommended }

    /// Whether Live AI's live-transcript / action-items pane should be
    /// offered on this hardware. False on MacBook Air (whisper +
    /// pyannote together are too slow on Air-class chips to feel
    /// real-time); true on every other Mac. Independent of the user's
    /// `enabled` toggle and of whether the LLM CLI is configured —
    /// this is purely "is the feature reachable on this machine."
    ///
    /// The user's `enabled` preference is still persisted across
    /// launches (it round-trips even when unavailable), so taking the
    /// app from a slow Mac back to a fast Mac restores the previous
    /// state without surprises.
    var isLiveAIAvailable: Bool {
        capabilities.isLiveAIRecommended || forceLiveAIOnLowEndHardware
    }

    /// Whether the next recording runs the live pipeline: the hardware allows
    /// it AND the user hasn't turned live transcription off. Kept separate
    /// from `isLiveAIAvailable` on purpose — that one is purely "can this Mac
    /// do it" and drives the "gated off on Air-class chips" notice, which a
    /// user who simply switched live transcription off must not see.
    var runsLivePipeline: Bool {
        isLiveAIAvailable && transcribeWhileRecording
    }

    /// Whether Live AI is currently ready to actually run — i.e. the
    /// hardware supports it AND the user has an LLM CLI configured.
    /// The user's `enabled` toggle is intentionally NOT part of this
    /// gate: callers compose `isLiveAIReady && enabled` themselves so
    /// the readiness signal can also be used to grey out the toggle
    /// in Settings without flipping the persisted preference.
    func isLiveAIReady(llmConfigured: Bool) -> Bool {
        llmConfigured && isLiveAIAvailable
    }

    /// Prompt used for the post-recording one-shot summary. This fires
    /// after a recording finishes whenever the LLM CLI is configured —
    /// not just when Live AI mode was on during the recording — so every
    /// recording ends up with a summary even if the user never opted
    /// into the live split-pane UI. Kept separate from `prompt` (the
    /// Live AI tick prompt) because the live prompt asks for a JSON
    /// envelope with action items, which is overkill for a one-shot
    /// plain-text summary. `{{LANGUAGE}}` is substituted at send time
    /// the same way `prompt` does.
    @Published var summaryPrompt: String {
        didSet { defaults.set(summaryPrompt, forKey: Keys.summaryPrompt) }
    }

    /// `auto` is the language that was spoken, the right default since most
    /// users won't change the setting and a meeting in Hebrew shouldn't get
    /// English action items.
    enum OutputLanguage: RawRepresentable, Hashable, Identifiable {
        case auto
        case language(RecordingLanguage)

        static let english = OutputLanguage.language(.english)
        static let hebrew = OutputLanguage.language(.hebrew)

        init?(rawValue: String) {
            if rawValue == "auto" { self = .auto; return }
            guard let language = RecordingLanguage(rawValue: rawValue) else { return nil }
            self = .language(language)
        }

        var rawValue: String { language?.rawValue ?? "auto" }
        var id: String { rawValue }

        /// Nil for `auto`.
        var language: RecordingLanguage? {
            if case .language(let language) = self { return language }
            return nil
        }

        var displayName: String { language?.displayName ?? "Auto" }
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard,
         capabilities: SystemCapabilities = .live,
         managed: ManagedSettings = .empty) {
        self.defaults = defaults
        self.capabilities = capabilities
        self.managed = managed
        // Default ON: users who never touched the toggle should get
        // the LLM summary/action-items pane. If their LLM CLI isn't
        // configured, `isLiveAIReady` still gates everything down to
        // a no-op, so this is safe. A managed value wins over both.
        self.storedEnabled = managed.liveAIEnabled ?? (defaults.object(forKey: Keys.enabled) as? Bool) ?? true
        self.storedModel = managed.liveAIModel ?? defaults.string(forKey: Keys.model) ?? Self.defaultModel
        // Migrate pre-1.6.1 persisted values (default was 5s, range 3-20s).
        // 5s windows cut words mid-utterance and made the trailing-window
        // merge stitch together inconsistent segments. Only values below
        // the current slider minimum (15s) are treated as stale — 15 and
        // 20 are legal choices on today's 15-60s slider and must survive
        // a relaunch, so they can't be used as a migration marker.
        let raw = defaults.double(forKey: Keys.chunkSeconds)
        self.chunkSeconds = raw >= 15.0 ? raw : 30.0
        // Default 20s. `double(forKey:)` returns 0 for an unset key, and
        // 0 is also the legitimate "disable the floor" value — so use a
        // sentinel via object(forKey:) to tell "never set" (→ 20) apart
        // from "user explicitly chose 0".
        // Default ON: users who never touched the toggle get the
        // cleaner-boundary VAD path. Explicit false is preserved.
        self.useVAD = defaults.object(forKey: Keys.useVAD) as? Bool ?? true
        // Default ON: the neural-VAD gate is a strict quality win
        // (drops noise-only utterances that whisper would hallucinate
        // on) and a CPU win (skips whisper on those). Explicit false
        // is preserved for users who turned it off.
        self.useNeuralVAD = defaults.object(forKey: Keys.useNeuralVAD) as? Bool ?? true
        self.backgroundMode = defaults.bool(forKey: Keys.backgroundMode)
        // Default ON — today's behaviour. Explicit false is preserved.
        self.transcribeWhileRecording = defaults.object(forKey: Keys.transcribeWhileRecording) as? Bool ?? true
        self.forceLiveAIOnLowEndHardware = defaults.bool(forKey: Keys.forceLowEnd)
        let sim = defaults.double(forKey: Keys.simThreshold)
        if defaults.bool(forKey: Keys.simThresholdMigrated) {
            self.speakerSimilarityThreshold = sim > 0 ? sim : 0.55
        } else {
            // One-shot migration of the old 0.75 default — too strict for
            // wespeaker on 1-5s VAD utterances; same-speaker cosine sim at
            // that length sits in 0.5-0.7, so 0.75 split every utterance
            // into a new SPEAKER_NN. Treat values >= 0.7 as "old default,
            // migrate" — but only ONCE: the Settings slider legitimately
            // offers up to 0.95, so re-running this on every launch would
            // silently discard a user's chosen threshold. The flag (plus
            // writing the migrated value back) makes later >= 0.7 values
            // stick.
            let migrated = (sim > 0 && sim < 0.7) ? sim : 0.55
            self.speakerSimilarityThreshold = migrated
            defaults.set(migrated, forKey: Keys.simThreshold)
            defaults.set(true, forKey: Keys.simThresholdMigrated)
        }
        let langRaw = defaults.string(forKey: Keys.outputLanguage) ?? OutputLanguage.auto.rawValue
        self.outputLanguage = OutputLanguage(rawValue: langRaw) ?? .auto
        // Migrate users still on the pre-1.8.x concise default up to the
        // richer `defaultSummaryPrompt`. A nil value (never set) or an exact
        // match of the old default both adopt the new default; any other
        // value is a user customisation and is preserved as-is. Idempotent:
        // the migration is a pure read (we don't write the default back), so
        // a later prompt revision can migrate the same way.
        let storedSummaryPrompt = defaults.string(forKey: Keys.summaryPrompt)
        if let stored = storedSummaryPrompt, stored != Self.legacySummaryPromptV1 {
            self.summaryPrompt = stored
        } else {
            self.summaryPrompt = Self.defaultSummaryPrompt
        }
    }

    /// Default model. Currently `claude-sonnet-4-6` — better
    /// summarisation quality than Haiku at modest extra cost. Users
    /// on cursor-agent can override in Settings if their CLI accepts
    /// a different model name.
    static let defaultModel = "claude-sonnet-4-6"

    /// Default one-shot summary prompt. Plain-text, meeting-style — this
    /// runs ONCE against the full transcript after a recording finishes, so
    /// the prompt can assume the model has the complete picture. The one-shot
    /// caller (`RecordingSummarizer`) appends the action-items contract at
    /// send time, so this prompt only governs the SUMMARY content/style.
    /// `{{LANGUAGE}}` is substituted at send time.
    ///
    /// Depth deliberately matches the pre-#87 live summary: an overview, the
    /// main topics with their key points, decisions made, and — when the
    /// conversation centres on specific people / projects / items — a
    /// per-item breakdown so each one's situation and next steps are clear.
    static let defaultSummaryPrompt = """
You are summarizing a meeting transcript. Output everything in {{LANGUAGE}}.

Write a thorough summary for someone who did not attend. Cover:
  • A short overview of what the meeting was about.
  • The main topics discussed, with the key points for each.
  • Any decisions that were made.
  • When the conversation centres on specific people, projects, or items,
    break the summary down per person / topic so each one's situation and
    the next steps for it are clear.

Use short paragraphs or bullet points, and **bold** the key names and
topics so the summary is easy to skim. Be comprehensive but do not repeat
yourself. Do NOT include a preamble like "Here is the summary"; start
directly with the content.
"""

    /// The pre-1.8.x concise default. Kept verbatim so `init` can migrate a
    /// user still on the old default up to `defaultSummaryPrompt` without
    /// clobbering a genuinely customised prompt. Do not edit — changing it
    /// would break the migration match. (Retire once enough releases have
    /// passed that no one is on the old default.)
    static let legacySummaryPromptV1 = """
You are summarizing a meeting transcript. Output everything in {{LANGUAGE}}.

Read the transcript below and produce a concise summary suitable for
someone who didn't attend the meeting. Cover:
  • What was discussed (the main topics).
  • Any decisions that were made.
  • Any action items or follow-ups that came up.

Keep it short — a few bullet points or a short paragraph is fine. Do
NOT include a preamble like "Here is the summary"; start directly with
the content.
"""

    private enum Keys {
        static let enabled = "liveAI.enabled"
        static let model = "liveAI.model"
        static let chunkSeconds = "liveAI.chunkSeconds"
        static let useVAD = "liveAI.useVAD"
        static let useNeuralVAD = "liveAI.useNeuralVAD"
        static let backgroundMode = "liveAI.backgroundMode"
        static let transcribeWhileRecording = "liveAI.transcribeWhileRecording"
        static let forceLowEnd = "liveAI.forceOnLowEndHardware"
        static let simThreshold = "liveAI.speakerSimilarityThreshold"
        static let simThresholdMigrated = "liveAI.speakerSimilarityThreshold.migrated"
        static let outputLanguage = "liveAI.outputLanguage"
        static let summaryPrompt = "liveAI.summaryPrompt"
    }
}

/// One task from a recording, found by the AI. `id` is the AI's own.
struct ActionItem: Identifiable, Hashable, Codable {
    let id: String
    var text: String
    var speaker: String?
    var timestampSeconds: Double
    var source: Source
    var addedAt: Date
    /// Ticked off by the user. Nil, not false, while it is open, so items
    /// nobody ticked are stored exactly as before.
    var isDone: Bool?

    enum Source: String, Codable {
        case llmInferred = "inferred"
        case voiceCommand = "voice_command"
    }
}

import Foundation

/// Read-only mirror of one entry in the app's `recordings.json`.
///
/// The app's `Recording` type stays in the app target (its init is
/// referenced across dozens of files); this mirror exists so the external
/// mila-mcp helper can decode the store without linking app code. Every
/// field the app encodes must decode here — guarded by
/// `StoredRecordingDriftTests` in MilaTests, which encodes a fully
/// populated app `Recording` and asserts this type round-trips it —
/// **including the nested `segments` and `actionItems` element types**,
/// which encode as objects and so are invisible to a top-level key-set
/// comparison. Decoding is deliberately lenient (`decodeIfPresent` +
/// defaults) so an older helper never chokes on a newer app's additions.
public struct StoredRecording: Codable, Identifiable, Sendable {
    /// The app's `TranscriptSegment` also persists an `id` UUID. It is
    /// deliberately NOT mirrored: it is minted by `TranscriptSegment`'s
    /// default initializer purely to give SwiftUI lists a stable identity,
    /// it is regenerated wholesale by a re-transcription, and no MCP tool
    /// accepts a segment id. Mirroring it would advertise an addressability
    /// the app does not offer. Recorded in `StoredRecordingDriftTests`'
    /// nested allowlist so the tripwire stays armed for every OTHER field.
    public struct Segment: Codable, Equatable, Sendable, TimedSpeakerTextSegment {
        public var start: Double
        public var end: Double
        public var text: String
        public var speaker: String?

        public init(start: Double, end: Double, text: String, speaker: String? = nil) {
            self.start = start
            self.end = end
            self.text = text
            self.speaker = speaker
        }

        private enum CodingKeys: String, CodingKey { case start, end, text, speaker }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            start = try c.decodeIfPresent(Double.self, forKey: .start) ?? 0
            end = try c.decodeIfPresent(Double.self, forKey: .end) ?? 0
            text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
            speaker = try c.decodeIfPresent(String.self, forKey: .speaker)
        }
    }

    public struct ActionItem: Codable, Sendable {
        /// The app's `ActionItem.id` — chosen by the LLM and stable across
        /// Live-AI ticks so the app can dedupe. Mirrored because the app
        /// persists it, **not** as a client-facing handle: it is unique
        /// only within one recording's list (the model happily emits "1",
        /// "2"), so no tool takes it as an argument.
        public var id: String
        public var text: String
        public var speaker: String?
        public var timestampSeconds: Double?
        /// Raw value of the app's `ActionItem.Source`: `voice_command` when
        /// the speaker dictated the item out loud, `inferred` when the model
        /// derived it from the conversation. Kept as a string so a future
        /// case added by the app doesn't fail the decode.
        ///
        /// This is the field whose absence actually cost something: without
        /// it every item read over MCP looked equally authoritative, and a
        /// client answering "what did I commit to?" could not tell a
        /// spoken commitment from a model's guess.
        public var source: String
        /// When the item first appeared in the app's Live-AI list. Wall
        /// clock, not an offset into the recording — `timestampSeconds` is
        /// the in-recording position. Mirrored for completeness; the tool
        /// surface exposes the offset, which is what a client can act on.
        public var addedAt: Date?
        /// Ticked off by the user on the recording's page.
        public var isDone: Bool?

        public init(id: String = "", text: String, speaker: String? = nil,
                    timestampSeconds: Double? = nil, source: String = "",
                    addedAt: Date? = nil, isDone: Bool? = nil) {
            self.id = id
            self.text = text
            self.speaker = speaker
            self.timestampSeconds = timestampSeconds
            self.source = source
            self.addedAt = addedAt
            self.isDone = isDone
        }

        private enum CodingKeys: String, CodingKey {
            case id, text, speaker, timestampSeconds, source, addedAt, isDone
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
            text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
            speaker = try c.decodeIfPresent(String.self, forKey: .speaker)
            timestampSeconds = try c.decodeIfPresent(Double.self, forKey: .timestampSeconds)
            source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
            addedAt = try c.decodeIfPresent(Date.self, forKey: .addedAt)
            isDone = try c.decodeIfPresent(Bool.self, forKey: .isDone)
        }
    }

    /// Mirror of the app's `Recording.RetranscriptionPriorState`: what a
    /// recording that already had a transcript looked like before the user
    /// started a re-transcription of it, kept on the row so a Stop after a
    /// relaunch can still put the transcript's own language and model back.
    /// Present only while the re-run is `pending`/`running`. Mirrored because
    /// the app persists it — no tool exposes it today, though it is the
    /// honest answer to "what language is this text in?" while a re-run in
    /// the other language is in flight.
    public struct RetranscriptionPriorState: Codable, Equatable, Sendable {
        /// Raw value of the app's `TranscriptionStatus` the row will go back to.
        public var status: String
        public var language: String
        public var modelName: String?
        public var transcriptionDeferredAt: Date?

        public init(status: String = "", language: String = "", modelName: String? = nil,
                    transcriptionDeferredAt: Date? = nil) {
            self.status = status
            self.language = language
            self.modelName = modelName
            self.transcriptionDeferredAt = transcriptionDeferredAt
        }

        private enum CodingKeys: String, CodingKey {
            case status, language, modelName, transcriptionDeferredAt
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
            language = try c.decodeIfPresent(String.self, forKey: .language) ?? ""
            modelName = try c.decodeIfPresent(String.self, forKey: .modelName)
            transcriptionDeferredAt = try c.decodeIfPresent(Date.self, forKey: .transcriptionDeferredAt)
        }
    }

    /// Mirror of the app's `UntranscribedSpan`: seconds of the recording's
    /// audio that are missing from its transcript because transcribing them
    /// failed during the recording and again when it was finalized (the
    /// remote server was unreachable). Mirrored because the app persists it —
    /// it is what says a transcript is knowingly incomplete.
    public struct UntranscribedSpan: Codable, Equatable, Sendable {
        public var start: Double
        public var end: Double
        /// True when the app could not read this span's audio back from the
        /// file, so no retry can recover it.
        public var unreadable: Bool?

        public init(start: Double, end: Double, unreadable: Bool? = nil) {
            self.start = start
            self.end = end
            self.unreadable = unreadable
        }

        private enum CodingKeys: String, CodingKey { case start, end, unreadable }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            start = try c.decodeIfPresent(Double.self, forKey: .start) ?? 0
            end = try c.decodeIfPresent(Double.self, forKey: .end) ?? 0
            unreadable = try? c.decodeIfPresent(Bool.self, forKey: .unreadable)
        }
    }

    public var id: UUID
    public var title: String
    public var createdAt: Date
    public var duration: Double
    /// Raw value of the app's `RecordingSource` (`microphone` /
    /// `systemAudio` / `meeting` / `voiceMemo`). Kept as a string so a
    /// future source added by the app doesn't fail the decode.
    public var source: String
    public var audioFileName: String
    /// Raw value of the app's `TranscriptionStatus` (`pending` / `running`
    /// / `completed` / `failed`).
    public var status: String
    public var language: String
    public var modelName: String?
    public var segments: [Segment]
    public var deletedAt: Date?
    public var folder: String?
    public var appName: String?
    /// The captured app's bundle identifier (`us.zoom.xxx`), recorded
    /// alongside `appName`. Mirrored because it is the AUTHORITATIVE app
    /// signal: `appName` is a localized display string, this one is stable
    /// and machine-matchable. Exposing only the display name would give an
    /// MCP client the fuzzy half and withhold the exact half.
    public var appBundleID: String?
    public var summary: String?
    public var actionItems: [ActionItem]?
    /// Raw diarizer ID (`SPEAKER_00`) → user-assigned display name.
    public var speakerNames: [String: String]
    /// The app's per-recording override of the language its `summary` and
    /// `actionItems` are written in (`"he"` / `"en"`), when the user set
    /// one; nil means the app's global output-language setting applied.
    /// Kept as a string so a language the app adds later doesn't fail the
    /// decode. Mirrored because the app persists it — not exposed by any
    /// tool today (the summary text speaks for itself).
    public var summaryLanguage: String?
    /// Display name of the Mila user who shared this recording as a
    /// `.milashare` bundle; nil for recordings this Mac captured itself.
    /// Attribution, not provenance of the audio — `source` still says how
    /// the recording was captured.
    public var sharedBy: String?
    /// When that bundle was exported (the sender's clock). Set with `sharedBy`.
    public var sharedAt: Date?
    /// When the user stopped this recording's transcription to run it later.
    /// Non-nil only on a `failed` row that hasn't been through a full pass —
    /// no transcript, or only a live draft — and it is what tells "the user
    /// chose not to transcribe this yet" apart from a genuine failure.
    public var transcriptionDeferredAt: Date?
    /// See `RetranscriptionPriorState`. Nil unless a re-transcription of a
    /// row that already had a transcript is in flight.
    public var retranscriptionPriorState: RetranscriptionPriorState?
    /// See `UntranscribedSpan`. Nil when the transcript covers the whole
    /// recording (the app omits the key then).
    public var untranscribedSpans: [UntranscribedSpan]?
    /// Inline transcript on legacy records only; current records keep the
    /// text in the `.txt` sidecar and omit this key.
    public var legacyFullText: String?

    public var isTrashed: Bool { deletedAt != nil }
    public var isTranscriptionDeferred: Bool { transcriptionDeferredAt != nil }

    /// Whether a re-transcription of a row that already had a transcript is
    /// in flight — the transcript on disk is still the EARLIER one. Same
    /// definition as the app's `Recording.isRetranscriptionInFlight`: the row
    /// is pending/running and the prior status is a settled one (all the
    /// app ever captures).
    public var isRetranscriptionInFlight: Bool {
        guard let before = retranscriptionPriorState else { return false }
        return (status == "pending" || status == "running")
            && (before.status == "completed" || before.status == "failed")
    }

    /// The language of the transcript this row currently holds. Normally
    /// `language`; while a re-run is in flight it is the prior state's,
    /// because the app switches `language` to the re-run's the moment the
    /// re-run is queued, long before any new text exists (island-io/mila#330).
    public var transcriptLanguage: String {
        if isRetranscriptionInFlight, let before = retranscriptionPriorState,
           !before.language.isEmpty {
            return before.language
        }
        return language
    }

    /// Sidecar names, derived from `audioFileName` the same way the app does.
    public var transcriptFileName: String {
        (audioFileName as NSString).deletingPathExtension + ".txt"
    }
    public var summaryFileName: String {
        (audioFileName as NSString).deletingPathExtension + ".summary.txt"
    }

    /// Display names of this recording's diarized speakers (raw IDs
    /// resolved through `speakerNames`; unnamed IDs stay raw), in
    /// first-spoken order.
    public var speakerDisplayNames: [String] {
        var seen = Set<String>()
        var names: [String] = []
        for seg in segments {
            guard let raw = seg.speaker else { continue }
            let resolved = speakerNames[raw] ?? raw
            if seen.insert(resolved).inserted { names.append(resolved) }
        }
        return names
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, createdAt, duration, source, audioFileName,
             status, language, modelName, segments, deletedAt, folder, appName,
             summary, actionItems, speakerNames, appBundleID, summaryLanguage,
             sharedBy, sharedAt, transcriptionDeferredAt, retranscriptionPriorState,
             untranscribedSpans
        case legacyFullText = "fullText"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
        duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        audioFileName = try c.decodeIfPresent(String.self, forKey: .audioFileName) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? ""
        modelName = try c.decodeIfPresent(String.self, forKey: .modelName)
        segments = try c.decodeIfPresent([Segment].self, forKey: .segments) ?? []
        deletedAt = try c.decodeIfPresent(Date.self, forKey: .deletedAt)
        folder = try c.decodeIfPresent(String.self, forKey: .folder)
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        appBundleID = try c.decodeIfPresent(String.self, forKey: .appBundleID)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        actionItems = try c.decodeIfPresent([ActionItem].self, forKey: .actionItems)
        speakerNames = try c.decodeIfPresent([String: String].self, forKey: .speakerNames) ?? [:]
        summaryLanguage = try c.decodeIfPresent(String.self, forKey: .summaryLanguage)
        sharedBy = try c.decodeIfPresent(String.self, forKey: .sharedBy)
        sharedAt = try c.decodeIfPresent(Date.self, forKey: .sharedAt)
        transcriptionDeferredAt = try c.decodeIfPresent(Date.self, forKey: .transcriptionDeferredAt)
        // `try?`: bookkeeping no tool reads must never cost the helper the
        // whole store (the decode is all-or-nothing).
        retranscriptionPriorState = try? c.decodeIfPresent(RetranscriptionPriorState.self,
                                                           forKey: .retranscriptionPriorState)
        untranscribedSpans = try? c.decodeIfPresent([UntranscribedSpan].self,
                                                    forKey: .untranscribedSpans)
        legacyFullText = try c.decodeIfPresent(String.self, forKey: .legacyFullText)
    }

    public init(id: UUID = UUID(), title: String, createdAt: Date, duration: Double = 0,
                source: String = "microphone", audioFileName: String, status: String = "completed",
                language: String = "en", modelName: String? = nil, segments: [Segment] = [],
                deletedAt: Date? = nil, folder: String? = nil, appName: String? = nil,
                appBundleID: String? = nil,
                summary: String? = nil, actionItems: [ActionItem]? = nil,
                speakerNames: [String: String] = [:], summaryLanguage: String? = nil,
                sharedBy: String? = nil, sharedAt: Date? = nil,
                transcriptionDeferredAt: Date? = nil,
                retranscriptionPriorState: RetranscriptionPriorState? = nil,
                untranscribedSpans: [UntranscribedSpan]? = nil,
                legacyFullText: String? = nil) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.duration = duration
        self.source = source
        self.audioFileName = audioFileName
        self.status = status
        self.language = language
        self.modelName = modelName
        self.segments = segments
        self.deletedAt = deletedAt
        self.folder = folder
        self.appName = appName
        self.appBundleID = appBundleID
        self.summary = summary
        self.actionItems = actionItems
        self.speakerNames = speakerNames
        self.summaryLanguage = summaryLanguage
        self.sharedBy = sharedBy
        self.sharedAt = sharedAt
        self.transcriptionDeferredAt = transcriptionDeferredAt
        self.retranscriptionPriorState = retranscriptionPriorState
        self.untranscribedSpans = untranscribedSpans
        self.legacyFullText = legacyFullText
    }
}

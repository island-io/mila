import Foundation
import TranscriptionCore

enum RecordingSource: String, Codable, CaseIterable, Identifiable {
    case microphone
    case systemAudio
    case meeting
    /// Imported from the iPhone's Voice Memos app via the iCloud-synced
    /// folder on this Mac. Distinct from Mila's own mic capture (which is
    /// `.microphone`) so the origin is visible in the UI and so the sync
    /// importer can dedup these against `Recording.voiceMemoUniqueID`.
    case voiceMemo

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .microphone: return "Microphone"
        case .systemAudio: return "System audio"
        case .meeting: return "Meeting (mic + system)"
        case .voiceMemo: return "Voice Memo"
        }
    }

    var sfSymbol: String {
        switch self {
        case .microphone: return "mic.fill"
        case .systemAudio: return "speaker.wave.3.fill"
        case .meeting: return "person.2.wave.2.fill"
        case .voiceMemo: return "waveform"
        }
    }
}

enum TranscriptionStatus: String, Codable {
    case pending
    case running
    case completed
    case failed
}

/// A stretch of a recording's audio, in seconds from the start of the audio
/// file, that is NOT in its transcript because transcribing it failed —
/// the remote server was unreachable (or refused) for that utterance during
/// the recording and still was when the recording was finalized (#355). The
/// audio itself is on disk; "Retry missing parts" in the detail view
/// transcribes just these spans and inserts the result in time order.
struct UntranscribedSpan: Codable, Hashable, Sendable {
    var start: Double
    var end: Double
    /// True once the span's audio could not be read back from the file (past
    /// its end, unreadable, or digital silence where the live path heard
    /// sound). No upload can fix that, so the span is shown but never offered
    /// for retry again. Nil — and omitted from recordings.json — otherwise.
    var unreadable: Bool?

    init(start: Double, end: Double, unreadable: Bool? = nil) {
        self.start = start
        self.end = end
        self.unreadable = unreadable == true ? true : nil
    }

    /// Whether "Retry missing parts" can still do anything for this span.
    var isRetryable: Bool { isValid && unreadable != true }

    /// Finite, non-negative and non-empty. recordings.json is user-editable
    /// and synced; a NaN, infinite or inverted span would trap the first time
    /// it is turned into a frame count or a displayed duration, so invalid
    /// ones are dropped at decode and never written (`Recording.init(from:)`).
    var isValid: Bool {
        start.isFinite && end.isFinite && start >= 0 && end > start
            && end <= Self.maxSeconds
    }

    /// No recording is longer than a day; anything past it is a corrupt row.
    static let maxSeconds: Double = 24 * 60 * 60

    /// Zero for an invalid span, so a sum over spans can never go NaN.
    var duration: Double { isValid ? end - start : 0 }
}

struct Recording: Identifiable, Codable, Hashable {
    var id: UUID
    var title: String
    var createdAt: Date
    var duration: Double
    var source: RecordingSource
    /// File name (relative to recordings directory) of the .wav file.
    var audioFileName: String
    var status: TranscriptionStatus
    var language: String
    var modelName: String?
    var segments: [TranscriptSegment]
    /// Plain-text transcript. Persisted to a sidecar `.txt` file on disk
    /// (RecordingStore handles I/O); NOT encoded into recordings.json so the
    /// metadata blob stays small as the user accumulates recordings.
    var fullText: String
    /// When non-nil the recording is in the Trash.
    var deletedAt: Date?
    /// User-assigned folder. nil = unfiled. Flat namespace (no nesting).
    var folder: String?
    /// The captured app's name when the recording came from an app-audio
    /// (or meeting) capture — used to surface an app-specific badge (Zoom,
    /// Microsoft Teams, …) without re-deriving from the title. nil for
    /// microphone-only or system-wide system-audio captures.
    var appName: String?

    /// The captured app's bundle identifier, recorded alongside `appName`
    /// for app-audio (and meeting) captures. This — not the display name —
    /// is the authoritative signal for `detectedMeetingApp`: it's the same
    /// key Core Audio uses for live meeting detection, it isn't localized,
    /// and it can't be mangled by a rename. nil for microphone-only or
    /// system-wide captures, and for recordings saved before this field
    /// existed (those fall back to the `appName`/`title` substrings).
    var appBundleID: String?

    /// The summary the AI wrote. Nil until it is written.
    var summary: String?

    /// Action items surfaced by Live AI during the recording. nil when
    /// Live AI wasn't running; an empty array means it ran but produced
    /// nothing (rare — usually means the LLM CLI returned an error).
    var actionItems: [ActionItem]?

    /// Stable per-recording identifier from the iPhone Voice Memos library
    /// (`ZCLOUDRECORDING.ZUNIQUEID`) when `source == .voiceMemo`. The sync
    /// importer keys on this to skip recordings it already imported, so a
    /// rescan or app restart never re-imports the same memo. nil for every
    /// non-Voice-Memo recording.
    var voiceMemoUniqueID: String?

    /// The Voice Memos folder this memo was imported from, keyed by the
    /// stable `ZFOLDER.ZUUID`, or `Recording.voiceMemoUnfiledFolderID` for
    /// the unfiled bucket. Set only on `source == .voiceMemo` imports. Lets
    /// "un-selecting a folder removes its recordings" (issue #57) find every
    /// recording that came from a given folder without guessing.
    ///
    /// nil means "origin not recorded" — either a non-Voice-Memo recording or
    /// a memo imported before this field existed. Legacy nil is deliberately
    /// treated as unknown and never swept up by the un-select cleanup, so an
    /// upgrade can't mass-delete a user's older imports.
    var voiceMemoFolderUUID: String?

    /// User-assigned display names for diarized speakers, keyed by the raw
    /// diarizer ID (`SPEAKER_00` → "Daniel"). Segments keep their raw IDs —
    /// this map is a display overlay resolved at render/export time, so
    /// re-clustering tooling and the color palette stay keyed on stable IDs.
    /// Empty for recordings whose speakers were never renamed.
    var speakerNames: [String: String]

    /// Per-recording override of the language the AI summary and action
    /// items are written in — a `RecordingLanguage` raw value (`"he"`,
    /// `"en"`, …). nil means "follow Settings → AI → Output language",
    /// which is what every recording has until the user picks a language
    /// for it from the Summary language menu. Independent of `language`
    /// (the whisper model): a Hebrew meeting can carry an English summary.
    /// Survives re-transcription on purpose — it records what the user
    /// asked for, not what the transcript happened to be in.
    ///
    /// Read through `summaryLanguageOverride`, which refuses anything that
    /// is not a code Mila stores.
    var summaryLanguage: String?

    /// `summaryLanguage` as a `RecordingLanguage`, or nil when unset OR
    /// unrecognised. Deliberately `init(rawValue:)` rather than
    /// `RecordingLanguage.fromCode`: `fromCode` falls back to Hebrew for any
    /// unknown string, which would turn a hand-edited `"xx"` in
    /// recordings.json into a silent Hebrew override. Unknown → nil → the
    /// global setting applies (`bugbot-rules/untrusted-persisted-data.md`).
    var summaryLanguageOverride: RecordingLanguage? {
        summaryLanguage.flatMap(RecordingLanguage.init(rawValue:))
    }

    /// Display name of the person who shared this recording, when it arrived
    /// as a `.milashare` bundle rather than being recorded or imported here.
    /// nil for everything Mila captured itself. Attribution only — it does
    /// not change `source`, so a shared Zoom meeting is still a meeting.
    var sharedBy: String?

    /// When the bundle that brought this recording was exported (the
    /// sender's clock). Set together with `sharedBy`, nil otherwise.
    var sharedAt: Date?
    /// When the user stopped this recording's transcription to run it later
    /// ("Stop Transcribing"), before a full pass had finished — the row has no
    /// transcript, or only a live draft. Set only
    /// alongside `status == .failed`, which is what keeps the launch recovery
    /// sweep from restarting the run; this marker is what lets the UI say
    /// "stopped" instead of "failed". Cleared the moment a new pass starts.
    ///
    /// A field rather than a new `TranscriptionStatus` case on purpose: older
    /// builds decode `status` strictly and load recordings.json all-or-nothing,
    /// so one unknown status value would empty their whole library. An unknown
    /// KEY is ignored instead — an older build just reads the row as `.failed`.
    var transcriptionDeferredAt: Date?

    /// What a recording that already held a transcript looked like before
    /// the user started a re-transcription of it — the status, language and
    /// model that describe the transcript still on the row. Captured by
    /// `RecordingStore.prepareForRetranscription`, consumed by
    /// `markTranscriptionDeferred` when the user stops the re-run (the row
    /// goes back to exactly this, not to the language and model of the run
    /// that never finished), and cleared when a pass settles the row.
    ///
    /// Persisted on the row, not held in memory, because the re-run can
    /// outlive the process: "Re-transcribe in Hebrew" on an English
    /// recording, quit, relaunch — the recovery sweep hands the `.pending`
    /// row straight back to the worker, nothing calls
    /// `prepareForRetranscription` again — and a Stop after that must still
    /// know the transcript is English. In memory it didn't (island-io/mila#320).
    ///
    /// Non-nil only while the row is `.pending`/`.running` — a stop, a
    /// failure or a finished pass clears it. A stale value, should one
    /// survive (a crash between the status write and the clear), is
    /// harmless: only a stop or a failed pass reads it, and both need a
    /// `.pending`/`.running` row, which
    /// only `prepareForRetranscription` (which overwrites it) or the launch
    /// sweep (for which it is exactly right) produces.
    struct RetranscriptionPriorState: Codable, Hashable {
        var status: TranscriptionStatus
        var language: String
        var modelName: String?
        var transcriptionDeferredAt: Date?
        /// What the AI still had to do. "Re-process" replaces it with a wish
        /// of its own, which ends with the re-run.
        var pendingOrganizing: PendingOrganizing?
    }

    /// See `RetranscriptionPriorState`. Omitted from recordings.json when nil,
    /// so a row that was never re-transcribed encodes byte-identically to
    /// before the field existed; an older build ignores the key and reads the
    /// row as it always did. Mirrored in MilaKit's `StoredRecording`.
    var retranscriptionPriorState: RetranscriptionPriorState?

    /// Names proposed for still-unnamed speakers, waiting for the user to
    /// accept or dismiss them (issue #348) — see `SpeakerNameSuggestion`.
    /// Never applied on their own: accepting one goes through
    /// `RecordingStore.setSpeakerName`.
    ///
    /// Keyed by raw speaker id like `speakerNames`, so every pass that
    /// re-keys the ids clears it alongside the names (`TranscriptionService`'s
    /// pass merge, `QuickActionsController.applyRediarizedSpeakers`). Omitted
    /// from recordings.json when empty, so a row with none encodes
    /// byte-identically to before the field existed. Deliberately NOT
    /// mirrored in MilaKit's `StoredRecording` nor carried in a `.milashare`
    /// (see the allowlists in `StoredRecordingDriftTests` and
    /// `ShareManifestTests`): both expose confirmed names only.
    var speakerNameSuggestions: [SpeakerNameSuggestion]

    /// Audio the transcript is missing because transcribing it failed during
    /// the recording and again at finalize — see `UntranscribedSpan`. Nil (and
    /// omitted from recordings.json, so every complete row encodes exactly as
    /// before) when the transcript covers the whole recording. Cleared by a
    /// successful full pass (which re-transcribes everything) and shrunk by
    /// `TranscriptionService.retryUntranscribedSpans`. Mirrored in MilaKit's
    /// `StoredRecording`.
    var untranscribedSpans: [UntranscribedSpan]?

    /// The slides drawn of this conversation (#476), with the stretches of the
    /// audio that were said to Mila instead of the meeting. nil: never drawn.
    var visuals: VisualBoard?

    /// Why the last transcription pass failed, in words the user can act on
    /// — the server's own refusal ("Remote server returned HTTP 400: …
    /// too large for this model"), a missing model, unusable audio (#376).
    /// Before this a failed pass left only `.failed`, and the reason lived
    /// in a one-time alert that a background run (a Voice Memo import, the
    /// launch recovery sweep) usually raised with nobody looking.
    ///
    /// Set only together with `status == .failed` (`settleFailedPass`) and
    /// cleared when a new pass starts. Read it through
    /// `visibleTranscriptionFailureReason`, which also hides it under a
    /// stopped transcription. Omitted from recordings.json when nil, so
    /// every row that never failed encodes exactly as before.
    ///
    /// Deliberately NOT mirrored in MilaKit's `StoredRecording` nor carried
    /// in a `.milashare` (see the allowlists in `StoredRecordingDriftTests`
    /// and `ShareManifestTests`): it can quote a transcription server's
    /// response, and a 401 from OpenAI quotes the (masked) API key. It is the
    /// user's own failure for their own screen, not an MCP client's data.
    var transcriptionFailureReason: String?

    /// The name and folder the AI still owes this recording. Nil (and left
    /// out of recordings.json) for every other row. It is Mila's own to-do
    /// note, so it is neither mirrored in MilaKit nor shared.
    var pendingOrganizing: PendingOrganizing?

    /// The user typed this name, so processing the recording again keeps it.
    /// Left out of recordings.json when false, which is also what a row from
    /// before this existed says.
    var isNamedByUser = false

    /// `transcriptionFailureReason` when it describes the row as it is now:
    /// a failed, not stopped, transcription with a non-blank reason.
    var visibleTranscriptionFailureReason: String? {
        guard status == .failed, !isTranscriptionDeferred,
              let reason = transcriptionFailureReason?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !reason.isEmpty else { return nil }
        return reason
    }

    /// Longest stored failure reason. A server's error message is someone
    /// else's text of unbounded length; this keeps a pathological one from
    /// bloating recordings.json.
    static let maxFailureReasonLength = 500

    /// Set by the launch sweep when a row's audio is gone (`MilaApp`).
    static let missingAudioFailureReason =
        "The recording's audio file is missing, so it can't be transcribed."
    /// Set by `TranscriptionService` for audio too short or quiet to send.
    static let unusableAudioFailureReason =
        "The audio is too short or too quiet to transcribe."
    /// Set by `TranscriptionService` for audio that is exact digital silence
    /// from start to end: the microphone sent nothing at all, which a quiet
    /// room never produces. Almost always a MacBook recorded with its lid
    /// closed (#451), so the reason says so.
    static let silentAudioFailureReason =
        "The recording is completely silent: the microphone sent no sound at all. "
        + "A MacBook's built-in microphone is switched off while its lid is closed."

    /// Whether running Transcribe again could change the outcome. The
    /// reasons above describe the audio itself, so a retry fails the same
    /// way — the failed placeholder must not point the user at it.
    static func failureCanBeRetried(_ reason: String) -> Bool {
        reason != missingAudioFailureReason
            && reason != unusableAudioFailureReason
            && reason != silentAudioFailureReason
    }

    /// Total seconds of audio missing from the transcript.
    var untranscribedSeconds: Double {
        (untranscribedSpans ?? []).reduce(0) { $0 + $1.duration }
    }

    /// The part of `untranscribedSeconds` "Retry missing parts" can still try.
    var retryableUntranscribedSeconds: Double {
        (untranscribedSpans ?? []).filter(\.isRetryable).reduce(0) { $0 + $1.duration }
    }

    /// Whether the row holds any transcript text — what a re-run leaves in
    /// place until it completes.
    var hasTranscript: Bool {
        !segments.isEmpty || !fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether a re-transcription of a row that already had a transcript is
    /// queued or running, so the transcript on the row is still the EARLIER
    /// one. Mirrors MilaKit's `StoredRecording.isRetranscriptionInFlight`.
    var isRetranscriptionInFlight: Bool {
        guard let before = retranscriptionPriorState else { return false }
        return (status == .pending || status == .running)
            && (before.status == .completed || before.status == .failed)
    }

    /// The language of the transcript the row currently holds: `language`,
    /// except while a re-run is in flight, when `language` already names
    /// the re-run's and the text is still the earlier transcript's
    /// (island-io/mila#330). Mirrors MilaKit's `StoredRecording.transcriptLanguage`.
    var transcriptLanguage: String {
        if isRetranscriptionInFlight, let before = retranscriptionPriorState,
           !before.language.isEmpty {
            return before.language
        }
        return language
    }

    /// Undo a re-transcription that never produced a transcript: put back
    /// the status, language, model and stopped marker that describe the
    /// transcript still on the row (`retranscriptionPriorState`). Returns
    /// false — changing nothing — unless a re-run is in flight
    /// (`isRetranscriptionInFlight`: the row is `.pending`/`.running` and the
    /// prior status is a settled one, which is all the writer ever captures)
    /// and its earlier transcript is still there. Does not clear the prior
    /// state; callers settle the row and clear it.
    @discardableResult
    mutating func restoreRetranscriptionPriorState() -> Bool {
        guard isRetranscriptionInFlight, hasTranscript,
              let before = retranscriptionPriorState else { return false }
        status = before.status
        language = before.language
        modelName = before.modelName
        transcriptionDeferredAt = before.transcriptionDeferredAt
        // The new name was to come from the transcript that isn't coming.
        if pendingOrganizing?.isRedo == true { pendingOrganizing = before.pendingOrganizing }
        return true
    }

    /// Settle a pass that FAILED (rather than being stopped). A re-run that
    /// left the earlier transcript in place is undone exactly as a stop
    /// undoes it (`restoreRetranscriptionPriorState`), so a failed
    /// "Re-transcribe in Hebrew" leaves the English transcript English,
    /// `.completed` and made by the earlier model — not labelled Hebrew,
    /// rendered right-to-left, reported as Hebrew over MCP, and demoted to
    /// `.failed`, which would switch off everything keyed on `.completed`
    /// (island-io/mila#330). The failure itself is reported by the caller's
    /// `lastError` alert. Anything else — a first transcription, or a row
    /// with no transcript left — becomes `.failed`, as before, and keeps
    /// `reason` (`transcriptionFailureReason`) so the row can say why after
    /// the alert is gone (#376). A row restored to `.completed` is not
    /// failed, so it keeps no reason; one restored to `.failed` — a live
    /// draft whose full pass had already failed — is failed again, and keeps
    /// this run's reason (the earlier one was cleared when the re-run was
    /// queued, and no longer describes the latest attempt anyway).
    ///
    /// A second Re-transcribe picked while this run was in flight changed
    /// `language` but queued nothing (`TranscriptionService.enqueue` refuses
    /// a recording already in flight), so undoing to the earlier transcript
    /// is right then too. The prior state is consumed either way: the row is
    /// settled.
    mutating func settleFailedPass(reason: String? = nil) {
        if !restoreRetranscriptionPriorState() {
            status = .failed
        }
        transcriptionFailureReason = status == .failed
            ? reason.map { String($0.prefix(Self.maxFailureReasonLength)) }
            : nil
        retranscriptionPriorState = nil
    }

    /// What Mila does with this recording by itself and how it went. Changed
    /// only through `RecordingStore.setAfterMeeting`, so that a stale copy of
    /// the recording can't make something go out twice.
    var afterMeeting: [AfterMeetingItem] = []

    /// The calendar event this is a recording of. Holds the names and
    /// addresses of everyone invited, so it stays in the app: neither mirrored
    /// in MilaKit nor shared.
    var meetingInvite: MeetingInvite?

    /// Sentinel stored in `voiceMemoFolderUUID` for memos imported from the
    /// Voice Memos "Unfiled" bucket, which has no real folder UUID. Keeps
    /// "imported from Unfiled" distinguishable from a legacy import whose
    /// origin was never recorded (nil) — the former is cleaned up when the
    /// user turns Unfiled off, the latter is left alone.
    static let voiceMemoUnfiledFolderID = "__voicememos.unfiled__"

    init(id: UUID = UUID(),
         title: String,
         createdAt: Date = Date(),
         duration: Double = 0,
         source: RecordingSource,
         audioFileName: String,
         status: TranscriptionStatus = .pending,
         language: String = "he",
         modelName: String? = nil,
         segments: [TranscriptSegment] = [],
         fullText: String = "",
         deletedAt: Date? = nil,
         folder: String? = nil,
         appName: String? = nil,
         appBundleID: String? = nil,
         summary: String? = nil,
         actionItems: [ActionItem]? = nil,
         voiceMemoUniqueID: String? = nil,
         voiceMemoFolderUUID: String? = nil,
         speakerNames: [String: String] = [:],
         summaryLanguage: String? = nil,
         sharedBy: String? = nil,
         sharedAt: Date? = nil,
         transcriptionDeferredAt: Date? = nil,
         retranscriptionPriorState: RetranscriptionPriorState? = nil,
         speakerNameSuggestions: [SpeakerNameSuggestion] = [],
         untranscribedSpans: [UntranscribedSpan]? = nil,
         transcriptionFailureReason: String? = nil,
         pendingOrganizing: PendingOrganizing? = nil,
         visuals: VisualBoard? = nil,
         afterMeeting: [AfterMeetingItem] = [],
         isNamedByUser: Bool = false,
         meetingInvite: MeetingInvite? = nil) {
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
        self.fullText = fullText
        self.deletedAt = deletedAt
        self.folder = folder
        self.appName = appName
        self.appBundleID = appBundleID
        self.summary = summary
        self.actionItems = actionItems
        self.voiceMemoUniqueID = voiceMemoUniqueID
        self.voiceMemoFolderUUID = voiceMemoFolderUUID
        self.speakerNames = speakerNames
        self.summaryLanguage = summaryLanguage
        self.sharedBy = sharedBy
        self.sharedAt = sharedAt
        self.transcriptionDeferredAt = transcriptionDeferredAt
        self.retranscriptionPriorState = retranscriptionPriorState
        self.speakerNameSuggestions = speakerNameSuggestions
        self.untranscribedSpans = untranscribedSpans
        self.transcriptionFailureReason = transcriptionFailureReason
        self.pendingOrganizing = pendingOrganizing
        self.visuals = visuals
        self.afterMeeting = afterMeeting
        self.isNamedByUser = isNamedByUser
        self.meetingInvite = meetingInvite
    }

    var isTrashed: Bool { deletedAt != nil }

    /// Whether this recording arrived from another Mila user's `.milashare`.
    var isShared: Bool { sharedBy != nil }
    /// The user stopped this recording's transcription and it has not run
    /// since — see `transcriptionDeferredAt`.
    var isTranscriptionDeferred: Bool { transcriptionDeferredAt != nil }

    /// File name (relative to recordings directory) of the sidecar `.txt`
    /// holding the plain-text transcript. Derived from `audioFileName` so a
    /// recording + its transcript stay side by side and survive a rename.
    var transcriptFileName: String {
        (audioFileName as NSString).deletingPathExtension + ".txt"
    }

    /// File name (relative to recordings directory) of the sidecar
    /// `.summary.txt` holding the LLM-generated meeting summary. Same
    /// derive-from-audio convention as `transcriptFileName` so a user
    /// browsing the recordings directory sees `Foo.wav` + `Foo.txt` +
    /// `Foo.summary.txt` clustered together. Absent on disk whenever
    /// `summary` is nil/empty — the store deletes the sidecar in that
    /// case so we never leave a stale summary around.
    var summaryFileName: String {
        (audioFileName as NSString).deletingPathExtension + ".summary.txt"
    }

    /// File name (relative to recordings directory) of the sidecar `.srt`
    /// subtitle file auto-written after transcription (see
    /// `TranscriptExporter.writeSRT(for:in:)`). Same derive-from-audio
    /// convention as the other sidecars so deleting a recording can clean
    /// up `Foo.srt` alongside `Foo.wav`/`Foo.txt`/`Foo.summary.txt`.
    var subtitleFileName: String {
        (audioFileName as NSString).deletingPathExtension + ".srt"
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, createdAt, duration, source, audioFileName,
             status, language, modelName, segments, deletedAt, folder, appName,
             appBundleID,
             summary, actionItems, voiceMemoUniqueID, voiceMemoFolderUUID,
             speakerNames, summaryLanguage, sharedBy, sharedAt, transcriptionDeferredAt,
             retranscriptionPriorState, speakerNameSuggestions,
             untranscribedSpans, transcriptionFailureReason, pendingOrganizing, visuals, afterMeeting,
             isNamedByUser, meetingInvite
        // `fullText` deliberately excluded — lives in a sidecar .txt file.
        // Legacy records that had it inline are decoded via the custom init.
        case fullText
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.duration = try c.decode(Double.self, forKey: .duration)
        self.source = try c.decode(RecordingSource.self, forKey: .source)
        self.audioFileName = try c.decode(String.self, forKey: .audioFileName)
        self.status = try c.decode(TranscriptionStatus.self, forKey: .status)
        self.language = try c.decode(String.self, forKey: .language)
        self.modelName = try c.decodeIfPresent(String.self, forKey: .modelName)
        self.segments = try c.decodeIfPresent([TranscriptSegment].self, forKey: .segments) ?? []
        self.deletedAt = try c.decodeIfPresent(Date.self, forKey: .deletedAt)
        self.folder = try c.decodeIfPresent(String.self, forKey: .folder)
        self.appName = try c.decodeIfPresent(String.self, forKey: .appName)
        self.appBundleID = try c.decodeIfPresent(String.self, forKey: .appBundleID)
        self.summary = try c.decodeIfPresent(String.self, forKey: .summary)
        self.actionItems = try c.decodeIfPresent([ActionItem].self, forKey: .actionItems)
        self.voiceMemoUniqueID = try c.decodeIfPresent(String.self, forKey: .voiceMemoUniqueID)
        self.voiceMemoFolderUUID = try c.decodeIfPresent(String.self, forKey: .voiceMemoFolderUUID)
        self.speakerNames = try c.decodeIfPresent([String: String].self, forKey: .speakerNames) ?? [:]
        self.summaryLanguage = try c.decodeIfPresent(String.self, forKey: .summaryLanguage)
        self.sharedBy = try c.decodeIfPresent(String.self, forKey: .sharedBy)
        self.sharedAt = try c.decodeIfPresent(Date.self, forKey: .sharedAt)
        self.transcriptionDeferredAt = try c.decodeIfPresent(Date.self, forKey: .transcriptionDeferredAt)
        // `try?`, not `try`: recordings.json loads all-or-nothing, so a prior
        // state this build cannot read (a `status` value a newer build added,
        // say) must not empty the whole library. Dropping it costs only what
        // a relaunch used to cost — a stop parks the row as an ordinary
        // stopped transcription instead of restoring it.
        self.retranscriptionPriorState = try? c.decodeIfPresent(RetranscriptionPriorState.self,
                                                                forKey: .retranscriptionPriorState)
        // `try?` for the same all-or-nothing reason: unconfirmed suggestions
        // are the cheapest thing on the row to lose.
        self.speakerNameSuggestions = (try? c.decodeIfPresent([SpeakerNameSuggestion].self,
                                                              forKey: .speakerNameSuggestions)) ?? []
        // `try?` for the same all-or-nothing reason: losing this costs only
        // the "Retry missing parts" note, never the library.
        let spans = try? c.decodeIfPresent([UntranscribedSpan].self, forKey: .untranscribedSpans)
        let validSpans = (spans ?? []).filter(\.isValid)
        self.untranscribedSpans = validSpans.isEmpty ? nil : validSpans
        // `try?` for the same all-or-nothing reason: losing this costs only
        // the explanation under a failed row, never the library.
        self.transcriptionFailureReason = (try? c.decodeIfPresent(String.self,
                                                                  forKey: .transcriptionFailureReason)) ?? nil
        self.pendingOrganizing = (try? c.decodeIfPresent(PendingOrganizing.self, forKey: .pendingOrganizing)) ?? nil
        // `try?` for the same all-or-nothing reason.
        self.visuals = (try? c.decodeIfPresent(VisualBoard.self, forKey: .visuals)) ?? nil
        // `try?` for the same all-or-nothing reason. Losing it can't cause a
        // second send: a recording without a list is never sent.
        self.afterMeeting = (try? c.decodeIfPresent([AfterMeetingItem].self, forKey: .afterMeeting)) ?? []
        self.isNamedByUser = (try? c.decodeIfPresent(Bool.self, forKey: .isNamedByUser)) ?? false
        // `try?` for the same all-or-nothing reason.
        self.meetingInvite = (try? c.decodeIfPresent(MeetingInvite.self, forKey: .meetingInvite)) ?? nil
        // Legacy records still have fullText inline; new records leave it
        // empty here and RecordingStore loads it from the sidecar .txt.
        self.fullText = try c.decodeIfPresent(String.self, forKey: .fullText) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(duration, forKey: .duration)
        try c.encode(source, forKey: .source)
        try c.encode(audioFileName, forKey: .audioFileName)
        try c.encode(status, forKey: .status)
        try c.encode(language, forKey: .language)
        try c.encodeIfPresent(modelName, forKey: .modelName)
        try c.encode(segments, forKey: .segments)
        try c.encodeIfPresent(deletedAt, forKey: .deletedAt)
        try c.encodeIfPresent(folder, forKey: .folder)
        try c.encodeIfPresent(appName, forKey: .appName)
        try c.encodeIfPresent(appBundleID, forKey: .appBundleID)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(actionItems, forKey: .actionItems)
        try c.encodeIfPresent(voiceMemoUniqueID, forKey: .voiceMemoUniqueID)
        try c.encodeIfPresent(voiceMemoFolderUUID, forKey: .voiceMemoFolderUUID)
        if !speakerNames.isEmpty {
            try c.encode(speakerNames, forKey: .speakerNames)
        }
        // Omitted when nil so a recordings.json nobody has set an override
        // in is byte-identical to what the previous release wrote.
        try c.encodeIfPresent(summaryLanguage, forKey: .summaryLanguage)
        // Omitted when nil so every recording Mila captured itself encodes
        // byte-for-byte as before. Mirrored in MilaKit's `StoredRecording`.
        try c.encodeIfPresent(sharedBy, forKey: .sharedBy)
        try c.encodeIfPresent(sharedAt, forKey: .sharedAt)
        try c.encodeIfPresent(transcriptionDeferredAt, forKey: .transcriptionDeferredAt)
        try c.encodeIfPresent(retranscriptionPriorState, forKey: .retranscriptionPriorState)
        // Omitted when empty — the common case — so a row with no pending
        // suggestion is byte-identical to what the previous release wrote.
        if !speakerNameSuggestions.isEmpty {
            try c.encode(speakerNameSuggestions, forKey: .speakerNameSuggestions)
        }
        let validSpans = (untranscribedSpans ?? []).filter(\.isValid)
        if !validSpans.isEmpty {
            try c.encode(validSpans, forKey: .untranscribedSpans)
        }
        // Omitted when nil — every row that never failed — so those encode
        // byte-identically to what the previous release wrote.
        try c.encodeIfPresent(transcriptionFailureReason, forKey: .transcriptionFailureReason)
        try c.encodeIfPresent(pendingOrganizing, forKey: .pendingOrganizing)
        try c.encodeIfPresent(visuals, forKey: .visuals)
        if !afterMeeting.isEmpty {
            try c.encode(afterMeeting, forKey: .afterMeeting)
        }
        if isNamedByUser { try c.encode(true, forKey: .isNamedByUser) }
        try c.encodeIfPresent(meetingInvite, forKey: .meetingInvite)
        // fullText intentionally omitted — sidecar .txt is the source of truth.
    }

    /// Sources whose recordings can plausibly have come from a meeting app:
    /// only captures that actually pulled another app's audio. A
    /// `.microphone` or `.voiceMemo` recording never did, so its (freely
    /// user-editable) title must not be scanned for app names — otherwise
    /// renaming a dictation to "teams sync" badges it as a Teams meeting.
    static let meetingAppSources: Set<RecordingSource> = [.systemAudio, .meeting]

    /// The known meeting app this recording came from, if any. Used by list
    /// rows to surface an app-specific badge (Zoom-blue, Teams-purple)
    /// instead of the generic source icon.
    ///
    /// Three passes, strongest signal first, each tried against EVERY app
    /// before the next one runs for any of them — they must not be
    /// interleaved. A single pass that checks "bundle ID or appName or
    /// title" per app lets an earlier case win on a weaker signal: a Teams
    /// recording whose title happens to mention Zoom would be badged Zoom
    /// purely because `.zoom` is declared first.
    ///
    /// 1. `appBundleID` — authoritative. Same key Core Audio uses for live
    ///    detection, not localized, not user-editable.
    /// 2. `appName` — the captured app's (localized) display name, for
    ///    recordings saved before `appBundleID` existed.
    /// 3. `title` — a legacy guess for recordings saved before `appName`
    ///    existed, whose title was auto-derived from the app name. Gated on
    ///    `meetingAppSources` because the title is user-editable and means
    ///    nothing on a mic or Voice Memo recording.
    ///
    /// Passes 2 and 3 are substring matches, so `MeetingApp.matchSubstring`
    /// has to stay specific enough not to collide with unrelated apps.
    var detectedMeetingApp: MeetingApp? {
        if let appBundleID, let byBundleID = MeetingApp.matching(bundleID: appBundleID) {
            return byBundleID
        }
        if let appName, let byAppName = MeetingApp.matching(text: appName) {
            return byAppName
        }
        guard Recording.meetingAppSources.contains(source) else { return nil }
        return MeetingApp.matching(text: title)
    }

    /// Where it came from, as the lists say it.
    var sourceName: String {
        if let app = detectedMeetingApp { return app.info.displayName }
        if source == .meeting { return "Meeting" }
        return isImportedFile ? "Imported file" : source.displayName
    }

    /// Imported files are saved as system audio. What tells them apart is the
    /// name of the audio file: one Mila recorded is named after the app, or
    /// "System Audio" for all apps. Parts of a split are named later than the
    /// recording's date, so they can't tell.
    private var isImportedFile: Bool {
        guard source == .systemAudio, appName == nil, appBundleID == nil, sharedBy == nil,
              !audioFileName.hasPrefix("System Audio "),
              let named = RecordingStore.mintedDate(ofAudioFileName: audioFileName) else { return false }
        return named <= createdAt
    }
}

/// Categories used by the sidebar.
enum HistoryCategory: String, CaseIterable, Identifiable, Hashable {
    case transcriptions   // any non-deleted recording with a transcript
    case meetings         // source == .meeting
    case dictations       // source == .microphone, marked as dictation
    case recentlyDeleted

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .transcriptions:   return "Transcriptions"
        case .meetings:         return "Meetings"
        case .dictations:       return "Dictations"
        case .recentlyDeleted:  return "Trash"
        }
    }
    var sfSymbol: String {
        switch self {
        case .transcriptions:   return "text.alignleft"
        case .meetings:         return "person.2.wave.2"
        case .dictations:       return "mic"
        case .recentlyDeleted:  return "trash"
        }
    }
}

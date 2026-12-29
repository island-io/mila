import Foundation
import TranscriptionCore
import MilaKit

/// Pure transcript edits behind the detail view's "Delete Segment(s)" and
/// "End Conversation Here" (island-io/mila#357). Kept free of the store and of
/// SwiftUI so the rules — what is removed, what the `.txt` text becomes, where
/// the audio is cut — are pinned by `TranscriptTrimTests` without a window.
///
/// Every edit is expressed against the transcript ORDER the user sees
/// (`Recording.segments`), not against timestamps: "everything after this
/// line" means the lines below it on screen.
enum TranscriptTrim {

    /// Audio kept past the last kept line's `end` when the conversation is
    /// ended there. whisper's segment ends land on the last word's onset as
    /// often as on its tail, so cutting exactly at `end` can clip the final
    /// syllable. Never reaches into the first removed line (see
    /// `audioCutTime`).
    static let audioTailPadding: Double = 0.5

    /// Where the audio should end when the conversation ends at `segmentID`,
    /// or nil when there is nothing after it (or the id is unknown) — the
    /// same cases in which `Recording.endingConversation(at:)` declines.
    ///
    /// The cut is the latest `end` among the KEPT lines (an earlier line can
    /// overlap a later one), padded by `audioTailPadding` but never past the
    /// first removed line's `start`: the padding exists to keep the tail of
    /// the last kept word, not to keep the head of the first deleted one.
    static func audioCutTime(endingAt segmentID: TranscriptSegment.ID,
                             in segments: [TranscriptSegment]) -> Double? {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }),
              index < segments.count - 1 else { return nil }
        let keptEnd = segments[...index].map(\.end).max() ?? 0
        let nextStart = segments[index + 1].start
        let padding = max(0, min(audioTailPadding, nextStart - keptEnd))
        let cut = keptEnd + padding
        // Persisted data is user-editable; a NaN or negative time must not
        // reach the audio rewrite as a frame count.
        guard cut.isFinite, cut > 0 else { return nil }
        return cut
    }

    /// Where "Split Conversation Here" on `segmentID` divides the audio:
    /// `cut` is where the first part's audio ends (exactly what "End
    /// Conversation Here" on the line BEFORE would use), and `newStart` is
    /// where the second part's audio begins. They are the same point except
    /// when the lines on either side overlap, in which case the second part
    /// starts at its first line rather than clip it. nil for the first line,
    /// an unknown id, or unusable timestamps.
    static func splitPoint(at segmentID: TranscriptSegment.ID,
                           in segments: [TranscriptSegment]) -> (cut: Double, newStart: Double)? {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }), index > 0,
              let cut = audioCutTime(endingAt: segments[index - 1].id, in: segments) else { return nil }
        let firstMovedStart = segments[index...].map(\.start).min() ?? cut
        let newStart = max(0, min(cut, firstMovedStart))
        guard newStart.isFinite else { return nil }
        return (cut, newStart)
    }

    /// How many lines "Split Conversation Here" on `segmentID` would move into
    /// the new recording: the line itself and everything after it. Zero for
    /// the first line or an unknown id, which disables the menu item.
    static func linesMoved(from segmentID: TranscriptSegment.ID,
                           in segments: [TranscriptSegment]) -> Int {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }), index > 0 else { return 0 }
        return segments.count - index
    }

    /// How many lines "End Conversation Here" on `segmentID` would remove.
    /// Zero for the last line or an unknown id, which is what disables the
    /// menu item.
    static func linesAfter(_ segmentID: TranscriptSegment.ID,
                           in segments: [TranscriptSegment]) -> Int {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }) else { return 0 }
        return segments.count - index - 1
    }
}

extension Recording {

    /// This recording with the lines in `ids` removed, or nil when the edit
    /// would remove nothing (no id matches) or EVERYTHING. Emptying a
    /// transcript line by line is not a trim — it leaves a `.completed` row
    /// that reads as "No transcript yet" — so that is left to deleting the
    /// recording itself.
    ///
    /// `fullText` (the `.txt` sidecar, and what mila-mcp serves) is rebuilt
    /// from the remaining segments with `TranscriptFormatter.joinedFullText`,
    /// the same reconstruction `RecordingStore.load` and `MilaStoreReader`
    /// fall back to, so every reader agrees on what the trimmed text is.
    ///
    /// Speaker names are left alone even when a speaker loses every line: a
    /// name is a display overlay and a voice-profile contribution, and
    /// dropping it here would quietly subtract a voice the user still wants
    /// recognised. `duration` is untouched — the audio still runs to the end.
    func removingSegments(_ ids: Set<TranscriptSegment.ID>) -> Recording? {
        let kept = segments.filter { !ids.contains($0.id) }
        guard kept.count < segments.count, !kept.isEmpty else { return nil }
        var copy = self
        copy.segments = kept
        copy.fullText = TranscriptFormatter.joinedFullText(segments: kept)
        return copy
    }

    /// This recording with every line AFTER `segmentID` removed — "Mila kept
    /// recording by mistake". nil when `segmentID` is unknown or is already
    /// the last line.
    ///
    /// Action items the Live AI loop stamped later than the audio cut
    /// (`TranscriptTrim.audioCutTime`) are dropped with the lines: they were
    /// surfaced from talk the user has just said is not part of this meeting.
    /// An item with no usable timestamp decodes as 0 and is kept, so the rule
    /// can only ever under-delete. The list stays non-nil (possibly empty)
    /// when it was non-nil, which keeps "Live AI ran" distinguishable.
    ///
    /// `duration` is NOT changed here: it describes the audio file, and only
    /// `RecordingStore.trimAudio` — after the file really is shorter — may
    /// shorten it.
    func endingConversation(at segmentID: TranscriptSegment.ID) -> Recording? {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }),
              index < segments.count - 1 else { return nil }
        let kept = Array(segments[...index])
        var copy = self
        copy.segments = kept
        copy.fullText = TranscriptFormatter.joinedFullText(segments: kept)
        if let cut = TranscriptTrim.audioCutTime(endingAt: segmentID, in: segments),
           let items = actionItems {
            copy.actionItems = items.filter { !($0.timestampSeconds > cut) }
        }
        return copy
    }
}

extension Recording {

    /// The second half of "Split Conversation Here": a NEW recording holding
    /// `segmentID` and every line after it, with times shifted so they count
    /// from `newStart` (where its own audio file begins). nil for the first
    /// line or an unknown id.
    ///
    /// Carries over what describes the conversation (source, app, folder,
    /// language, speaker names) and drops what is tied to the original row's
    /// identity or history: the Voice Memos id (the importer dedups on it),
    /// re-transcription state, and the AI summary, which describes the whole
    /// original. Action items stamped past `newStart` move with their
    /// lines; untranscribed spans past it move too, clipped and shifted.
    ///
    /// A Voice Memo's folder origin (`voiceMemoFolderUUID`) is KEPT while its
    /// memo id is dropped: the second part is half of that memo, so
    /// un-selecting the folder (`RecordingStore.softDeleteVoiceMemos`) moves
    /// both halves to Recently Deleted rather than leave one behind. Neither
    /// half comes back on a re-sync — the importer skips the memo as long as
    /// the first part holds its id, trashed or not — and both can be restored
    /// from Recently Deleted.
    ///
    /// The transcription status is carried WITH what explains it: a stopped
    /// live draft (`.failed` + `transcriptionDeferredAt`) splits into two
    /// stopped drafts. Dropping the marker alone would turn the second part
    /// into a "failed" transcription the user never had.
    ///
    /// nil for a recording in Recently Deleted: the result is a live row, so
    /// it would bring trashed content back (`RecordingStore.splitConversation`
    /// refuses first; this keeps the rule true for any other caller).
    ///
    /// `createdAt` moves on by `newStart` but never past `now`: it is when a
    /// Voice Memo STARTED but when a live capture STOPPED (the row is stamped
    /// on save), so for a live recording split soon after it ended the offset
    /// alone would date the second part in the future.
    func splittingOff(from segmentID: TranscriptSegment.ID,
                      newStart: Double,
                      newID: UUID = UUID(),
                      audioFileName: String,
                      duration: Double,
                      now: Date = Date()) -> Recording? {
        guard !isTrashed,
              let index = segments.firstIndex(where: { $0.id == segmentID }), index > 0 else { return nil }
        let moved = segments[index...].map { seg in
            TranscriptSegment(start: max(0, seg.start - newStart),
                              end: max(0, seg.end - newStart),
                              text: seg.text,
                              speaker: seg.speaker)
        }
        var copy = self
        copy.id = newID
        copy.title = Self.nextPartTitle(after: title)
        copy.createdAt = min(createdAt.addingTimeInterval(newStart), max(createdAt, now))
        copy.duration = duration
        copy.audioFileName = audioFileName
        copy.segments = moved
        copy.fullText = TranscriptFormatter.joinedFullText(segments: moved)
        copy.summary = nil
        copy.voiceMemoUniqueID = nil
        copy.retranscriptionPriorState = nil
        // The first part keeps both. Mila sends and files only what it
        // recorded itself, once.
        copy.afterMeeting = []
        copy.pendingOrganizing = nil
        copy.visuals = visuals?.talksOnly(from: newStart)
        // Two conversations: each keeps the meeting only if it was then.
        if let invite = meetingInvite,
           !invite.overlaps(createdAt.addingTimeInterval(newStart - self.duration), .distantFuture) {
            copy.meetingInvite = nil
        }
        if let items = actionItems {
            copy.actionItems = items
                .filter { $0.timestampSeconds > newStart }
                .map { item in
                    var shifted = item
                    shifted.timestampSeconds -= newStart
                    return shifted
                }
        }
        if let spans = untranscribedSpans {
            let kept = spans.compactMap { span -> UntranscribedSpan? in
                guard span.end > newStart else { return nil }
                return UntranscribedSpan(start: max(0, span.start - newStart),
                                         end: span.end - newStart,
                                         unreadable: span.unreadable)
            }.filter(\.isValid)
            copy.untranscribedSpans = kept.isEmpty ? nil : kept
        }
        copy.speakerNameSuggestions = copy.speakerNameSuggestionsSurvivingEdit
        return copy
    }

    /// "Call" → "Call (part 2)", "Call (part 2)" → "Call (part 3)", so
    /// splitting a part again does not stack suffixes.
    static func nextPartTitle(after title: String) -> String {
        if let range = title.range(of: #" \(part (\d+)\)$"#, options: .regularExpression) {
            let digits = title[range].filter(\.isNumber)
            if let n = Int(digits), n < 999 {
                return title[..<range.lowerBound] + " (part \(n + 1))"
            }
        }
        return "\(title) (part 2)"
    }

    /// The first half of "Split Conversation Here": `endingConversation` on
    /// the line before `segmentID`, plus untranscribed spans that start past
    /// the audio cut dropped (they now belong to the second part).
    func keepingConversation(before segmentID: TranscriptSegment.ID, cut: Double) -> Recording? {
        guard let index = segments.firstIndex(where: { $0.id == segmentID }), index > 0,
              var copy = endingConversation(at: segments[index - 1].id) else { return nil }
        if let invite = meetingInvite,
           !invite.overlaps(.distantPast, createdAt.addingTimeInterval(cut - duration)) {
            copy.meetingInvite = nil
        }
        if let spans = untranscribedSpans {
            let kept = spans.compactMap { span -> UntranscribedSpan? in
                guard span.start < cut else { return nil }
                return UntranscribedSpan(start: span.start, end: min(span.end, cut),
                                         unreadable: span.unreadable)
            }.filter(\.isValid)
            copy.untranscribedSpans = kept.isEmpty ? nil : kept
        }
        return copy
    }
}

/// Click-to-select state for the transcript rows: a plain click selects one
/// line, shift-click extends from the anchor to the clicked line (Finder's
/// list semantics), command-click toggles one line. A pure value so the
/// range arithmetic is tested without a view.
struct TranscriptSelection: Equatable {
    enum Click: Equatable {
        case plain
        case extend
        case toggle
    }

    private(set) var ids: Set<TranscriptSegment.ID> = []
    /// The line a shift-click extends FROM. Set by plain and command clicks,
    /// kept across shift-clicks so repeated shift-clicks re-span from the
    /// same origin rather than accumulating.
    private(set) var anchor: TranscriptSegment.ID?

    var isEmpty: Bool { ids.isEmpty }

    func contains(_ id: TranscriptSegment.ID) -> Bool { ids.contains(id) }

    /// The selection after `kind` of click on `id`, given the transcript's
    /// display `order`. An id not in `order` (a line deleted since the view
    /// rendered) leaves the selection unchanged.
    func clicking(_ id: TranscriptSegment.ID,
                  kind: Click,
                  order: [TranscriptSegment.ID]) -> TranscriptSelection {
        guard let clickedIndex = order.firstIndex(of: id) else { return self }
        var next = self
        switch kind {
        case .plain:
            next.ids = [id]
            next.anchor = id
        case .toggle:
            if next.ids.contains(id) {
                next.ids.remove(id)
            } else {
                next.ids.insert(id)
            }
            next.anchor = id
        case .extend:
            guard let anchor, let anchorIndex = order.firstIndex(of: anchor) else {
                // No usable anchor (nothing selected yet, or the anchor line
                // is gone): behave as a plain click.
                next.ids = [id]
                next.anchor = id
                return next
            }
            let range = min(anchorIndex, clickedIndex)...max(anchorIndex, clickedIndex)
            next.ids = Set(order[range])
        }
        return next
    }

    /// Drop ids that no longer name a line (after a delete, or a
    /// re-transcription that minted new segment ids).
    func pruned(to order: [TranscriptSegment.ID]) -> TranscriptSelection {
        let live = Set(order)
        var next = self
        next.ids = ids.intersection(live)
        if let anchor, !live.contains(anchor) { next.anchor = nil }
        return next
    }

    /// What a "Delete" picked from the context menu of `clickedID` applies
    /// to: the whole selection when the clicked line is part of it, otherwise
    /// just that line (right-clicking an unselected line acts on that line,
    /// as in Finder).
    func deletionTarget(forContextClickOn clickedID: TranscriptSegment.ID) -> Set<TranscriptSegment.ID> {
        ids.contains(clickedID) ? ids : [clickedID]
    }
}

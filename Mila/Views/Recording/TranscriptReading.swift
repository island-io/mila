import Foundation

/// What a recording's page has to read a whole transcript or summary for,
/// kept until the text changes. A page is drawn again far more often than
/// that, and each of its rows asks: read again every time, a long recording
/// used a full core while it played.
///
/// A class the page holds in `@State` without observing it: filling it in
/// must not draw the page again.
@MainActor
final class TranscriptReading {
    struct Facts {
        let isRTL: Bool
        /// Every raw speaker id, in the order they first speak. The targets
        /// for "Move this line to" and "Same person as".
        let speakers: [String]
        /// How many lines each of them has. A speaker's only line can't be
        /// split off: `RecordingStore.splitSegmentSpeaker` does nothing then.
        let lineCounts: [String: Int]
    }

    /// How often a text was really read, and how often it was asked about.
    private(set) var readings = 0
    private(set) var questions = 0

    private var transcript: (of: Recording, facts: Facts)?
    private var summary: (of: Recording, global: LiveAISettings.OutputLanguage, choice: SummaryLanguageChoice)?

    func facts(about recording: Recording) -> Facts {
        questions += 1
        if let transcript, Self.isSameTranscript(transcript.of, recording) { return transcript.facts }
        readings += 1
        var speakers: [String] = []
        var lineCounts: [String: Int] = [:]
        for speaker in recording.segments.compactMap(\.speaker) {
            if lineCounts[speaker] == nil { speakers.append(speaker) }
            lineCounts[speaker, default: 0] += 1
        }
        // From the text and not only the language: people forget the menu, and
        // a Hebrew talk recorded as English is still read from the right.
        let facts = Facts(
            isRTL: RecordingLanguage.isRTL(code: recording.transcriptLanguage) || recording.fullText.isPredominantlyRTL,
            speakers: speakers, lineCounts: lineCounts)
        transcript = (recording, facts)
        return facts
    }

    /// What to tick in the summary language menu.
    func summaryLanguage(of recording: Recording, global: LiveAISettings.OutputLanguage) -> SummaryLanguageChoice {
        if let summary, summary.global == global, summary.of.summary == recording.summary,
           summary.of.summaryLanguage == recording.summaryLanguage,
           Self.isSameTranscript(summary.of, recording) { return summary.choice }
        let choice = SummaryLanguageChoice.shown(for: recording, global: global)
        summary = (recording, global, choice)
        return choice
    }

    /// Cheap: copies of one text share their storage, and Swift compares that first.
    private static func isSameTranscript(_ one: Recording, _ other: Recording) -> Bool {
        one.transcriptLanguage == other.transcriptLanguage
            && one.fullText == other.fullText && one.segments == other.segments
    }
}

import Foundation
import TranscriptionCore

/// Translation of the diarizer's raw `SPEAKER_00` / `SPEAKER_01` /…
/// identifiers into a label the user actually wants to see — `Speaker A`
/// in English, `דובר א׳` in Hebrew.
///
/// The raw labels stay in the internal data model (segment metadata)
/// because they're stable across runs and tooling outside Mila
/// (pyannote, third-party re-clustering scripts) expects them. The
/// conversion happens at display/export time and when feeding text to
/// the LLM, so the LLM sees the same labels the user sees and emits
/// them back the same way. When the user has assigned a real name to a
/// speaker (`Recording.speakerNames`), that name wins everywhere —
/// UI, clipboard, `.srt` sidecar, LLM feed — via
/// `displaySpeakerName(names:language:)`.
extension String {
    /// The label to show/export for this raw speaker ID: the
    /// user-assigned name when one exists, otherwise the friendly
    /// "Speaker A" / "דובר א׳" fallback.
    func displaySpeakerName(names: [String: String], language: String) -> String {
        if let name = names[self]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        return unnamedSpeakerLabel(names: names, language: language)
    }

    /// The label this speaker has without a name. When the user called another
    /// speaker that, it is "Speaker 2" instead of "Speaker B": under one label
    /// the words of two people would be joined. Only `names` decides, so the
    /// page and a copy of it always say the same.
    func unnamedSpeakerLabel(names: [String: String], language: String) -> String {
        let label = friendlySpeakerLabel(language: language)
        guard let index = speakerIndex else { return label }
        let taken = names.filter { $0.key != self }
            .map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines) }
        func isFree(_ label: String) -> Bool {
            !taken.contains { $0.caseInsensitiveCompare(label) == .orderedSame }
        }
        if isFree(label) { return label }
        let word = language == "he" ? "דובר" : "Speaker"
        // Hundreds, so two speakers never end up with the same number.
        return (0...taken.count).lazy.map { "\(word) \(index + 1 + $0 * 100)" }.first(where: isFree) ?? label
    }

    private var speakerIndex: Int? {
        guard hasPrefix("SPEAKER_"), let index = Int(dropFirst("SPEAKER_".count)), index >= 0 else { return nil }
        return index
    }

    func friendlySpeakerLabel(language: String) -> String {
        guard let n = speakerIndex else { return self }
        switch language {
        case "he":
            return "דובר \(hebrewOrdinal(n))"
        default:
            return "Speaker \(latinLetter(n))"
        }
    }

    private func latinLetter(_ index: Int) -> String {
        if index < 26 {
            let scalar = UnicodeScalar(UInt8(0x41) + UInt8(index))
            return String(Character(scalar))
        }
        // Wrap around: AA, BB, ... beyond the 26th speaker (extremely
        // unlikely in any real call). Keeps the helper total without
        // an arbitrary cap.
        let letter = String(Character(UnicodeScalar(UInt8(0x41) + UInt8(index % 26))))
        return letter + "\(index / 26 + 1)"
    }

    /// Hebrew "ordinal" letters: א׳, ב׳, ג׳ … Falls back to a numeric
    /// suffix beyond the 22-letter alphabet because we don't try to
    /// build multi-letter Hebrew sequences — anyone hitting that case
    /// has bigger problems than a label format.
    private func hebrewOrdinal(_ index: Int) -> String {
        let letters = ["א", "ב", "ג", "ד", "ה", "ו", "ז", "ח", "ט", "י",
                       "כ", "ל", "מ", "נ", "ס", "ע", "פ", "צ", "ק", "ר",
                       "ש", "ת"]
        if index < letters.count {
            return "\(letters[index])׳"
        }
        return "\(index + 1)"
    }
}

extension Sequence<TranscriptSegment> {
    /// A name for every speaker in these lines, "Speaker C" where nobody gave
    /// one, for text that leaves Mila: it says what the page says.
    func shownSpeakerNames(_ names: [String: String], language: String) -> [String: String] {
        Set(compactMap(\.speaker)).reduce(into: names) { shown, speaker in
            shown[speaker] = speaker.displaySpeakerName(names: names, language: language)
        }
    }
}

extension Recording {
    var shownSpeakerNames: [String: String] {
        segments.shownSpeakerNames(speakerNames, language: transcriptLanguage)
    }
}

/// Canonicalisation of raw speaker IDs, kept out of `TranscriptionService` so
/// it is reachable from non-`@MainActor` code (`RemoteWhisperEngine`, which
/// has to re-key the labels a server-side diarizer returns).
enum SpeakerLabels {
    /// Whether `name` is only a label, "Speaker A", "דובר א׳" or "SPEAKER_03",
    /// in any spelling a user might type. The next recording's Speaker A is
    /// somebody else, so a label is never remembered as a person: not in the
    /// list of known speakers, and not with a voice. "Speaker" or "דובר" with
    /// nothing after it isn't one: דובר is also a first name.
    static func isGeneric(_ name: String) -> Bool {
        let marks = CharacterSet(charactersIn: "\u{200E}\u{200F}").union(.whitespacesAndNewlines)
        return name.trimmingCharacters(in: marks)
            .range(of: #"^(speaker|דובר|דוברת)[\s_-]+([a-z]\d*|\d+|[א-ת]['׳’]?)$"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Re-key every speaker ID in `segments` to a sequential `SPEAKER_NN` in
    /// order of first appearance.
    ///
    /// Two reasons this exists. Pyannote's clustering can leave gaps
    /// (`SPEAKER_00` then `SPEAKER_02` when an intermediate cluster is merged
    /// away), which surfaces as "Speaker A" + "Speaker C" with no B. And a
    /// remote diarization model uses a different label space altogether
    /// (`"A"`, `"B"`, …), which `friendlySpeakerLabel(language:)` would pass
    /// through verbatim — English-looking labels in a Hebrew transcript, and
    /// no stable key for `Recording.speakerNames`. Both become 00, 01, 02… in
    /// transcript order.
    ///
    /// Segments with no label (or an empty one) are left exactly as they are.
    static func normalized(in segments: [TranscriptSegment]) -> [TranscriptSegment] {
        var mapping: [String: String] = [:]
        var nextIndex = 0
        var output = segments
        for i in output.indices {
            guard let original = output[i].speaker, !original.isEmpty else { continue }
            if let remapped = mapping[original] {
                output[i].speaker = remapped
            } else {
                let remapped = String(format: "SPEAKER_%02d", nextIndex)
                mapping[original] = remapped
                output[i].speaker = remapped
                nextIndex += 1
            }
        }
        return output
    }
}

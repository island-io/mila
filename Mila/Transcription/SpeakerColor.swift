import SwiftUI
import TranscriptionCore

/// Stable per-speaker color for the transcript UI. When diarization finds
/// more than one speaker, each raw `SPEAKER_NN` ID gets its own color so a
/// multi-speaker conversation is scannable at a glance instead of relying
/// solely on the "Speaker A" / "Speaker B" text label.
///
/// The index is parsed directly from the raw diarizer ID (not hashed from
/// the label) so the same speaker keeps the same color across every
/// render of a recording, live or post-processed.
private let speakerColorPalette: [Color] = [
    Theme.dynamicColor(light: 0x2B5FB7, dark: 0x84A8E5),
    Theme.dynamicColor(light: 0x1C6852, dark: 0x7AAE9F),
    Theme.dynamicColor(light: 0x964812, dark: 0xCD9973),
    Theme.dynamicColor(light: 0x673D99, dark: 0xAD91D0),
    Theme.dynamicColor(light: 0x9F2B55, dark: 0xD484A1),
    Theme.dynamicColor(light: 0x1B6173, dark: 0x79AAB5),
    Theme.dynamicColor(light: 0xA13529, dark: 0xD58C83),
    Theme.dynamicColor(light: 0x675B14, dark: 0xADA575),
]

extension String {
    var speakerColor: Color {
        let index: Int
        if hasPrefix("SPEAKER_"), let n = Int(dropFirst("SPEAKER_".count)), n >= 0 {
            index = n
        } else {
            // Real diarizer IDs are always `SPEAKER_NN`; this only covers
            // non-standard IDs. `hashValue` is randomized per process, so it
            // can't be used here without breaking the "stable color" promise
            // across app relaunches — sum unicode scalars instead.
            index = abs(unicodeScalars.reduce(0) { $0 &+ Int($1.value) })
        }
        return speakerColorPalette[index % speakerColorPalette.count]
    }

    /// Speaker color that honors user-assigned names: when two raw IDs
    /// share the same assigned name (the user's fix for an over-split
    /// speaker), both take the color of the lowest raw ID carrying that
    /// name so they read as one person. Unnamed IDs keep their own color.
    func speakerColor(names: [String: String]) -> Color {
        guard let name = names[self] else { return speakerColor }
        let canonical = names
            .filter { $0.value == name }
            .keys
            .min() ?? self
        return canonical.speakerColor
    }
}

/// Segment types that carry a diarizer speaker ID — `TranscriptSegment`
/// (post-recording transcript) and `LiveSegment` (live transcript).
protocol SpeakerBearingSegment {
    var speaker: String? { get }
}

extension TranscriptSegment: SpeakerBearingSegment {}
extension LiveSegment: SpeakerBearingSegment {}

extension Sequence where Element: SpeakerBearingSegment {
    /// True once at least two distinct speaker IDs have been seen. Short-
    /// circuits as soon as a second distinct speaker turns up rather than
    /// building a full `Set` of every speaker ID — matters for the live
    /// transcript, which re-evaluates this on every growing-segment render.
    var hasMultipleSpeakers: Bool {
        var firstSpeaker: String?
        for segment in self {
            guard let speaker = segment.speaker else { continue }
            if let firstSpeaker {
                if speaker != firstSpeaker { return true }
            } else {
                firstSpeaker = speaker
            }
        }
        return false
    }
}

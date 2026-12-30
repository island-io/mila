import Foundation

extension String {
    /// True when more of this string's letters are written right to left
    /// (Hebrew, Arabic, Persian, Urdu, Yiddish) than left to right. Used by
    /// the UI to flip a piece of transcript / action item text without
    /// depending on the user's language dropdown — the dropdown affects which
    /// whisper model is used but not which alphabet ends up in any given
    /// segment (the user might have left it on English while talking Hebrew,
    /// for example).
    ///
    /// We count only "letter-like" code points so quoted English brand
    /// names embedded in a Hebrew sentence ("...אמרתי Cursor...") don't
    /// flip the verdict.
    var isPredominantlyRTL: Bool {
        let counts = letterCounts
        return counts.hebrew + counts.otherRTL > counts.ltr
    }

    /// True when most letters are Hebrew. For words Mila adds in Hebrew; for
    /// layout use `isPredominantlyRTL`.
    var isPredominantlyHebrew: Bool {
        let counts = letterCounts
        return counts.hebrew > counts.ltr + counts.otherRTL
    }

    /// Whether the two above have anything to go on. For a string with no
    /// letters (empty, digits, punctuation) they answer false, which callers
    /// that want a different fallback — e.g. the recording's own language —
    /// must be able to tell apart from a genuine left-to-right majority.
    var hasLetters: Bool {
        let counts = letterCounts
        return counts.hebrew + counts.otherRTL + counts.ltr > 0
    }

    private var letterCounts: (hebrew: Int, otherRTL: Int, ltr: Int) {
        var hebrew = 0
        var otherRTL = 0
        var ltr = 0
        for scalar in unicodeScalars {
            switch LetterDirection(scalar) {
            case .hebrew: hebrew += 1
            case .otherRTL: otherRTL += 1
            case .ltr: ltr += 1
            case nil: break
            }
        }
        return (hebrew, otherRTL, ltr)
    }
}

/// Which way a letter is written. nil for digits, spaces and signs, which go
/// along with the letters around them.
enum LetterDirection {
    case hebrew, otherRTL, ltr

    /// Ranges instead of Unicode properties: this runs over whole transcripts
    /// while they are on screen.
    init?(_ scalar: Unicode.Scalar) {
        switch scalar.value {
        case 0x41...0x5A, 0x61...0x7A:
            self = .ltr
        case 0..<0xC0, 0xD7, 0xF7,
             0x0660...0x0669, 0x06F0...0x06F9,  // Arabic digits
             0x2000...0x2BFF, 0x3000...0x303F,  // punctuation and symbols
             0xFE00...0xFE1F, 0xFF00...0xFF20, 0x1F000...0x1FFFF:
            return nil
        // Also covers final-form letters + cantillation marks.
        case 0x0590...0x05FF, 0xFB1D...0xFB4F:
            self = .hebrew
        case 0x0600...0x08FF, 0xFB50...0xFDFF, 0xFE70...0xFEFF:
            self = .otherRTL
        default:
            self = .ltr
        }
    }
}

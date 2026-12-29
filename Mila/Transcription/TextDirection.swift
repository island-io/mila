import AppKit

/// SwiftUI lays a paragraph out by its first letter, whatever the layout
/// direction is. "API מוכן ביום שני." then reads left to right, with the period
/// on the wrong side. An invisible mark in front sets the direction. The marks
/// are only for what is drawn: nothing that is saved, copied or sent has them.
extension String {
    /// Whether this paragraph reads right to left. `whole` is the direction of
    /// the text it is part of: one Hebrew word is enough in a Hebrew text,
    /// which is full of English names, but not in an English one.
    func readsRightToLeft(in whole: Bool) -> Bool {
        guard whole else { return isPredominantlyRTL }
        var hasLetters = false
        for scalar in unicodeScalars {
            guard let letter = LetterDirection(scalar) else { continue }
            if letter != .ltr { return true }
            hasLetters = true
        }
        return !hasLetters
    }

    /// The mark this paragraph needs in front of it. Empty when its first
    /// letter already says the right thing.
    func directionMark(in whole: Bool) -> String {
        guard let first = unicodeScalars.lazy.compactMap(LetterDirection.init).first else { return "" }
        let isRTL = readsRightToLeft(in: whole)
        return (first != .ltr) == isRTL ? "" : TextDirection.mark(isRTL)
    }

    /// The text to draw, each of its paragraphs in its own direction.
    func directed(in whole: Bool) -> String {
        split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).directionMark(in: whole) + $0 }
            .joined(separator: "\n")
    }
}

enum TextDirection {
    static func mark(_ isRTL: Bool) -> String { isRTL ? "\u{200F}" : "\u{200E}" }

    /// Keeps the letters of `text` from changing the order of what is around it.
    static func isolated(_ text: String) -> String { "\u{2068}\(text)\u{2069}" }

    /// The same, for text whose first letter doesn't say how it reads.
    static func isolated(_ text: String, isRTL: Bool) -> String {
        (isRTL ? "\u{2067}" : "\u{2066}") + text + "\u{2069}"
    }

    private static let marks = CharacterSet(charactersIn: "\u{200E}\u{200F}\u{2066}\u{2067}\u{2068}\u{2069}")

    /// Selected words are copied as they are drawn. Takes the marks out again.
    static func removeMarks(from pasteboard: NSPasteboard) {
        guard let text = pasteboard.string(forType: .string),
              text.rangeOfCharacter(from: marks) != nil else { return }
        pasteboard.clearContents()
        pasteboard.setString(String(String.UnicodeScalarView(text.unicodeScalars.filter { !marks.contains($0) })),
                             forType: .string)
    }
}

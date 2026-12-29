import NaturalLanguage

/// An entry of the "Summary language" menu.
enum SummaryLanguageChoice: Equatable {
    /// "Default", the language in Settings.
    case standard
    case language(RecordingLanguage)

    init(_ override: RecordingLanguage?) {
        self = override.map(Self.language) ?? .standard
    }

    var language: RecordingLanguage? {
        if case .language(let language) = self { return language }
        return nil
    }

    /// The entry that is true of the summary the recording has. What was asked
    /// for is stored when it is picked, before anything is written: when that
    /// failed, or Mila was closed, the summary is still in the old language.
    @MainActor
    static func shown(for recording: Recording, global: LiveAISettings.OutputLanguage) -> SummaryLanguageChoice {
        let asked = SummaryLanguageChoice(recording.summaryLanguageOverride)
        let expected = RecordingSummarizer.promptLanguage(for: recording, global: global)
        guard let summary = recording.summary,
              let written = otherLanguage(of: summary, than: expected) else { return asked }
        var byDefault = recording
        byDefault.summaryLanguage = nil
        return RecordingSummarizer.promptLanguage(for: byDefault, global: global) == written
            ? .standard : .language(written)
    }

    /// The languages macOS can tell apart. Text in any other is taken for a
    /// similar one, and with confidence: Afrikaans for Dutch, Serbian for Kazakh,
    /// Persian for Arabic.
    private static let recognized = Set([
        NLLanguage.amharic, .arabic, .armenian, .bengali, .bulgarian, .burmese, .catalan, .croatian, .czech,
        .danish, .dutch, .english, .finnish, .french, .georgian, .german, .greek, .gujarati, .hebrew, .hindi,
        .hungarian, .icelandic, .indonesian, .italian, .japanese, .kannada, .kazakh, .khmer, .korean, .lao,
        .malayalam, .marathi, .norwegian, .polish, .portuguese, .punjabi,
        .romanian, .russian, .simplifiedChinese, .sinhalese, .slovak, .spanish, .swedish, .tamil, .telugu,
        .thai, .tibetan, .traditionalChinese, .turkish, .ukrainian, .urdu, .vietnamese,
    ].compactMap { RecordingLanguage.known($0.rawValue) })

    /// The language of `text` when it is clearly not `expected`. A short text,
    /// or one that could be either, gives nil.
    static func otherLanguage(of text: String, than expected: RecordingLanguage) -> RecordingLanguage? {
        guard text.count(where: \.isLetter) >= 40 else { return nil }
        // By its letters: a Hebrew summary is full of English product names.
        // Yiddish has the same letters.
        if text.isPredominantlyHebrew { return ["he", "yi"].contains(expected.rawValue) ? nil : .hebrew }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let guesses = recognizer.languageHypotheses(withMaximum: 5)
        guard let best = guesses.max(by: { $0.value < $1.value }), best.value > 0.8,
              // None of the languages it doesn't know is ever taken for English.
              recognized.contains(expected) || best.key == .english,
              let language = RecordingLanguage.known(best.key.rawValue), language != expected,
              !guesses.contains(where: { RecordingLanguage.known($0.key.rawValue) == expected && $0.value > 0.05 })
        else { return nil }
        return language
    }
}

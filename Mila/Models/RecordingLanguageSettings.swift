import Foundation
import Combine
import TranscriptionCore

/// A language Mila can transcribe: Hebrew with the ivrit.ai model, and every
/// language in whisper's own table with the general one. The menus show only
/// Hebrew, English and the languages the user added
/// (`RecordingLanguageSettings.choices`).
///
/// The language is always an explicit choice — there is deliberately no
/// auto-detect option. Detection sounds free but isn't: it can only be as good
/// as the model behind it, and the model itself is picked *from* this setting
/// (Hebrew → the ivrit.ai finetune, the rest → the multilingual one, and the
/// same split for a remote endpoint's two model ids). "Let the model decide"
/// therefore meant "guess which specialist to ask before knowing the
/// language", which produced worse transcripts than simply saying which
/// language you're about to speak. Legacy `"auto"` values are read as Hebrew.
struct RecordingLanguage: RawRepresentable, Hashable, Identifiable {
    /// The code whisper uses, which is also what is stored: `"he"`, `"fr"`.
    let rawValue: String

    static let hebrew = RecordingLanguage(code: "he")
    static let english = RecordingLanguage(code: "en")

    /// Every language there is, by English name.
    static let all: [RecordingLanguage] = WhisperEngine.supportedLanguageCodes
        .map(RecordingLanguage.init(code:))
        .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

    private static let codes = Set(WhisperEngine.supportedLanguageCodes)

    /// Only a code exactly as Mila stores it. For anything else, such as
    /// `"en-US"`, use `known` or `fromCode`.
    init?(rawValue: String) {
        guard Self.codes.contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    private init(code: String) { rawValue = code }

    var id: String { rawValue }

    // MARK: Names

    /// In English, like the rest of Mila. Also what the AI is asked to write in.
    var displayName: String { Self.englishNames[rawValue] ?? rawValue.uppercased() }

    /// What its speakers call it: "français".
    var nativeName: String {
        Locale(identifier: rawValue).localizedString(forLanguageCode: rawValue) ?? displayName
    }

    private static let englishNames: [String: String] = {
        let english = Locale(identifier: "en")
        return Dictionary(uniqueKeysWithValues: WhisperEngine.supportedLanguageCodes.compactMap { code in
            english.localizedString(forLanguageCode: code).map { (code, $0) }
        })
    }()

    // MARK: Writing direction

    var isRTL: Bool { ["ar", "fa", "he", "ps", "sd", "ur", "yi"].contains(rawValue) }

    /// The direction for a stored code. False for one that says nothing about
    /// what was spoken, such as the retired `"auto"`: the text decides then.
    static func isRTL(code: String) -> Bool { known(code)?.isRTL ?? false }

    // MARK: Accuracy

    /// How well the general model does, from OpenAI's published word error
    /// rates for large-v3-turbo on FLEURS.
    enum Accuracy {
        /// Under 10%.
        case good
        /// 10 to 15%.
        case fair
        /// Over 15%, or never published.
        case poor
    }

    var accuracy: Accuracy {
        // Hebrew has its own model.
        if self == .hebrew || Self.good.contains(rawValue) { return .good }
        return Self.fair.contains(rawValue) ? .fair : .poor
    }

    private static let good: Set = ["es", "it", "ko", "pt", "en", "ja", "ca", "ru", "pl", "de", "fr", "nl",
                                    "id", "uk", "tr", "ms", "zh", "fi", "no", "sv", "ro", "vi", "sk"]
    private static let fair: Set = ["ar", "cs", "hr", "sr", "gl", "el", "bg", "da", "th", "tl", "hu", "bs"]

    // MARK: Reading codes

    /// The language a code means, in any of its spellings (`"he-IL"`, `"iw"`,
    /// `"en_GB"`, macOS's `"nb-NO"` for Norwegian), or nil when it is none
    /// Mila knows. Never a prefix match: `"enochian"` is not English.
    static func known(_ code: String) -> RecordingLanguage? {
        let base = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        let aliases = ["iw": "he", "nb": "no", "fil": "tl", "jv": "jw", "in": "id", "ji": "yi"]
        return RecordingLanguage(rawValue: aliases[base] ?? base)
    }

    /// For what a person wrote in a file: a code or the English name.
    static func named(_ text: String) -> RecordingLanguage? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return known(name) ?? all.first { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// `known`, with Hebrew for everything else: recordings from before there
    /// was a choice were always Hebrew, and so is the retired `"auto"`.
    static func fromCode(_ code: String) -> RecordingLanguage { known(code) ?? .hebrew }

    // MARK: Search

    /// By English name, own name or code. Everything matches an empty search.
    func matches(_ search: String) -> Bool {
        let text = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || rawValue == text.lowercased() { return true }
        return [displayName, nativeName].contains {
            $0.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}

@MainActor
final class RecordingLanguageSettings: ObservableObject {
    @Published private var storedCurrent: RecordingLanguage

    /// Language to use for the next voice memo / app-audio recording.
    ///
    /// When a configuration profile locks it (`ManagedSettings`), every write
    /// is refused before anything is stored, published or persisted. The
    /// toolbar picker is disabled then, so this only catches programmatic
    /// writes.
    var current: RecordingLanguage {
        get { storedCurrent }
        set {
            guard !isManaged(.recordingLanguage), newValue != storedCurrent else { return }
            storedCurrent = newValue
            defaults.set(newValue.rawValue, forKey: Self.key)
            // A settings file can choose one that isn't in the menus yet.
            add(newValue)
        }
    }

    /// Emits when `current` changes, and not when a language is only added.
    var currentChanges: AnyPublisher<RecordingLanguage, Never> { $storedCurrent.dropFirst().eraseToAnyPublisher() }

    // MARK: The user's languages

    private static let alwaysThere: [RecordingLanguage] = [.hebrew, .english]

    /// The languages the user added to Hebrew and English.
    @Published private(set) var added: [RecordingLanguage]

    /// What the language menus show. A language a profile chose is there too,
    /// without becoming one of the user's.
    var choices: [RecordingLanguage] { choices(with: current) }

    /// `choices`, and `selected` when the user has since removed it.
    func choices(with selected: RecordingLanguage?) -> [RecordingLanguage] {
        let all = Self.alwaysThere + added
        guard let selected, !all.contains(selected) else { return all }
        return all + [selected]
    }

    /// The languages a recording tagged `code` could be transcribed in instead.
    func choices(otherThan code: String) -> [RecordingLanguage] {
        let own = RecordingLanguage.known(code)
        return choices.filter { $0 != own }
    }

    /// Languages this Mac is set to that aren't in the menus. Only offered,
    /// never added by themselves.
    var suggested: [RecordingLanguage] {
        var seen = Set(choices)
        return preferredLanguages.compactMap(RecordingLanguage.known).filter { seen.insert($0).inserted }
    }

    func add(_ language: RecordingLanguage) {
        guard !Self.alwaysThere.contains(language), !added.contains(language) else { return }
        added.append(language)
        saveAdded()
    }

    /// Recordings in it keep their language. When it was the current one,
    /// English takes over: it uses the same model.
    func remove(_ language: RecordingLanguage) {
        guard let index = added.firstIndex(of: language) else { return }
        added.remove(at: index)
        saveAdded()
        if current == language { current = .english }
    }

    private func saveAdded() { defaults.set(added.map(\.rawValue), forKey: Self.addedKey) }

    /// The administrator-forced fields, if any. Empty (`ManagedSettings.empty`)
    /// unless `MilaApp` passes the system's managed preferences.
    private let managed: ManagedSettings

    /// Whether a configuration profile locks `field` (see `ManagedSettings`).
    func isManaged(_ field: ManagedField) -> Bool { managed.isManaged(field) }

    private let defaults: UserDefaults
    private let preferredLanguages: [String]
    private static let key = "recording.language"
    private static let addedKey = "recording.languages"

    init(defaults: UserDefaults = .standard, managed: ManagedSettings = .empty,
         preferredLanguages: [String] = Locale.preferredLanguages) {
        self.defaults = defaults
        self.managed = managed
        self.preferredLanguages = preferredLanguages
        var seen = Set(Self.alwaysThere)
        added = (defaults.stringArray(forKey: Self.addedKey) ?? [])
            .compactMap(RecordingLanguage.init(rawValue:))
            .filter { seen.insert($0).inserted }
        let raw = defaults.string(forKey: Self.key)
        if let forced = managed.recordingLanguage {
            // The user's stored choice stays in `defaults` untouched, so
            // removing the profile brings it back.
            self.storedCurrent = forced
        } else if let raw, let stored = RecordingLanguage(rawValue: raw) {
            self.storedCurrent = stored
        } else {
            // Unrecognised — a fresh install, or the retired `"auto"` left in
            // defaults by an older build. Fall back to Hebrew and rewrite the
            // key: `init` doesn't go through `current`'s setter, so without
            // this the stale value would sit in the plist until the user
            // touched the picker.
            self.storedCurrent = .hebrew
            if raw != nil {
                defaults.set(RecordingLanguage.hebrew.rawValue, forKey: Self.key)
            }
        }
    }
}

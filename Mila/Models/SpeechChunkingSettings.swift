import Foundation

/// Whether batch transcription is cut at its silences before it reaches
/// whisper (#465).
///
/// Whisper loops and invents text over long pauses, and spends decoding time on
/// them. With this on, a recording is cut into speech chunks and only those are
/// transcribed. Off by default.
///
/// The user's choice is stored only when they make it. Until then
/// `defaultOnLanguages` decides, per language, so a later release can turn the
/// feature on for the languages it has been checked on without touching anyone
/// who chose "off", and without turning it on for one that has not been checked.
@MainActor
final class SpeechChunkingSettings: ObservableObject {
    static let key = "transcription.speechChunking"

    /// nil until the user touches the switch.
    @Published private var choice: Bool?
    private let defaults: UserDefaults
    private let defaultOnLanguages: Set<String>

    init(defaults: UserDefaults = .standard, defaultOnLanguages: Set<String> = []) {
        self.defaults = defaults
        self.defaultOnLanguages = defaultOnLanguages
        self.choice = defaults.object(forKey: Self.key) as? Bool
    }

    /// The switch in Settings. Reads on while some language is chunked by default.
    var isOn: Bool {
        get { choice ?? !defaultOnLanguages.isEmpty }
        set {
            choice = newValue
            defaults.set(newValue, forKey: Self.key)
        }
    }

    func isEnabled(for language: String) -> Bool {
        choice ?? defaultOnLanguages.contains(language)
    }
}

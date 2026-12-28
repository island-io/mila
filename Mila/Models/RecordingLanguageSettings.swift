import Foundation
import Combine
import os
import TranscriptionCore

private let languageSettingsLog = Logger(subsystem: "io.island.whisper.IslandWhisper",
                                         category: "RecordingLanguage")

/// One language a recording can be transcribed in: an entry in the user's
/// editable list (Settings → Languages), seeded with Hebrew and English.
///
/// The language is always an explicit choice — there is deliberately no
/// auto-detect option. Detection sounds free but isn't: it can only be as good
/// as the model behind it, and the model itself is picked *from* this setting
/// (Hebrew → the ivrit.ai finetune, everything else → the multilingual one,
/// and the same split for a remote endpoint's two model ids). "Let the model
/// decide" therefore meant "guess which specialist to ask before knowing the
/// language", which produced worse transcripts than simply saying which
/// language you're about to speak. Legacy `"auto"` values are read as Hebrew.
///
/// `Recording.language` stores only the code, so this type is a UI and
/// routing layer over that string — never part of recordings.json.
struct RecordingLanguage: Identifiable, Hashable, Codable {
    /// A whisper language code (`"he"`, `"ru"`), lowercased. The id.
    var code: String
    /// Regional flag shown in pickers. Empty means none — a language is not a
    /// country, so there is no flag to derive (English → 🇬🇧 or 🇺🇸 is a
    /// preference).
    var flagEmoji: String
    /// `WhisperModel.name` to transcribe with locally; nil = the multilingual
    /// default.
    var modelName: String?
    /// Removed by the user. Kept rather than deleted so recordings already in
    /// this language still resolve to its flag, direction and model — and so
    /// adding it back restores its settings.
    var isHidden: Bool

    var id: String { code }

    init(code: String, flagEmoji: String = "", modelName: String? = nil, isHidden: Bool = false) {
        self.code = code.lowercased()
        self.flagEmoji = flagEmoji
        self.modelName = modelName
        self.isHidden = isHidden
    }

    /// English name from CLDR, matching Mila's English-only chrome.
    var displayName: String {
        Self.nameLocale.localizedString(forLanguageCode: code) ?? code.uppercased()
    }

    /// Built once — `displayName` is read for every row of every picker.
    private static let nameLocale = Locale(identifier: "en")

    /// Flag and name for menus ("🇮🇱 Hebrew"), or just the name when the
    /// entry has no flag — a user-added language starts without one.
    var label: String {
        flagEmoji.isEmpty ? displayName : "\(flagEmoji) \(displayName)"
    }

    /// Script direction from CLDR, so Arabic, Farsi, Urdu and Yiddish lay out
    /// right-to-left without anyone having to know to tick a box.
    var isRTL: Bool {
        Locale.Language(identifier: code).characterDirection == .rightToLeft
    }

    /// What the flag field stores: trimmed, at most three Characters (a flag
    /// emoji is one; "UK" is two). Empty means no flag.
    nonisolated static func normalizedFlag(_ input: String) -> String {
        String(input.trimmingCharacters(in: .whitespacesAndNewlines).prefix(3))
    }

    /// Whether a search typed into the Add Language list matches this entry,
    /// by English name or by code. An empty search matches everything.
    func matches(search: String) -> Bool {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        return displayName.localizedCaseInsensitiveContains(q) || code.localizedCaseInsensitiveContains(q)
    }

    /// Script direction for a STORED code — `iw` and regional forms included
    /// (`he-IL`). Direction comes from the code alone, so it needs no list: a
    /// recording in a removed or never-added language still lays out
    /// correctly. The legacy `auto` and `""` are NOT read as Hebrew here,
    /// unlike `resolve`: they say nothing about what was spoken (model
    /// routing sends `auto` to the multilingual model too), so callers let
    /// the text decide, as they always have.
    nonisolated static func isRTL(code: String) -> Bool {
        let normalized = code.lowercased()
        guard normalized != "auto", !normalized.isEmpty else { return false }
        return resolve(normalized, in: seeds).isRTL
    }

    // Lenient decode: a list written by a newer build may lack or add fields,
    // and a failed decode would throw away the user's whole list.
    private enum CodingKeys: String, CodingKey { case code, flagEmoji, modelName, isHidden }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(code: try c.decode(String.self, forKey: .code),
                  flagEmoji: try c.decodeIfPresent(String.self, forKey: .flagEmoji) ?? "",
                  modelName: try c.decodeIfPresent(String.self, forKey: .modelName),
                  isHidden: try c.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false)
    }

    // MARK: - Seeds

    // Model names come from the catalog, so a renamed entry can't leave a
    // seed pointing at nothing (which would quietly route Hebrew to the
    // multilingual default).
    static let hebrew = RecordingLanguage(code: "he", flagEmoji: "🇮🇱",
                                          modelName: WhisperModel.ivritLarge.name)
    /// British flag matches the user's "Israel and UK" mental model.
    static let english = RecordingLanguage(code: "en", flagEmoji: "🇬🇧",
                                           modelName: WhisperModel.openaiTurbo.name)

    /// The list a fresh install starts with, in picker order.
    static let seeds: [RecordingLanguage] = [.hebrew, .english]

    /// A recording's stored per-recording summary language
    /// (`Recording.summaryLanguage`), or nil for "no override". Strict: only
    /// a whisper code exactly as the app writes it. recordings.json and
    /// .milashare files are untrusted, and a guessed language would be a
    /// silent override (`bugbot-rules/untrusted-persisted-data.md`). Any
    /// whisper language is accepted, not only the user's list, so a
    /// colleague's Russian summary language survives sharing.
    nonisolated static func summaryLanguage(stored code: String) -> RecordingLanguage? {
        guard WhisperEngine.supportedLanguageCodes.contains(code) else { return nil }
        return resolve(code, in: seeds)
    }

    // MARK: - Resolution

    /// The entry a stored code means — for displaying and re-transcribing a
    /// recording. Never nil, and deliberately looks at HIDDEN entries too:
    /// removing a language only stops offering it, while every recording
    /// already made in it must keep resolving forever.
    ///
    /// Order:
    /// 1. legacy aliases → `he`: `iw` (Locale doesn't canonicalize it), the
    ///    retired `auto`, and `""` — recordings from before per-language UX
    ///    were always Hebrew. Model routing handles `auto` separately.
    /// 2. exact match in `list`
    /// 3. regional variant in `list` (`he-IL`, `en_GB`)
    /// 4. a seed with that code (a hand-edited list that dropped it)
    /// 5. synthesized: Locale-derived name/direction, no flag, default model
    nonisolated static func resolve(_ code: String, in list: [RecordingLanguage]) -> RecordingLanguage {
        var normalized = code.lowercased()
        if ["iw", "auto", ""].contains(normalized) { normalized = "he" }
        if let exact = list.first(where: { $0.code == normalized }) { return exact }
        if let variant = list.first(where: { isVariant(normalized, of: $0.code) }) { return variant }
        if let seed = seeds.first(where: { isVariant(normalized, of: $0.code) }) { return seed }
        return RecordingLanguage(code: normalized)
    }

    /// The language part of a code, lowercased, with any region dropped:
    /// `en-US` and `en_GB` → `en`. Empty for an empty code.
    nonisolated static func baseCode(of code: String) -> String {
        code.lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first.map(String.init) ?? ""
    }

    /// Whether `code` is `base` or a regional form of it (`en-US`, `en_GB`).
    /// A bare `hasPrefix` would also swallow unrelated codes that merely start
    /// with those letters — `"enochian"` must not pick the English model.
    nonisolated static func isVariant(_ code: String, of base: String) -> Bool {
        code == base || code.hasPrefix("\(base)-") || code.hasPrefix("\(base)_")
    }
}

/// The user's language list and the language the next recording uses.
@MainActor
final class RecordingLanguageSettings: ObservableObject {
    /// Every entry, hidden ones included (they back `resolve`). Publishes only
    /// on user edits — never at audio cadence — so it is safe on this
    /// App-level `@StateObject` (#280).
    @Published private(set) var languages: [RecordingLanguage]

    /// Code of the language for the next voice memo / app-audio recording.
    /// Always a visible entry.
    @Published private(set) var currentCode: String {
        didSet {
            guard currentCode != oldValue else { return }
            defaults.set(currentCode, forKey: Self.key)
        }
    }

    /// The active language. Setting an entry that isn't visible is ignored —
    /// the active language must always be one the pickers offer.
    ///
    /// When a configuration profile locks it (`ManagedSettings`), every write
    /// is refused before anything is stored, published or persisted. The
    /// toolbar picker is disabled then, so this only catches programmatic
    /// writes.
    var current: RecordingLanguage {
        // The offered entry when there is one: a locked language the user had
        // hidden is offered un-hidden, and pickers compare whole entries.
        get { configured(currentCode) ?? resolve(currentCode) }
        set {
            guard !isManaged(.recordingLanguage),
                  let entry = configured(newValue.code) else { return }
            currentCode = entry.code
        }
    }

    /// Entries the pickers offer, in list order. A language locked by a
    /// configuration profile is always among them — un-hidden if the user
    /// removed it, appended if they never added it — so the active language
    /// is one the pickers show. That happens here, in memory, and never in
    /// the stored list: removing the profile leaves the list as it was.
    var visible: [RecordingLanguage] { Self.offered(languages, locked: lockedCode) }

    /// The code a configuration profile locks the language to, if any.
    var lockedCode: String? { managed.recordingLanguage?.code }

    /// `visible` for a given stored list — for a subscriber that receives
    /// the list from `$languages` (whose emitted value is the NEW list,
    /// while the property still holds the old one).
    nonisolated static func offered(_ list: [RecordingLanguage], locked: String?) -> [RecordingLanguage] {
        var out = list.filter { !$0.isHidden || $0.code == locked }
        if let locked, !list.contains(where: { $0.code == locked }) {
            out.append(RecordingLanguage.resolve(locked, in: list))
        }
        return out.map { var l = $0; l.isHidden = false; return l }
    }

    /// The administrator-forced fields, if any. Empty (`ManagedSettings.empty`)
    /// unless `MilaApp` passes the system's managed preferences.
    private let managed: ManagedSettings

    /// Whether a configuration profile locks `field` (see `ManagedSettings`).
    func isManaged(_ field: ManagedField) -> Bool { managed.isManaged(field) }

    private let defaults: UserDefaults
    private static let key = "recording.language"
    private static let listKey = "recording.languages"

    init(defaults: UserDefaults = .standard, managed: ManagedSettings = .empty) {
        self.defaults = defaults
        self.managed = managed

        // Seed only when the key is ABSENT. Undecodable bytes (or a list with
        // nothing visible) fall back to the seeds in memory but are left on
        // disk untouched, so a decode bug never overwrites the user's list.
        let loaded: [RecordingLanguage]
        if let data = defaults.data(forKey: Self.listKey) {
            let decoded = Self.decodeList(data)
            loaded = (decoded?.contains { !$0.isHidden } == true) ? decoded! : RecordingLanguage.seeds
        } else {
            loaded = RecordingLanguage.seeds
            if let data = try? JSONEncoder().encode(loaded) {
                defaults.set(data, forKey: Self.listKey)
            }
        }
        self.languages = loaded

        // Stored code → the visible entry it means; anything else (a fresh
        // install, the retired "auto", a since-removed language) lands on the
        // first visible entry. Rewrite a stored value that changed — `didSet`
        // doesn't fire from `init`, so a stale value would otherwise sit in
        // the plist until the user touched the picker. A fresh install writes
        // nothing: "never chosen" stays distinguishable from "chose Hebrew".
        let raw = defaults.string(forKey: Self.key)
        let firstVisible = loaded.first { !$0.isHidden }!.code
        let resolved = raw.map { RecordingLanguage.resolve($0, in: loaded) }
        let active = resolved.flatMap { r in loaded.first { $0.code == r.code && !$0.isHidden } }?.code
            ?? firstVisible
        if let forced = managed.recordingLanguage {
            // The user's stored choice stays in `defaults` untouched, so
            // removing the profile brings it back.
            self.currentCode = forced.code
        } else {
            self.currentCode = active
            if let raw, raw != active {
                defaults.set(active, forKey: Self.key)
            }
        }
    }

    /// The stored list, entry by entry, or nil when the bytes aren't a JSON
    /// array at all. The defaults plist is user-editable and may come from
    /// another build, so each row is checked on its own and a bad one is
    /// dropped rather than costing the user the whole list
    /// (`bugbot-rules/untrusted-persisted-data.md`):
    ///
    /// - a row that doesn't decode (no `code`, wrong type);
    /// - a code whisper can't transcribe — `add` refuses those, and offering
    ///   one would only fail at transcription time;
    /// - a repeated code — every lookup is by code and the pickers use it as
    ///   the row id, so the first one wins.
    private nonisolated static func decodeList(_ data: Data) -> [RecordingLanguage]? {
        struct Row: Decodable {
            let entry: RecordingLanguage?
            init(from decoder: Decoder) throws { entry = try? RecordingLanguage(from: decoder) }
        }
        guard let rows = try? JSONDecoder().decode([Row].self, from: data) else { return nil }
        var seen: Set<String> = []
        let kept = rows.compactMap(\.entry).filter {
            WhisperEngine.supportedLanguageCodes.contains($0.code) && seen.insert($0.code).inserted
        }
        if kept.count != rows.count {
            languageSettingsLog.error("language list: dropped \(rows.count - kept.count, privacy: .public) of \(rows.count, privacy: .public) stored entries (undecodable, unknown to whisper, or duplicate)")
        }
        return kept
    }

    /// The visible entry for `code` (exact or regional variant), or nil.
    /// Drives every picker: a hidden or unknown language is not offered.
    func configured(_ code: String) -> RecordingLanguage? {
        let r = RecordingLanguage.resolve(code, in: languages)
        return visible.first { $0.code == r.code }
    }

    /// What a stored code means, hidden entries included. Never nil.
    func resolve(_ code: String) -> RecordingLanguage {
        RecordingLanguage.resolve(code, in: languages)
    }

    /// The entries a language picker offers: the visible list, plus `code`
    /// at the end when it is set but no longer (or never) offered — a
    /// summary or output language chosen before the user removed it still
    /// shows its ✓ instead of silently looking unset.
    func choices(including code: String?) -> [RecordingLanguage] {
        guard let code, configured(code) == nil else { return visible }
        return visible + [resolve(code)]
    }

    /// The languages a recording in `code` can be re-transcribed INTO: every
    /// offered language except its own, in list order. Re-running in its own
    /// language is a separate action that works even when that language is
    /// no longer offered, so it isn't listed here.
    func retranscribeTargets(for code: String) -> [RecordingLanguage] {
        let own = resolve(code).code
        return visible.filter { $0.code != own }
    }

    /// Whether `remove(code:)` would succeed — drives the Remove button.
    /// The locked language doesn't count toward "keep at least one": it goes
    /// away with the profile, and the user must still have one of their own
    /// then.
    /// Whether a dictation or recording is capturing in `code` right now.
    /// `MilaApp` wires this; the settings object knows nothing about either.
    /// Not part of `canRemove`: it isn't published, so a view that disabled a
    /// control on it would go stale. Settings asks on the click and says why.
    var isInUse: @MainActor (String) -> Bool = { _ in false }

    func canRemove(code: String) -> Bool {
        let code = code.lowercased()
        let locked = lockedCode
        return code != locked
            && languages.contains { $0.code == code && !$0.isHidden }
            && languages.filter({ !$0.isHidden && $0.code != locked }).count > 1
    }

    /// The Add Language list: every language whisper can transcribe that
    /// isn't offered yet, sorted by English name. A previously removed
    /// entry comes back as stored (`isHidden`, flag and model intact), so the
    /// list can mark it and adding it restores its settings.
    func addableLanguages() -> [RecordingLanguage] {
        let offered = Set(visible.map(\.code))
        // Names are looked up once per entry, not once per comparison: the
        // Add sheet calls this on every keystroke of its search field.
        return WhisperEngine.supportedLanguageCodes
            .filter { !offered.contains($0) }
            .map { code in languages.first { $0.code == code } ?? RecordingLanguage(code: code) }
            .map { (name: $0.displayName, entry: $0) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { $0.entry }
    }

    // MARK: - Editing
    //
    // Each edit assigns `languages` once — one publish, one write.

    /// Offer `code` in the pickers. Returns the entry, or nil when whisper
    /// can't transcribe the code: it reaches `whisper_lang_id` verbatim, so a
    /// regional variant or a typo would fail at transcription time instead.
    ///
    /// A hidden code is un-hidden with its previous flag and model, in its
    /// original place — removal is a lossless round trip. A visible code is
    /// returned unchanged.
    @discardableResult
    func add(code: String) -> RecordingLanguage? {
        let code = code.lowercased()
        guard WhisperEngine.supportedLanguageCodes.contains(code) else { return nil }
        var list = languages
        if let i = list.firstIndex(where: { $0.code == code }) {
            guard list[i].isHidden else { return list[i] }
            list[i].isHidden = false
            commit(list)
            return list[i]
        }
        let entry = RecordingLanguage(code: code)
        list.append(entry)
        commit(list)
        return entry
    }

    /// Stop offering `code` for new recordings. The entry is hidden, never
    /// deleted, so recordings already in it keep their flag, direction and
    /// model. Refused (false) for the last visible entry, for a code that
    /// isn't visible, and for a language a configuration profile locks.
    /// Removing the active language re-points it at the first entry still
    /// visible.
    @discardableResult
    func remove(code: String) -> Bool {
        let code = code.lowercased()
        guard canRemove(code: code), !isInUse(code),
              let i = languages.firstIndex(where: { $0.code == code })
        else { return false }
        var list = languages
        list[i].isHidden = true
        commit(list)
        if currentCode == code, !isManaged(.recordingLanguage), let first = visible.first {
            currentCode = first.code
        }
        return true
    }

    /// Change an existing entry's flag and model. Visibility is untouched —
    /// that goes through `add`/`remove` and their guards — and an unknown
    /// code is ignored rather than added.
    func update(_ entry: RecordingLanguage) {
        var list = languages
        guard let i = list.firstIndex(where: { $0.code == entry.code.lowercased() }) else { return }
        list[i].flagEmoji = entry.flagEmoji
        list[i].modelName = entry.modelName
        guard list[i] != languages[i] else { return }
        commit(list)
    }

    private func commit(_ list: [RecordingLanguage]) {
        languages = list
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: Self.listKey)
        }
    }
}

import XCTest
@testable import Mila

@MainActor
final class RecordingLanguageSettingsTests: XCTestCase {

    private var defaults: UserDefaults!
    private let suite = "RecordingLanguageSettingsTests"

    override func setUp() async throws {
        try await super.setUp()
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    func test_fresh_install_defaults_to_hebrew() {
        let settings = RecordingLanguageSettings(defaults: defaults)
        XCTAssertEqual(settings.current, .hebrew)
    }

    func test_assignment_persists_across_instances() {
        let first = RecordingLanguageSettings(defaults: defaults)
        first.current = .english

        let reloaded = RecordingLanguageSettings(defaults: defaults)
        XCTAssertEqual(reloaded.current, .english)
    }

    /// `Recording.language` is a free-form ISO code (legacy `"he"`,
    /// `"he-IL"`, even `"iw"` from very old recordings). The decoding helper
    /// must keep all of those mapping to Hebrew.
    func test_language_code_decoding_handles_legacy_iso_variants() {
        XCTAssertEqual(RecordingLanguage.fromCode("he"), .hebrew)
        XCTAssertEqual(RecordingLanguage.fromCode("HE"), .hebrew)
        XCTAssertEqual(RecordingLanguage.fromCode("he-IL"), .hebrew)
        XCTAssertEqual(RecordingLanguage.fromCode("iw"), .hebrew)
        XCTAssertEqual(RecordingLanguage.fromCode("en"), .english)
        XCTAssertEqual(RecordingLanguage.fromCode("en-US"), .english)
    }

    /// Unknown / future language codes fall back to Hebrew rather than
    /// crashing — recordings created before this struct existed are tagged
    /// "he", and the UI should treat anything unrecognized the same way.
    func test_unknown_language_code_falls_back_to_hebrew() {
        XCTAssertEqual(RecordingLanguage.fromCode("xx"), .hebrew)
        XCTAssertEqual(RecordingLanguage.fromCode(""), .hebrew)
    }

    /// Only `en` and its regional forms are English. A bare prefix match would
    /// route anything starting with those letters to the English model, against
    /// the documented "unrecognised → Hebrew" contract.
    func test_language_code_decoding_does_not_prefix_match_unrelated_codes() {
        XCTAssertEqual(RecordingLanguage.fromCode("en_GB"), .english)
        XCTAssertEqual(RecordingLanguage.fromCode("enochian"), .hebrew)
        XCTAssertEqual(RecordingLanguage.fromCode("held"), .hebrew,
                       "Unrecognised codes land on Hebrew either way, but not via a prefix match")
    }

    /// Auto-detect was removed: the language is always an explicit choice.
    func test_only_hebrew_and_english_are_offered_until_one_is_added() {
        XCTAssertEqual(RecordingLanguageSettings(defaults: defaults, preferredLanguages: ["fr-FR"]).choices,
                       [.hebrew, .english], "a language of this Mac is only suggested")
        XCTAssertNil(RecordingLanguage(rawValue: "auto"))
    }

    // MARK: - Every language whisper knows

    private func language(_ code: String) throws -> RecordingLanguage { try XCTUnwrap(RecordingLanguage(rawValue: code)) }

    func test_every_language_has_names_and_its_code_round_trips() {
        XCTAssertEqual(RecordingLanguage.all.count, 100)
        XCTAssertEqual(Set(RecordingLanguage.all.map(\.displayName)).count, 100, "two would look the same in the list")
        for language in RecordingLanguage.all {
            XCTAssertEqual(RecordingLanguage(rawValue: language.rawValue), language)
            XCTAssertEqual(RecordingLanguage.fromCode(language.rawValue), language)
            XCTAssertEqual(RecordingLanguage.known(language.rawValue + "-XX"), language)
            XCTAssertNotEqual(language.displayName, language.rawValue.uppercased(), "no name for \(language.rawValue)")
            XCTAssertFalse(language.nativeName.isEmpty)
        }
    }

    func test_the_spellings_macOS_uses() {
        for (code, expected) in [("nb-NO", "no"), ("fil-PH", "tl"), ("zh-Hant-HK", "zh"), ("pt_BR", "pt"), ("yue-HK", "yue")] {
            XCTAssertEqual(RecordingLanguage.known(code)?.rawValue, expected, code)
        }
        XCTAssertNil(RecordingLanguage.known("xx"))
        XCTAssertNil(RecordingLanguage(rawValue: "fr-FR"), "only the code as Mila stores it")
    }

    func test_right_to_left_languages() {
        XCTAssertEqual(RecordingLanguage.all.filter(\.isRTL).map(\.rawValue).sorted(), ["ar", "fa", "he", "ps", "sd", "ur", "yi"])
        XCTAssertTrue(RecordingLanguage.isRTL(code: "ar-EG"))
        for code in ["fr", "auto", "", "xx"] { XCTAssertFalse(RecordingLanguage.isRTL(code: code), code) }
    }

    func test_only_hebrew_has_hebrew_speaker_labels() {
        for language in RecordingLanguage.all where language != .hebrew {
            XCTAssertEqual("SPEAKER_00".friendlySpeakerLabel(language: language.rawValue), "Speaker A")
        }
    }

    // MARK: - The user's languages

    func test_an_added_language_is_in_the_menus_and_stays_after_a_relaunch() throws {
        let settings = RecordingLanguageSettings(defaults: defaults)
        settings.add(try language("fr"))
        settings.add(try language("ar"))
        settings.add(try language("fr"))
        settings.add(.english)
        XCTAssertEqual(settings.current, .hebrew, "adding one doesn't switch to it")
        let reloaded = RecordingLanguageSettings(defaults: defaults)
        for menu in [settings, reloaded] { XCTAssertEqual(menu.choices.map(\.rawValue), ["he", "en", "fr", "ar"]) }
    }

    func test_removing_the_current_language_goes_to_english() throws {
        let settings = RecordingLanguageSettings(defaults: defaults)
        settings.current = try language("fr")
        XCTAssertEqual(settings.added.map(\.rawValue), ["fr"], "one chosen by a settings file gets into the menus")
        settings.remove(try language("fr"))
        XCTAssertEqual(settings.current, .english)
        XCTAssertEqual(settings.choices, [.hebrew, .english])
        settings.remove(.hebrew)
        XCTAssertEqual(settings.choices, [.hebrew, .english])
        XCTAssertEqual(RecordingLanguageSettings(defaults: defaults).choices, [.hebrew, .english])
    }

    func test_a_menu_keeps_showing_what_is_chosen_after_it_was_removed() throws {
        let settings = RecordingLanguageSettings(defaults: defaults)
        XCTAssertEqual(settings.choices(with: try language("fr")).map(\.rawValue), ["he", "en", "fr"])
        XCTAssertEqual(settings.choices(with: .english), [.hebrew, .english])
        XCTAssertEqual(settings.choices(with: nil), [.hebrew, .english])
    }

    func test_what_a_recording_can_be_processed_in_instead() throws {
        let settings = RecordingLanguageSettings(defaults: defaults)
        XCTAssertEqual(settings.choices(otherThan: "he"), [.english])
        settings.add(try language("fr"))
        XCTAssertEqual(settings.choices(otherThan: "en-US").map(\.rawValue), ["he", "fr"])
        XCTAssertEqual(settings.choices(otherThan: "fr"), [.hebrew, .english])
        XCTAssertEqual(settings.choices(otherThan: "auto").count, 3)
    }

    func test_this_macs_languages_are_suggested_once() throws {
        let settings = RecordingLanguageSettings(
            defaults: defaults, preferredLanguages: ["en-IL", "fr-FR", "he-IL", "fr-CA", "tlh", "nb-NO"])
        XCTAssertEqual(settings.suggested.map(\.rawValue), ["fr", "no"])
        settings.add(try language("fr"))
        XCTAssertEqual(settings.suggested.map(\.rawValue), ["no"])
        XCTAssertEqual(settings.current, .hebrew)
    }

    func test_stored_languages_that_make_no_sense_are_skipped() {
        defaults.set(["fr", "klingon", "he", "fr", ""], forKey: "recording.languages")
        XCTAssertEqual(RecordingLanguageSettings(defaults: defaults).choices.map(\.rawValue), ["he", "en", "fr"])
        defaults.set("fr", forKey: "recording.languages")
        _ = RecordingLanguageSettings(defaults: defaults)
    }

    func test_the_list_to_add_from_starts_with_the_languages_mila_is_good_at() throws {
        let settings = RecordingLanguageSettings(defaults: defaults)
        settings.add(try language("fr"))
        let groups = AddLanguageSheet.groups(search: "", settings: settings)
        XCTAssertEqual(groups.map(\.title), ["Works best", "Other languages"])
        XCTAssertEqual(groups.flatMap(\.languages).count, 97, "all but the three in the menus")
        XCTAssertTrue(groups[0].languages.contains(try language("de")))
        XCTAssertNil(try language("en").details)
        XCTAssertEqual(try language("de").details, "Deutsch")
        XCTAssertEqual(try language("hi").details?.hasSuffix("May have many mistakes"), true)
        XCTAssertEqual(try language("yo").details?.hasSuffix("May have many mistakes"), true, "nothing published")
        XCTAssertEqual(try language("ar").details, "العربية")
        for search in ["german", "DEUTSCH", " de "] {
            XCTAssertTrue(AddLanguageSheet.groups(search: search, settings: settings)
                .flatMap(\.languages).contains(try language("de")), search)
        }
        XCTAssertEqual(AddLanguageSheet.groups(search: "turkce", settings: settings).flatMap(\.languages).map(\.rawValue), ["tr"])
        XCTAssertTrue(AddLanguageSheet.groups(search: "zzz", settings: settings).isEmpty)
        XCTAssertEqual(AddLanguageSheet.nothingFound(search: "zzz", settings: settings), "No language with that name.")
        XCTAssertTrue(AddLanguageSheet.groups(search: "french", settings: settings).isEmpty)
        XCTAssertEqual(AddLanguageSheet.nothingFound(search: "french", settings: settings), "French is already in your languages.")
    }

    /// A recording tagged by an older build still carries `"auto"`; the UI must
    /// read it as Hebrew rather than crashing or showing a blank language.
    func test_legacy_auto_code_reads_as_hebrew() {
        XCTAssertEqual(RecordingLanguage.fromCode("auto"), .hebrew)
    }

    /// Someone upgrading from a build that had auto-detect has `"auto"` sitting
    /// in defaults. It must resolve to Hebrew *and* be rewritten, so the stale
    /// value doesn't linger in the plist.
    func test_persisted_auto_migrates_to_hebrew() {
        defaults.set("auto", forKey: "recording.language")

        let settings = RecordingLanguageSettings(defaults: defaults)
        XCTAssertEqual(settings.current, .hebrew)
        XCTAssertEqual(defaults.string(forKey: "recording.language"), "he",
                       "The retired value must be rewritten, not just ignored")
    }

    /// A fresh install has no stored value — don't write one just to migrate
    /// nothing (that would make "never chosen" indistinguishable from "chose
    /// Hebrew" for any future first-run logic).
    func test_fresh_install_does_not_write_a_language() {
        _ = RecordingLanguageSettings(defaults: defaults)
        XCTAssertNil(defaults.string(forKey: "recording.language"))
    }
}

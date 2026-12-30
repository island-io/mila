import XCTest
@testable import TranscriptionCore

/// Tests for `WhisperEngine.languageParams(for:)` — the policy behind the
/// `params.language` / `params.detect_language` pair passed to `whisper_full`.
///
/// Regression: the engine used to set `detect_language = true` whenever the
/// language was "auto" (or empty). In whisper.cpp, `detect_language` does NOT
/// mean "auto-detect then transcribe" — it means "return right after language
/// detection, skip transcription" (`if (params.detect_language) return 0;`
/// in whisper_full). Passing `language = "auto"` alone already triggers
/// detect-and-transcribe. The result: every local transcription with the 🌐
/// Auto-detect toolbar language completed "successfully" with ZERO segments —
/// an empty transcript, no error anywhere. (The remote path was unaffected,
/// which masked the bug for remote-backend users.)
final class LanguageParamsTests: XCTestCase {

    func test_auto_language_never_sets_detect_language() {
        let p = WhisperEngine.languageParams(for: "auto")
        XCTAssertEqual(p.language, "auto")
        XCTAssertFalse(p.detectLanguage,
                       "detect_language=true makes whisper_full return before transcribing — Auto-detect must rely on language=\"auto\" alone")
    }

    func test_empty_language_normalizes_to_auto_without_detect_flag() {
        let p = WhisperEngine.languageParams(for: "")
        XCTAssertEqual(p.language, "auto",
                       "whisper_lang_id rejects an empty string; it must normalize to \"auto\"")
        XCTAssertFalse(p.detectLanguage)
    }

    func test_every_language_of_the_model_is_there_once() {
        let codes = WhisperEngine.supportedLanguageCodes
        XCTAssertEqual(codes.count, 100)
        XCTAssertEqual(Set(codes).count, codes.count)
        XCTAssertTrue(Set(["he", "en", "fr", "ar", "yi", "haw", "yue"]).isSubset(of: codes))
    }

    /// whisper has no answer for these; its -1 would be used as a language.
    func test_a_code_whisper_doesnt_have_becomes_one_it_does() {
        for (code, expected) in [("en-US", "en"), ("pt_BR", "pt"), ("iw", "he"), ("FR", "fr"), ("xx", "auto")] {
            XCTAssertEqual(WhisperEngine.languageParams(for: code).language, expected, code)
        }
    }

    func test_explicit_languages_pass_through_unchanged() {
        for lang in WhisperEngine.supportedLanguageCodes {
            let p = WhisperEngine.languageParams(for: lang)
            XCTAssertEqual(p.language, lang)
            XCTAssertFalse(p.detectLanguage)
        }
    }
}

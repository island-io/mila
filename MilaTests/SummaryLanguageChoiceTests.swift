import XCTest
@testable import Mila

/// The tick in "Summary language" follows the summary that is there, not the
/// one that was asked for.
@MainActor
final class SummaryLanguageChoiceTests: XCTestCase {
    private let english = "The team agreed to ship the new plan next week, and Dana will prepare the slides for it."
    private let hebrew = "הצוות החליט להשיק את התוכנית החדשה בשבוע הבא, ודנה תכין את המצגת עם ה-API."
    private let french = "L'équipe a décidé de lancer la nouvelle offre la semaine prochaine, et Dana prépare la présentation."

    private func shown(_ summary: String?, asked: String?, transcript: String = "we met and talked",
                       global: LiveAISettings.OutputLanguage = .auto) -> SummaryLanguageChoice {
        var recording = Recording(title: "T", source: .microphone, audioFileName: "a.wav", language: "en", fullText: transcript)
        recording.summary = summary
        recording.summaryLanguage = asked
        return .shown(for: recording, global: global)
    }

    func test_a_language_that_was_asked_for_and_never_written_is_not_ticked() {
        XCTAssertEqual(shown(english, asked: "he"), .standard)
        XCTAssertEqual(shown(english, asked: "fr"), .standard)
        XCTAssertEqual(shown(french, asked: "he"), .language(RecordingLanguage(rawValue: "fr")!))
        XCTAssertEqual(shown(hebrew, asked: "en", global: .english), .language(.hebrew))
    }

    func test_a_language_the_summary_is_in_is_ticked() {
        XCTAssertEqual(shown(hebrew, asked: "he"), .language(.hebrew))
        XCTAssertEqual(shown(french, asked: "fr"), .language(RecordingLanguage(rawValue: "fr")!))
        XCTAssertEqual(shown(english, asked: "en"), .language(.english))
        XCTAssertEqual(shown(english, asked: nil), .standard)
    }

    /// Nothing to go by: the tick stays with what was asked for.
    func test_no_summary_or_a_short_one_keeps_the_choice() {
        XCTAssertEqual(shown(nil, asked: "he"), .language(.hebrew))
        XCTAssertEqual(shown("OK.", asked: "he"), .language(.hebrew))
    }

    /// macOS takes these for a similar language, and is sure of it.
    func test_a_language_macos_does_not_know_is_taken_at_its_word() {
        let summaries = [
            "fa": "تیم تصمیم گرفت برنامه جدید را هفته آینده منتشر کند و دانا اسلایدها را برای آن آماده خواهد کرد.",
            "mn": "Баг ирэх долоо хоногт шинэ төлөвлөгөөг эхлүүлэхээр шийдсэн бөгөөд Дана үүнд зориулж слайд бэлтгэнэ.",
            "ms": "Pasukan itu bersetuju untuk melancarkan pelan baharu minggu depan, dan Dana akan menyediakan slaid untuknya.",
            "af": "Die span het besluit om die nuwe plan volgende week bekend te stel, en Dana sal die skyfies daarvoor voorberei.",
            "bs": "Tim je odlučio da sljedeće sedmice pokrene novi plan, a Dana će pripremiti prezentaciju za sastanak.",
            "sr": "Тим је одлучио да следеће недеље покрене нови план, а Дана ће припремити презентацију за састанак.",
            "yi": "די מאַנשאַפֿט האָט באַשלאָסן אָנצוהייבן דעם נײַעם פּלאַן קומענדיקע וואָך, און דינה וועט צוגרייטן די פּרעזענטאַציע.",
        ]
        for (code, summary) in summaries {
            XCTAssertEqual(shown(summary, asked: code), .language(RecordingLanguage(rawValue: code)!), code)
        }
        XCTAssertEqual(shown(hebrew, asked: "sr"), .language(.hebrew), "other letters are never a mistake")
        XCTAssertEqual(shown(english, asked: "sr"), .standard, "and none of them is taken for English")
    }
}

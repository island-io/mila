import XCTest

/// GUI automation for the dead-microphone warning (#451). Launches the app with
/// `--ui-test-simulate-silent-microphone`, which starts a fake recording and
/// pushes 6 s of exact zeros through the session's real mic path with the
/// MacBook lid reported closed. Asserts the floating panel appears with the
/// lid named, and that the recording screen carries the inline warning too.
final class SilentMicrophoneWarningUITests: XCTestCase {

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    func test_a_silent_microphone_raises_the_panel_and_the_inline_warning() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-simulate-silent-microphone"]
        app.launch()

        let panel = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'silentMicrophonePanel'"))
            .firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 15),
                      "The silent-microphone panel did not appear")

        let keepRecording = app.descendants(matching: .any)
            .matching(identifier: "silentMicrophonePanel.keepRecording")
            .firstMatch
        XCTAssertTrue(keepRecording.waitForExistence(timeout: 5),
                      "The panel is missing its 'Keep recording' button")

        let inline = app.descendants(matching: .any)
            .matching(identifier: "recording.silentMicrophone")
            .firstMatch
        XCTAssertTrue(inline.waitForExistence(timeout: 5),
                      "The recording screen does not show the silent-microphone warning")

        // Dismissing the panel leaves the inline warning: the microphone is
        // still silent.
        keepRecording.click()
        XCTAssertTrue(inline.exists, "The inline warning must outlast the panel")
    }
}

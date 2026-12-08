import XCTest

final class RecordingBulkActionsUITests: XCTestCase {
    func test_delete_restore_and_confirm_permanent_deletion() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test-clean-store", "--ui-test-seed-recording",
            "-SUEnableAutomaticChecks", "NO"
        ]
        app.launch()
        defer { app.terminate() }

        let folder = element(app, "sidebar.folder.default")
        let inlineRecording = element(app, "sidebar.recording.Seed Recording")
        let historyRecording = element(app, "history.row.Seed Recording")
        let detailTitle = element(app, "detail.title.label")
        let trash = element(app, "sidebar.trash")

        XCTAssertTrue(inlineRecording.waitForExistence(timeout: 10))
        inlineRecording.click()
        XCTAssertTrue(detailTitle.waitForExistence(timeout: 10))
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(detailTitle.waitForNonExistence(timeout: 5))
        XCTAssertTrue(inlineRecording.waitForNonExistence(timeout: 5))

        XCTAssertTrue(trash.waitForExistence(timeout: 5))
        trash.click()
        XCTAssertTrue(historyRecording.waitForExistence(timeout: 10))
        app.typeKey("a", modifierFlags: .command)
        let restore = element(app, "bulk.restore")
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        restore.click()
        XCTAssertTrue(historyRecording.waitForNonExistence(timeout: 5))

        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        XCTAssertTrue(inlineRecording.waitForExistence(timeout: 5))
        inlineRecording.click()
        XCTAssertTrue(detailTitle.waitForExistence(timeout: 5))
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(detailTitle.waitForNonExistence(timeout: 5))
        trash.click()
        XCTAssertTrue(historyRecording.waitForExistence(timeout: 10))
        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(restore.waitForExistence(timeout: 5))

        app.typeKey(.delete, modifierFlags: [])
        // The Touch Bar mirrors these labels. Click the on-screen sheet.
        let sheet = app.sheets.firstMatch
        let cancel = sheet.buttons.matching(NSPredicate(format: "label == %@", "Cancel")).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.click()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        XCTAssertTrue(historyRecording.exists, "Cancel must leave the recording in Trash")

        app.typeKey(.delete, modifierFlags: [])
        let confirm = sheet.buttons.matching(NSPredicate(format: "label == %@", "Delete Permanently")).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.click()
        XCTAssertTrue(historyRecording.waitForNonExistence(timeout: 5))
    }

    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}

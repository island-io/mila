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
        let historyRecording = element(app, "history.row.Seed Recording")
        let detailTitle = element(app, "detail.title.label")
        let trash = element(app, "sidebar.trash")

        XCTAssertTrue(folder.waitForExistence(timeout: 10))
        folder.click()
        XCTAssertTrue(historyRecording.waitForExistence(timeout: 10))
        historyRecording.click()
        XCTAssertTrue(detailTitle.waitForExistence(timeout: 10))
        app.typeKey(.delete, modifierFlags: [])
        // An open recording asks before it goes to the trash.
        let keep = sheetButton(app, "Cancel")
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        keep.click()
        XCTAssertTrue(keep.waitForNonExistence(timeout: 5))
        XCTAssertTrue(detailTitle.exists, "Cancel must leave the recording open")
        app.typeKey(.delete, modifierFlags: [])
        confirmMoveToTrash(app)
        XCTAssertTrue(detailTitle.waitForNonExistence(timeout: 5))
        XCTAssertTrue(historyRecording.waitForNonExistence(timeout: 5))

        XCTAssertTrue(trash.waitForExistence(timeout: 5))
        trash.click()
        XCTAssertTrue(historyRecording.waitForExistence(timeout: 10))
        app.typeKey("a", modifierFlags: .command)
        let restore = element(app, "bulk.restore")
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        restore.click()
        XCTAssertTrue(historyRecording.waitForNonExistence(timeout: 5))

        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        folder.click()
        XCTAssertTrue(historyRecording.waitForExistence(timeout: 5))
        historyRecording.click()
        XCTAssertTrue(detailTitle.waitForExistence(timeout: 5))
        app.typeKey(.delete, modifierFlags: [])
        confirmMoveToTrash(app)
        XCTAssertTrue(detailTitle.waitForNonExistence(timeout: 5))
        trash.click()
        XCTAssertTrue(historyRecording.waitForExistence(timeout: 10))
        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(restore.waitForExistence(timeout: 5))

        app.typeKey(.delete, modifierFlags: .command)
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

    func test_command_delete_in_detail_trims_lines_without_trashing_recording() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test-clean-store", "--ui-test-seed-recording",
            "-SUEnableAutomaticChecks", "NO"
        ]
        app.launchEnvironment["MILA_UI_TEST_SEED_TRANSCRIPT_LINES"] = "1"
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10),
                      "The main window must open before checking the transcript fixture")
        let folder = element(app, "sidebar.folder.default")
        XCTAssertTrue(folder.waitForExistence(timeout: 10))
        folder.click()
        let recording = element(app, "history.row.Seed Recording")
        XCTAssertTrue(recording.waitForExistence(timeout: 10))
        recording.click()
        let first = text(app, "First seeded transcript line.")
        let second = text(app, "Second seeded transcript line.")
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(second.exists)
        first.click()

        // With a line selected, plain Delete is about the line: it must not
        // trash the recording, nor even offer to.
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertFalse(app.sheets.firstMatch.waitForExistence(timeout: 2),
                       "Delete with transcript lines selected must not ask to trash the recording")
        XCTAssertTrue(element(app, "detail.title.label").exists)

        app.typeKey(.delete, modifierFlags: .command)
        let sheet = app.sheets.firstMatch
        XCTAssertTrue(text(sheet, "Delete this line?").waitForExistence(timeout: 5))
        let confirm = sheet.buttons.matching(NSPredicate(format: "label == %@", "Delete")).firstMatch
        XCTAssertTrue(confirm.exists)
        confirm.click()

        XCTAssertTrue(first.waitForNonExistence(timeout: 5))
        XCTAssertTrue(second.exists)
        XCTAssertTrue(element(app, "detail.title.label").exists)
        folder.click()
        XCTAssertTrue(recording.waitForExistence(timeout: 5), "Deleting a transcript line must keep the recording out of Trash")
    }

    /// The Touch Bar mirrors dialog labels, so match the on-screen sheet.
    private func sheetButton(_ app: XCUIApplication, _ label: String) -> XCUIElement {
        app.sheets.firstMatch.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    private func confirmMoveToTrash(_ app: XCUIApplication) {
        let confirm = sheetButton(app, "Move to Trash")
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.click()
    }

    private func text(_ parent: XCUIElement, _ value: String) -> XCUIElement {
        parent.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", value, value))
            .firstMatch
    }

    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}

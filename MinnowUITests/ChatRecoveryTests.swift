import XCTest

@MainActor final class ChatRecoveryTests: XCTestCase {
    let question = "What changed in SwiftUI web views this year?"
    func start(_ flags: String...) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-reset-app-state", "-ui-test-web-search-demo"] + flags
        app.launch()
        XCTAssertTrue(app.staticTexts[question].waitForExistence(timeout: 8))
        return app
    }

    func select(_ title: String, in app: XCUIApplication) {
        app.buttons["sidebar.toggle"].tap()
        XCTAssertTrue(app.buttons["sidebar.dismiss"].waitForExistence(timeout: 5))
        app.staticTexts[title].firstMatch.tap()
    }

    func edit(_ app: XCUIApplication) {
        app.staticTexts[question].press(forDuration: 1)
        app.buttons["Edit"].tap()
        XCTAssertTrue(app.buttons["chat.edit.cancel"].waitForExistence(timeout: 4))
    }

    func testEditKeepsUnrelatedPhotoOutOfTheEditor() {
        let app = start("-ui-test-composer-image")
        XCTAssertTrue(app.staticTexts["Image attached"].waitForExistence(timeout: 5))
        edit(app)
        XCTAssertFalse(app.buttons["Remove Image"].exists)
        app.buttons["chat.edit.cancel"].tap()
        XCTAssertTrue(app.buttons["Remove Image"].waitForExistence(timeout: 5))
    }

    func testRetainedPhotoIsVisibleAndRemovingItDoesNotChangeTheDraft() {
        let app = start("-ui-test-image-message", "-ui-test-composer-image")
        XCTAssertTrue(app.buttons["Attached image"].waitForExistence(timeout: 5))
        edit(app)
        XCTAssertTrue(app.buttons["Remove Image"].waitForExistence(timeout: 5))
        app.buttons["Remove Image"].tap()
        XCTAssertFalse(app.buttons["Remove Image"].exists)
        app.buttons["chat.edit.cancel"].tap()
        XCTAssertTrue(app.buttons["Remove Image"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Attached image"].waitForExistence(timeout: 5))
    }

    func testSendingEditPreservesUnsentTextAndPhoto() {
        let app = start("-ui-test-fixed-reply", "-ui-test-composer-image")
        let input = app.textViews.firstMatch
        input.tap()
        input.typeText("unsent draft")
        edit(app)
        app.buttons["Send"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Edited reply."].waitForExistence(timeout: 8))
        XCTAssertEqual(input.value as? String, "unsent draft")
        XCTAssertTrue(app.buttons["Remove Image"].exists)
    }

    func testUnsentNewChatSurvivesAVisitToHistory() {
        let app = start()
        let input = app.textViews.firstMatch
        func newChat() {
            app.buttons["sidebar.toggle"].tap()
            app.buttons["New Chat"].firstMatch.tap()
            XCTAssertTrue(app.staticTexts[question].waitForNonExistence(timeout: 5))
            XCTAssertTrue(input.waitForExistence(timeout: 5))
        }
        newChat()
        input.tap()
        input.typeText("Still working")
        select("Web Search Preview", in: app)
        XCTAssertTrue(app.staticTexts[question].waitForExistence(timeout: 5))
        XCTAssertNotEqual(input.value as? String, "Still working")
        newChat()
        XCTAssertEqual(input.value as? String, "Still working")
    }

    func testUnavailableFirstSendKeepsDraftAndOpensModelManagement() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-reset-app-state", "-ui-test-apple-unavailable"]
        app.launch()
        app.buttons["onboarding.skip"].tap()
        let input = app.textViews.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("Keep my question")
        app.buttons["Send"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Language Models"].waitForExistence(timeout: 6))
        app.buttons["Done"].tap()
        XCTAssertEqual(input.value as? String, "Keep my question")
        app.navigationBars.staticTexts["Apple Intelligence"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Manage Models"].waitForExistence(timeout: 5))
    }

    func testKeepExistingChats() {
        let app = start("-ui-test-image-message")
        let photo = app.buttons["Attached image"].firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 8))
        let wait = XCTWaiter()
        _ = wait.wait(for: [XCTestExpectation(description: "Age disposable JPEG past 15 second grace period")], timeout: 16)
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.buttons["sidebar.toggle"].waitForExistence(timeout: 8))
        select("Web Search Preview", in: app)
        XCTAssertTrue(photo.waitForExistence(timeout: 8))
        app.terminate()
        app.launchArguments = ["-ui-test-store-open-failure"]
        app.launch()
        let keep = app.buttons["Keep Existing Chats"].firstMatch
        XCTAssertTrue(keep.waitForExistence(timeout: 8))
        keep.tap()
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "Wait for sweep")], timeout: 4)
        app.terminate()
        app.launchArguments = []
        app.launch()
        XCTAssertTrue(app.buttons["sidebar.toggle"].waitForExistence(timeout: 8))
        select("Web Search Preview", in: app)
        XCTAssertTrue(app.staticTexts[question].waitForExistence(timeout: 8))
        XCTAssertTrue(photo.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["Image unavailable"].exists)
    }
}

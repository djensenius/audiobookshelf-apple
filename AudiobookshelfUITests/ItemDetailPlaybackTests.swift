import XCTest

final class ItemDetailPlaybackTests: XCTestCase {
    @MainActor
    func testDetailPausesAndResumesItsBook() {
        continueAfterFailure = false
        let app = signIn(launchArguments: ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"])
        open(.item, in: app)
        let button = app.buttons["item.play"].firstMatch
        XCTAssertTrue(button.waitForEnabled(timeout: Self.fixtureTimeout))
        button.press()
        let pause = expectation(for: NSPredicate(format: "label == %@", "Pause"), evaluatedWith: button)
        wait(for: [pause], timeout: Self.fixtureTimeout)
        XCTAssertTrue(button.isEnabled)
        XCTAssertTrue(app.buttons["player.pause"].firstMatch.waitForExistence(timeout: Self.fixtureTimeout))
        button.press()
        let paused = expectation(for: NSPredicate(format: "label != %@", "Pause"), evaluatedWith: button)
        wait(for: [paused], timeout: Self.fixtureTimeout)
        XCTAssertTrue(["Play", "Resume", "Play Again"].contains(button.label))
        XCTAssertTrue(app.buttons["player.play"].firstMatch.waitForExistence(timeout: Self.fixtureTimeout))
        button.press()
        let resumed = expectation(for: NSPredicate(format: "label == %@", "Pause"), evaluatedWith: button)
        wait(for: [resumed], timeout: Self.fixtureTimeout)
    }
}

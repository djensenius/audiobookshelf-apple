import XCTest

final class ItemDetailPlaybackTests: XCTestCase {
    #if os(iOS)
        /// Reopens Player with the mini player present, in the dark audit's screen order.
        @MainActor
        func testReopeningPlayerPositionsPlayAboveMiniPlayer() {
            continueAfterFailure = false
            let app = signIn(
                launchArguments: [
                    "-ABSTheme", "dark", "-UIPreferredContentSizeCategoryName",
                    "UICTContentSizeCategoryAccessibilityXXXL",
                ])
            for screen in [FixtureScreen.home, .library, .item, .player, .settings, .downloads, .missingItem] {
                open(screen, in: app)
            }
            open(.item, in: app)
            let play = app.buttons["item.play"].firstMatch
            let mini = app.buttons["player.mini"].firstMatch
            XCTAssertTrue(play.exists)
            XCTAssertTrue(mini.exists)
            XCTContext.runActivity(named: "Before reopening: Play \(play.frame), mini \(mini.frame)") { _ in }
            open(.player, in: app)
            app.buttons["player.minimize"].firstMatch.press()
            XCTAssertTrue(play.waitForExistence(timeout: Self.fixtureTimeout))
            XCTAssertTrue(mini.waitForExistence(timeout: Self.fixtureTimeout))
            let playFrame = play.frame
            let miniFrame = mini.frame
            XCTContext.runActivity(named: "After reopening: Play \(playFrame), mini \(miniFrame)") { _ in }
            XCTAssertFalse(playFrame.isNull || playFrame.isEmpty, "Play has no measurable frame")
            XCTAssertFalse(miniFrame.isNull || miniFrame.isEmpty, "The mini player has no measurable frame")
            XCTAssertFalse(playFrame.intersects(miniFrame), "Play is obscured by the mini player")
        }
    #endif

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

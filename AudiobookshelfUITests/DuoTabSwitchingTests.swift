import XCTest

#if os(iOS)
    final class DuoTabSwitchingTests: XCTestCase {
        override func setUp() {
            continueAfterFailure = false
        }

        /// A detail pushed from Home must not cover another tab, and Home must retain its path.
        @MainActor
        func testHomeDetailToSearchAndBack() {
            let app = signIn()
            let home = app.descendants(matching: .any)["home.screen"].firstMatch
            let card = home.descendants(matching: .any)["item.li_pride"].firstMatch
            for _ in 0..<4 where !card.isHittable { home.swipeUp() }
            XCTAssertTrue(card.waitForExistence(timeout: Self.fixtureTimeout), "Home has no Pride card")
            card.press()

            let detail = app.descendants(matching: .any)["item.detail"].firstMatch
            let title = detail.descendants(matching: .any)["item.title"].firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout), "The Home item didn't load")
            XCTAssertEqual(title.label, "Pride and Prejudice")

            // The reported screen also has a mini player for the book.
            let play = app.buttons["item.play"].firstMatch
            XCTAssertTrue(play.waitForEnabled(timeout: Self.fixtureTimeout), "Play isn't enabled")
            play.press()
            let mini = app.buttons["player.mini"].firstMatch
            XCTAssertTrue(mini.waitForExistence(timeout: Self.fixtureTimeout), "The mini player didn't appear")

            let searchTab = app.buttons["tab.search"].firstMatch
            if !searchTab.isHittable { app.buttons["tab.home"].firstMatch.press() }
            XCTAssertTrue(searchTab.waitForExistence(timeout: Self.fixtureTimeout), "Search tab is missing")
            print(
                "Window size class: \(app.windows.firstMatch.horizontalSizeClass); Search tab frame: \(searchTab.frame)"
            )
            searchTab.press()
            let search = app.descendants(matching: .any)["search.screen"].firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: Self.fixtureTimeout), "Search root didn't appear")
            XCTAssertTrue(searchTab.isSelected, "Search tab isn't selected")
            XCTAssertTrue(mini.exists, "The mini player disappeared")
            XCTAssertTrue(detail.waitForNonExistence(timeout: Self.fixtureTimeout), "Home detail still covers Search")

            app.buttons["tab.library"].firstMatch.press()
            let library = app.descendants(matching: .any)["library.screen"].firstMatch
            XCTAssertTrue(library.waitForExistence(timeout: Self.fixtureTimeout), "Library root didn't appear")
            XCTAssertTrue(detail.waitForNonExistence(timeout: Self.fixtureTimeout), "Home detail still covers Library")

            app.buttons["tab.downloads"].firstMatch.press()
            let downloads = app.descendants(matching: .any)["downloads.screen"].firstMatch
            XCTAssertTrue(downloads.waitForExistence(timeout: Self.fixtureTimeout), "Downloads root didn't appear")
            XCTAssertTrue(
                detail.waitForNonExistence(timeout: Self.fixtureTimeout), "Home detail still covers Downloads")

            searchTab.press()
            XCTAssertTrue(search.waitForExistence(timeout: Self.fixtureTimeout), "Search root didn't return")
            XCTAssertTrue(detail.waitForNonExistence(timeout: Self.fixtureTimeout), "Home detail still covers Search")

            app.buttons["tab.home"].firstMatch.press()
            XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout), "Home didn't restore its detail")
            XCTAssertEqual(title.label, "Pride and Prejudice")
            app.buttons["BackButton"].firstMatch.press()
            XCTAssertTrue(home.waitForExistence(timeout: Self.fixtureTimeout), "Back didn't return to Home")
        }
    }
#endif

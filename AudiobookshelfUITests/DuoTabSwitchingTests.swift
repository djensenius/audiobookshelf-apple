import XCTest

#if os(iOS)
    final class DuoTabSwitchingTests: XCTestCase {
        override func setUp() {
            continueAfterFailure = false
        }

        /// Checks Home's path; Search's path has separate coverage in SearchTabSelectionTests.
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

            let homeTab = app.buttons["tab.home"].firstMatch
            let searchTab = app.buttons["tab.search"].firstMatch
            XCTAssertTrue(searchTab.waitForExistence(timeout: Self.fixtureTimeout), "Search tab is missing")
            XCTAssertTrue(homeTab.isSelected, "Home isn't selected before the switch")
            XCTAssertTrue(title.exists && title.isHittable, "Home detail isn't visible before the switch")
            XCTAssertEqual(title.label, "Pride and Prejudice")
            XCTAssertTrue(searchTab.isHittable, "Search tab isn't directly tappable")
            attachScreen(app, named: "home-detail-before-search")
            searchTab.press()
            let search = app.descendants(matching: .any)["search.screen"].firstMatch
            attachScreen(app, named: "after-search-tap")
            XCTAssertTrue(search.waitForExistence(timeout: Self.fixtureTimeout), "Search root didn't appear")
            XCTAssertTrue(searchTab.isSelected, "Search tab isn't selected")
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

        @MainActor
        private func attachScreen(_ app: XCUIApplication, named name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .deleteOnSuccess
            add(attachment)
        }
    }
#endif

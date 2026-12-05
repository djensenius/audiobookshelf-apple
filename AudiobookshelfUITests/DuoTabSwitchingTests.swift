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

            // Match the screenshot: the mini player's Play button means playback is paused.
            let pause = app.buttons["player.pause"].firstMatch
            let resume = app.buttons["player.play"].firstMatch
            if pause.waitForExistence(timeout: 3) && pause.isHittable { pause.press() }
            XCTAssertTrue(resume.waitForExistence(timeout: Self.fixtureTimeout), "Playback didn't pause")
            XCTAssertTrue(resume.isHittable, "The mini player's Play button isn't visible")

            let homeTab = app.buttons["tab.home"].firstMatch
            let searchTab = app.buttons["tab.search"].firstMatch
            XCTAssertTrue(searchTab.waitForExistence(timeout: Self.fixtureTimeout), "Search tab is missing")
            print(
                "Device orientation: \(XCUIDevice.shared.orientation.rawValue); "
                    + "window: \(app.windows.firstMatch.frame); "
                    + "size class: \(app.windows.firstMatch.horizontalSizeClass.rawValue); "
                    + "Home tab: \(homeTab.frame); Search tab: \(searchTab.frame)"
            )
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

        @MainActor
        private func attachScreen(_ app: XCUIApplication, named name: String) {
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
#endif

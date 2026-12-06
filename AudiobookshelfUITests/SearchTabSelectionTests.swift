import XCTest

#if os(iOS)
    final class SearchTabSelectionTests: XCTestCase {
        override func setUp() {
            continueAfterFailure = false
        }

        @MainActor
        func testSearchResultBackAndRetainedDetailOnTabSwitch() {
            let app = signIn(launchArguments: ["-ABSTabSearchFixture"])
            let searchTab = app.buttons["tab.search"].firstMatch
            let homeTab = app.buttons["tab.home"].firstMatch
            searchTab.press()
            let search = app.descendants(matching: .any)["search.screen"].firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: Self.fixtureTimeout))

            let field = app.searchFields.firstMatch
            if !field.isHittable {
                let reveal = app.navigationBars.buttons["Search"].firstMatch
                XCTAssertTrue(reveal.waitForExistence(timeout: Self.fixtureTimeout), "Search field is unavailable")
                reveal.press()
            }
            XCTAssertTrue(field.waitForExistence(timeout: Self.fixtureTimeout))
            field.press()
            field.typeText("Pride")
            let result = app.buttons["search.result.books.li_pride"].firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: Self.fixtureTimeout), "Search result did not load")
            result.press()
            let detail = app.descendants(matching: .any)["item.detail"].firstMatch
            let title = detail.descendants(matching: .any)["item.title"].firstMatch
            XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout))
            app.buttons["BackButton"].firstMatch.press()
            XCTAssertTrue(result.waitForExistence(timeout: Self.fixtureTimeout), "Back did not show results")

            result.press()
            XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout))
            homeTab.press()
            let home = app.descendants(matching: .any)["home.screen"].firstMatch
            let card = home.descendants(matching: .any)["item.li_pride"].firstMatch
            for _ in 0..<4 where !card.isHittable { home.swipeUp() }
            XCTAssertTrue(card.waitForExistence(timeout: Self.fixtureTimeout))
            card.press()
            XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout))

            searchTab.press()
            XCTAssertTrue(search.waitForExistence(timeout: Self.fixtureTimeout), "Search did not return to root")
            XCTAssertTrue(detail.waitForNonExistence(timeout: Self.fixtureTimeout), "Search retained its detail")
            XCTAssertTrue(result.waitForExistence(timeout: Self.fixtureTimeout), "Search results were lost")
            // Opening the result again dismisses the Search keyboard, revealing the compact tab bar.
            result.press()
            XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout))
            XCTAssertTrue(homeTab.isHittable, "Home tab is obscured")
            homeTab.press()
            XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout), "Home lost its detail")
            app.buttons["BackButton"].firstMatch.press()
            XCTAssertTrue(home.waitForExistence(timeout: Self.fixtureTimeout))
        }

        @MainActor
        func testProgrammaticNavigationAndRestoration() {
            let app = signIn(launchArguments: ["-ABSTabSelectionProbe"])
            exerciseProgrammaticNavigation(in: app)
        }

        @MainActor
        func testRegularToCompactRepair() {
            let app = signIn(launchArguments: ["-ABSTabSelectionProbe", "-ABSTabRegularProbe"])
            app.buttons["tabProbe.restore"].press()
            XCTAssertTrue(app.descendants(matching: .any)["item.title"].firstMatch.waitForExistence(timeout: 20))
            app.buttons["tabProbe.home"].press()
            if app.windows.firstMatch.horizontalSizeClass == .compact {
                app.buttons["tabProbe.normalize"].press()
            } else {
                app.buttons["tabProbe.series"].press()
                app.buttons["tabProbe.compact"].press()
            }
            XCTAssertTrue(app.buttons["tab.library"].firstMatch.isSelected)
            app.buttons["tabProbe.search"].press()
            XCTAssertTrue(app.buttons["tab.search"].firstMatch.isSelected)
            XCTAssertTrue(app.descendants(matching: .any)["item.title"].firstMatch.waitForExistence(timeout: 20))
        }

        @MainActor
        private func exerciseProgrammaticNavigation(in app: XCUIApplication) {
            let title = app.descendants(matching: .any)["item.title"].firstMatch
            let search = app.descendants(matching: .any)["search.screen"].firstMatch
            app.buttons["tabProbe.restore"].press()
            XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout), "Restoration lost Search detail")
            app.buttons["tabProbe.remount"].press()
            XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout), "Remount lost Search detail")
            app.buttons["tabProbe.home"].press()
            app.buttons["tabProbe.search"].press()
            XCTAssertTrue(app.buttons["tab.search"].firstMatch.isSelected)
            XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout), "Direct selection lost Search detail")
            app.buttons["tabProbe.itemLink"].press()
            XCTAssertTrue(app.buttons["tab.library"].firstMatch.isSelected)
            app.buttons["tabProbe.search"].press()
            XCTAssertTrue(app.buttons["tab.search"].firstMatch.isSelected)
            XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout), "Item link lost Search detail")
            app.buttons["tabProbe.home"].press()
            app.buttons["tabProbe.searchLink"].press()
            XCTAssertTrue(search.waitForExistence(timeout: Self.fixtureTimeout), "Search link did not show root")
        }
    }
#endif

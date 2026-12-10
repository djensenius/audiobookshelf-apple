import XCTest

#if os(iOS)
    final class SearchTabSelectionTests: XCTestCase {
        override func setUp() {
            continueAfterFailure = false
        }

        @MainActor
        func testSearchResultBackAndReturnToRootOnTabSwitch() {
            let app = signIn()
            let searchTab = app.descendants(matching: .any)["tab.search"].firstMatch
            let homeTab = app.descendants(matching: .any)["tab.home"].firstMatch
            XCTAssertTrue(searchTab.waitForExistence(timeout: Self.fixtureTimeout), "Search tab didn't appear")
            let searchLabel = searchTab.label
            searchTab.press()
            let search = app.descendants(matching: .any)["search.screen"].firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: Self.fixtureTimeout))

            let field = app.searchFields.firstMatch
            if !field.isHittable {
                let reveal = app.navigationBars.buttons.matching(
                    NSPredicate(format: "label == %@", searchLabel)
                ).firstMatch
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
            // The probe changes only SwiftUI's size class, not the device's physical size.
            let app = signIn(launchArguments: ["-ABSTabSelectionProbe", "-ABSTabRegularProbe"])
            app.buttons["tabProbe.restore"].press()
            assertSearchDetail(in: app, after: "Restoration")
            app.buttons["tabProbe.home"].press()
            let sizeClass = app.windows.firstMatch.horizontalSizeClass
            if UIDevice.current.userInterfaceIdiom == .pad {
                XCTAssertEqual(sizeClass, .regular, "The iPad repair test requires a regular-width window")
            }
            if sizeClass == .compact {
                app.buttons["tabProbe.normalize"].press()
            } else {
                app.buttons["tabProbe.series"].press()
                app.buttons["tabProbe.compact"].press()
            }
            XCTAssertTrue(app.buttons["tab.library"].firstMatch.isSelected)
            app.buttons["tabProbe.search"].press()
            assertSearchDetail(in: app, after: "Size-class repair")
        }

        @MainActor
        private func exerciseProgrammaticNavigation(in app: XCUIApplication) {
            let search = app.descendants(matching: .any)["search.screen"].firstMatch
            app.buttons["tabProbe.restore"].press()
            assertSearchDetail(in: app, after: "Restoration")
            app.buttons["tabProbe.remount"].press()
            assertSearchDetail(in: app, after: "Remount")
            app.buttons["tabProbe.home"].press()
            app.buttons["tabProbe.search"].press()
            assertSearchDetail(in: app, after: "Direct selection")
            app.buttons["tabProbe.itemLink"].press()
            XCTAssertTrue(app.buttons["tab.library"].firstMatch.isSelected)
            assertPrideDetail(in: app, after: "Item link")
            app.buttons["tabProbe.search"].press()
            assertSearchDetail(in: app, after: "Item link")
            app.buttons["BackButton"].firstMatch.press()
            let visibleSearch = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "hittable == true"), object: search)
            XCTAssertEqual(
                XCTWaiter().wait(for: [visibleSearch], timeout: Self.fixtureTimeout), .completed,
                "Back did not show the Search root")
            XCTAssertTrue(app.buttons["tab.search"].firstMatch.isSelected)
            let details = app.descendants(matching: .any).matching(identifier: "item.detail").allElementsBoundByIndex
            XCTAssertFalse(details.contains { $0.isHittable }, "A detail still covers the Search root")
            app.buttons["tabProbe.restore"].press()
            assertSearchDetail(in: app, after: "Restoration before Search link")
            app.buttons["tabProbe.home"].press()
            app.buttons["tabProbe.searchLink"].press()
            XCTAssertTrue(search.waitForExistence(timeout: Self.fixtureTimeout), "Search link did not show root")
        }

        @MainActor
        private func assertSearchDetail(in app: XCUIApplication, after action: String) {
            XCTAssertTrue(app.buttons["tab.search"].firstMatch.isSelected, "\(action) did not select Search")
            assertPrideDetail(in: app, after: action)
        }

        @MainActor
        private func assertPrideDetail(in app: XCUIApplication, after action: String) {
            let title = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier == %@ AND label == %@", "item.title", "Pride and Prejudice"))
                .firstMatch
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: title)
            XCTAssertEqual(
                XCTWaiter().wait(for: [visible], timeout: Self.fixtureTimeout), .completed,
                "\(action) did not show the Pride detail")
        }
    }
#endif

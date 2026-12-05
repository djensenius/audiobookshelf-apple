import XCTest

/// Exercises the Search tab's own stack with a result served by the fixture server.
final class SearchNavigationTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testSearchResultBackAndTabSwitching() {
        let app = signIn()
        let searchTab = app.descendants(matching: .any)["tab.search"].firstMatch
        XCTAssertTrue(searchTab.waitForExistence(timeout: Self.fixtureTimeout), "Search tab didn't appear")
        searchTab.press()

        let field = app.searchFields.firstMatch
        // In regular width SwiftUI initially presents `.searchable` as a navigation-bar button.
        if !field.waitForExistence(timeout: 3) {
            let reveal = app.navigationBars.buttons.firstMatch
            XCTAssertTrue(
                reveal.waitForExistence(timeout: Self.fixtureTimeout), "Search has no field or toolbar button")
            reveal.press()
        }
        XCTAssertTrue(field.waitForExistence(timeout: Self.fixtureTimeout), "Search field didn't appear")
        field.press()
        field.typeText("pride\n")
        let result = app.buttons["search.result.books.li_pride"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: Self.fixtureTimeout), "Pride search result didn't appear")
        result.press()

        let detail = app.descendants(matching: .any)["item.detail"].firstMatch
        let title = detail.descendants(matching: .any)["item.title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout), "Search didn't open the item")
        XCTAssertEqual(title.label, "Pride and Prejudice")

        let home = app.descendants(matching: .any)["tab.home"].firstMatch
        XCTAssertTrue(home.isHittable, "Home tab isn't available from the item")
        home.press()
        XCTAssertTrue(
            app.descendants(matching: .any)["home.screen"].firstMatch.waitForExistence(timeout: Self.fixtureTimeout),
            "Home didn't appear")
        searchTab.press()
        XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout), "Search didn't retain its item")

        let back = app.buttons["BackButton"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: Self.fixtureTimeout), "Search item has no Back button")
        back.press()
        XCTAssertTrue(result.waitForExistence(timeout: Self.fixtureTimeout), "Back didn't return to search results")
    }
}

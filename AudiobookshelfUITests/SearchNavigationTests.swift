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
        let searchLabel = searchTab.label
        searchTab.press()

        let field = searchField(in: app, searchTab: searchTab)
        field.press()
        field.typeText("pride\n")
        let result = app.buttons["search.result.books.li_pride"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: Self.fixtureTimeout), "Pride search result didn't appear")
        result.press()

        let detail = app.descendants(matching: .any)["item.detail"].firstMatch
        let title = detail.descendants(matching: .any)["item.title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: Self.fixtureTimeout), "Search didn't open the item")
        XCTAssertEqual(title.label, "Pride and Prejudice")
        XCTAssertTrue(wait(for: { searchTab.isSelected && title.isHittable }, timeout: Self.fixtureTimeout))

        let back = app.buttons["BackButton"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: Self.fixtureTimeout), "Search item has no Back button")
        back.press()
        XCTAssertTrue(
            wait(for: { result.isHittable && !title.isHittable }, timeout: Self.fixtureTimeout),
            "Back didn't return to visible search results")
        result.press()
        XCTAssertTrue(wait(for: { title.isHittable }, timeout: Self.fixtureTimeout))

        let home = app.descendants(matching: .any)["tab.home"].firstMatch
        XCTAssertTrue(home.isHittable, "Home tab isn't available from the item")
        home.press()
        let homeCard = app.descendants(matching: .any)["home.screen"].firstMatch
            .descendants(matching: .any)["item.li_frankenstein"].firstMatch
        XCTAssertTrue(
            wait(for: { home.isSelected && homeCard.isHittable && !title.isHittable }, timeout: Self.fixtureTimeout),
            "Home wasn't selected and visible, or Search's item remained visible")
        searchTab.press()
        let search = app.descendants(matching: .any)["search.screen"].firstMatch
        let searchField = app.searchFields.firstMatch
        let reveal = app.navigationBars.buttons.matching(NSPredicate(format: "label == %@", searchLabel)).firstMatch
        XCTAssertTrue(
            wait(
                for: {
                    search.exists
                        && !title.isHittable
                        && (result.isHittable || searchField.isHittable || reveal.isHittable)
                        && !homeCard.isHittable
                },
                timeout: Self.fixtureTimeout),
            "Search didn't return to its root, or Home remained visible")
    }

    @MainActor
    func testAuthorSearchOpensAuthorAndBooks() {
        let app = signIn()
        let searchTab = app.descendants(matching: .any)["tab.search"].firstMatch
        XCTAssertTrue(searchTab.waitForExistence(timeout: Self.fixtureTimeout), "Search tab didn't appear")
        searchTab.press()
        let field = searchField(in: app, searchTab: searchTab)
        field.press()
        field.typeText("jane\n")
        let author = app.buttons["search.result.authors.aut_austen"].firstMatch
        XCTAssertTrue(author.waitForExistence(timeout: Self.fixtureTimeout), "Jane Austen search result didn't appear")
        author.press()
        let name = app.staticTexts["author.name"].firstMatch
        let book = app.descendants(matching: .any)["item.li_pride"].firstMatch
        XCTAssertTrue(
            wait(for: { searchTab.isSelected && name.isHittable && book.isHittable }, timeout: Self.fixtureTimeout),
            "Jane Austen and her books didn't appear")
        XCTAssertEqual(name.label, "Jane Austen")
    }

    /// SwiftUI's collapsed search control has no identifier. Match its localized label against
    /// the identified Search tab, rather than pressing an arbitrary navigation-bar button.
    @MainActor
    private func searchField(in app: XCUIApplication, searchTab: XCUIElement) -> XCUIElement {
        let field = app.searchFields.firstMatch
        let reveal = app.navigationBars.buttons.matching(NSPredicate(format: "label == %@", searchTab.label)).firstMatch
        XCTAssertTrue(
            wait(
                for: { searchTab.isSelected && (field.isHittable || reveal.isHittable) },
                timeout: Self.fixtureTimeout),
            "Search has neither a visible field nor its toolbar search button")
        if !field.isHittable { reveal.press() }
        XCTAssertTrue(wait(for: { field.isHittable }, timeout: Self.fixtureTimeout), "Search field isn't visible")
        return field
    }
}

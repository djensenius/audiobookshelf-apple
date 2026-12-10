import XCTest

/// Exercises the hidden-tab failure without hiding or changing a real navigation failure.
final class FixtureNavigationDiagnosticsTests: XCTestCase {
    @MainActor
    func testMissingSelectedTabReportsHierarchy() {
        let app = XCUIApplication()
        app.launchArguments += ["-ABSFixtures"]
        app.launch()

        let target = app.textFields["connect.address"].firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: Self.fixtureTimeout), "The connect screen didn't appear")
        XCTAssertTrue(target.isHittable, "The connect address isn't hittable")
        let selected = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'tab.' AND selected == true")).firstMatch
        let missingTarget = app.descendants(matching: .any)["tab.library"].firstMatch
        XCTAssertFalse(selected.exists)
        XCTAssertFalse(missingTarget.exists)

        // A hittable element satisfies the assertion. The two failures below are synthetic:
        // neither changes the fixture navigation assertions or expects a product failure.
        assertSelectedTabIsHittable(target, target: target, in: app)
        func checkFailure(target: XCUIElement, identifier: String) {
            let options = XCTExpectedFailure.Options()
            options.issueMatcher = { issue in
                let description = issue.compactDescription
                let sections = description.components(separatedBy: "\nSelected:")
                let selectedAndApp = sections.last?.components(separatedBy: "\nApp hierarchy:") ?? []
                return issue.type == .assertionFailure
                    && description.contains("The tab bar is hidden; selected exists: false, hittable: not queried")
                    && sections.count == 2 && sections[0].contains("Target:") && sections[0].contains(identifier)
                    && selectedAndApp.count == 2 && selectedAndApp[0].contains("tab.")
                    && selectedAndApp[1].contains("connect.address")
            }
            XCTExpectFailure("The connect screen has no selected tab: \(identifier)", options: options) {
                assertSelectedTabIsHittable(selected, target: target, in: app)
            }
        }
        checkFailure(target: target, identifier: "connect.address")
        checkFailure(target: missingTarget, identifier: "tab.library")
    }
}

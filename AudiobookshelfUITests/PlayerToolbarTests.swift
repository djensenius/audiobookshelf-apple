import XCTest

/// The full player's bottom toolbar on an iPad in portrait (#705). The split arrangement shows the
/// details pane only side by side, in landscape; in portrait only the player shows, so the toolbar
/// must keep a chapter entry, Bookmarks and Up Next (#698). A unit test covers only the axis rule
/// (`SplitArrangement.showsSecondaryPane(axis:)`).
final class PlayerToolbarTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    #if os(iOS)
        /// The light theme and the default text size (Large), whatever the simulator's appearance and
        /// text size, as in `ChapterHighlightTests`: at accessibility sizes the bar can move buttons
        /// into its overflow menu.
        private static let launchArguments = [
            "-ABSTheme", "light", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]

        /// On an iPad from iOS 27.1, where the player has arrangements (as in `NowPlayingView`), turned
        /// to portrait, the player shows the chapter-title entry, Bookmarks and Up Next, each hittable.
        /// Afterwards it turns back to the orientation it had, if that was portrait or landscape: in a
        /// fresh runner the device reports `.unknown`, which can't be set. Elsewhere it's skipped.
        @MainActor
        func testPortraitToolbarShowsChaptersBookmarksAndUpNext() throws {
            try XCTSkipUnless(
                UIDevice.current.userInterfaceIdiom == .pad, "Only an iPad's player has the split arrangement")
            guard #available(iOS 27.1, *) else { throw XCTSkip("The player has arrangements from iOS 27.1") }
            let initial = XCUIDevice.shared.orientation
            if initial.isPortrait || initial.isLandscape {
                addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = initial }
            }
            XCUIDevice.shared.orientation = .portrait
            let app = signIn(launchArguments: Self.launchArguments)
            open(.player, in: app)

            for (identifier, name) in [
                ("player.chapter", "Chapters"), ("player.bookmarks", "Bookmarks"), ("player.queue", "Up Next"),
            ] {
                let button = app.buttons[identifier].firstMatch
                XCTAssertTrue(
                    button.waitForExistence(timeout: Self.fixtureTimeout), "The portrait player has no \(name) button")
                XCTAssertTrue(button.isHittable, "The portrait player's \(name) button isn't hittable")
            }
            XCTAssertFalse(app.buttons["player.chapters"].exists, "The chapter title duplicates a toolbar button")
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "portrait-toolbar"
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        /// The transport (#736) is inline in the player's column, not a toolbar item: the play or pause
        /// button is hittable and isn't inside any toolbar.
        @MainActor
        func testTransportIsInlineNotInTheToolbar() throws {
            let app = signIn(launchArguments: Self.launchArguments)
            open(.player, in: app)

            // The mini player's play/pause sits under the full player, so pick the hittable one.
            let transport = app.buttons.matching(
                NSPredicate(format: "identifier IN {'player.play', 'player.pause'}"))
            XCTAssertTrue(
                transport.firstMatch.waitForExistence(timeout: Self.fixtureTimeout),
                "The player has no play or pause button")
            XCTAssertTrue(
                transport.allElementsBoundByIndex.contains(where: \.isHittable),
                "The play or pause button isn't hittable")
            let inToolbar = app.toolbars.buttons.matching(
                NSPredicate(format: "identifier IN {'player.play', 'player.pause'}"))
            XCTAssertEqual(inToolbar.count, 0, "The transport is in a toolbar")
        }

        @MainActor
        func testLandscapeChapterTitleSelectsExistingChaptersPane() throws {
            try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Needs a side-by-side player")
            guard #available(iOS 27.1, *) else { throw XCTSkip("The player has arrangements from iOS 27.1") }
            let initial = XCUIDevice.shared.orientation
            if initial.isPortrait || initial.isLandscape {
                addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = initial }
            }
            XCUIDevice.shared.orientation = .landscapeLeft
            let app = signIn(launchArguments: Self.launchArguments)
            open(.player, in: app)
            let queue = app.segmentedControls.buttons["Up Next"].firstMatch
            XCTAssertTrue(queue.waitForExistence(timeout: Self.fixtureTimeout), "No side-by-side details pane")
            queue.press()
            XCTAssertTrue(queue.isSelected)
            app.buttons["player.chapter"].firstMatch.press()
            XCTAssertTrue(app.segmentedControls.buttons["Chapters"].firstMatch.isSelected)
            XCTAssertFalse(app.buttons["player.sheet.done"].exists, "The chapter title opened a redundant sheet")
            let current = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Chapter ' AND selected == true"))
            XCTAssertTrue(current.firstMatch.exists, "The Chapters pane lost its current highlight")
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "chapter-title-details-pane"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    #endif

    @MainActor
    func testChapterTitleOpensChaptersWithAnAccessibleName() {
        #if os(iOS)
            let initial = XCUIDevice.shared.orientation
            if initial.isPortrait || initial.isLandscape {
                addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = initial }
            }
            XCUIDevice.shared.orientation = .portrait
        #endif
        let app = signIn()
        open(.player, in: app)
        let chapter = app.buttons["player.chapter"].firstMatch
        XCTAssertTrue(chapter.waitForEnabled(timeout: Self.fixtureTimeout))
        XCTAssertEqual(chapter.label, "Chapters")
        XCTAssertFalse((chapter.value as? String ?? "").isEmpty, "The chapter title isn't spoken")
        XCTAssertFalse(app.buttons["player.chapters"].exists, "The chapter title duplicates a toolbar button")
        let player = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        player.name = "chapter-title-entry"
        player.lifetime = .keepAlways
        add(player)
        #if os(iOS)
            XCTAssertGreaterThanOrEqual(chapter.frame.width, 44)
            XCTAssertGreaterThanOrEqual(chapter.frame.height, 44)
            chapter.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
                .withOffset(CGVector(dx: 5, dy: 5)).tap()
        #else
            chapter.press()
        #endif
        let done = app.buttons["player.sheet.done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: Self.fixtureTimeout), "The title didn't open the chapter sheet")
        let current = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Chapter ' AND selected == true"))
        XCTAssertTrue(current.firstMatch.exists, "The chapter list lost its current highlight")
        let chapters = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        chapters.name = "chapter-title-sheet"
        chapters.lifetime = .keepAlways
        add(chapters)
    }
}

import XCTest

/// The full player's bottom toolbar on an iPad in portrait (#705). The split arrangement shows the
/// details pane only side by side, in landscape; in portrait only the player shows, so the toolbar
/// must keep Chapters, Bookmarks and Up Next (#698). A unit test covers only the axis rule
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
        /// to portrait, the player's toolbar shows Chapters, Bookmarks and Up Next, each hittable.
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
                ("player.chapters", "Chapters"), ("player.bookmarks", "Bookmarks"), ("player.queue", "Up Next"),
            ] {
                let button = app.buttons[identifier].firstMatch
                XCTAssertTrue(
                    button.waitForExistence(timeout: Self.fixtureTimeout), "The portrait toolbar has no \(name) button")
                XCTAssertTrue(button.isHittable, "The portrait toolbar's \(name) button isn't hittable")
            }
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
    #endif
}

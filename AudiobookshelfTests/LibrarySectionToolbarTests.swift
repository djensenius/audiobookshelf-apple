import SwiftUI
import Testing

@testable import Audiobookshelf

/// Where the Library root shows its section menu (#722): wherever the sidebar's Browse section isn't on screen.
@MainActor
@Suite struct LibrarySectionToolbarTests {
    private func shown(
        compact: Bool = false, section: Bool = false, sections: Bool = true, placement: TabBarPlacement?
    ) -> Bool {
        LibrarySectionToolbar.isShown(
            isCompact: compact, showsSection: section, hasSections: sections, tabBarPlacement: placement)
    }

    @Test func compactWidthAlwaysHasIt() {
        #if os(iOS)
            for placement in [TabBarPlacement.bottomBar, .topBar, .sidebar] {
                #expect(shown(compact: true, placement: placement))
            }
        #endif
        #expect(shown(compact: true, placement: nil))
    }

    #if os(iOS)
        /// A regular-width tab bar with the sidebar closed, such as an iPad's, leaves the sections to the sidebar.
        @Test func regularWidthWithTheSidebarClosedHasIt() {
            #expect(shown(placement: .topBar))
            #expect(shown(placement: .bottomBar))
        }

        @Test func theSidebarPlacementListsTheSectionsItself() {
            #expect(!shown(placement: .sidebar))
        }
    #endif

    @Test func noPlacementListsTheSectionsItself() {
        // A Mac, with no tab bar placement to read.
        #expect(!shown(placement: nil))
    }

    /// A section chosen in compact width stays when the width becomes regular, so the menu returns to the grid.
    @Test func aShownSectionKeepsItInAnyWidth() {
        #if os(iOS)
            #expect(shown(section: true, placement: .sidebar))
        #endif
        #expect(shown(section: true, placement: nil))
    }

    @Test func noSectionsNoMenu() {
        #expect(!shown(compact: true, section: true, sections: false, placement: nil))
    }

    @Test func itKeepsTheLibraryControlsPriority() {
        #expect(LibrarySectionToolbar.visibilityPriority == .high)
    }
}

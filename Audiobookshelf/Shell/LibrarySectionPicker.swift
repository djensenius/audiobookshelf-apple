import ABSAppModel
import ABSUI
import SwiftUI

/// The Library root's section menu in its toolbar wherever the sidebar's Browse section isn't on
/// screen (ADR 0004): a compact tab bar, and a regular-width one with the sidebar closed (an iPad's
/// top tab bar, which leaves the sections to the sidebar, #722); and, in any width, while the root
/// shows a section, so it can return to the grid. It lists the grid, then ``Router/visibleSections``
/// in sidebar order, as legacy `BookshelfNavBar.vue` lists them. Choosing one sets
/// ``Router/librarySection``, which the Library root (``TabRoot``) shows. It's on the root only,
/// where the Library path is empty, so nothing else changes.
///
/// It has the Library screen's filter and sort's priority (`.high`, #85), not the bar's default below
/// it, so a crowded bar (a vertical one on an iPhone Duo's outer display) doesn't move the only way to
/// the sections into the overflow menu ahead of them (#722).
struct LibrarySectionToolbar: ToolbarContent {
    let router: Router
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.tabBarPlacement) private var tabBarPlacement

    var body: some ToolbarContent {
        if Self.isShown(
            isCompact: horizontalSizeClass == .compact, showsSection: router.librarySection != nil,
            hasSections: !router.visibleSections.isEmpty, tabBarPlacement: tabBarPlacement)
        {
            #if os(iOS)
                if #available(iOS 27.1, *) {
                    VerticalBarAwareItem(router: router)
                } else {
                    Self.item(router)
                }
            #else
                Self.item(router)
            #endif
        }
    }

    private static func item(_ router: Router) -> some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            LibrarySectionPicker(router: router)
        }
        .visibilityPriority(visibilityPriority)
    }

    #if os(iOS)
        /// From iOS 27.1, in a vertical bar the menu prefers the bar: raising its priority doesn't change a
        /// menu's default horizontal axis, so it would otherwise still overflow (as the sort menu would,
        /// ``LibraryToolbar``). Otherwise the usual item.
        @available(iOS 27.1, *)
        private struct VerticalBarAwareItem: ToolbarContent {
            let router: Router
            @Environment(\.toolbarVerticalEdge) private var verticalEdge

            var body: some ToolbarContent {
                if verticalEdge != nil {
                    LibrarySectionToolbar.item(router).axisBehavior(.verticalPreferred)
                } else {
                    LibrarySectionToolbar.item(router)
                }
            }
        }
    #endif

    /// The menu's toolbar priority: the Library screen's filter and sort's (`LibraryToolbar`).
    static let visibilityPriority = ToolbarItemVisibilityPriority.high

    /// Whether the Library root shows the menu. Never without a section to choose. Otherwise in compact width; while
    /// a section is shown, in any width (``Router/normalize(isCompact:)`` moves nothing back, so the menu returns to
    /// the grid); and where the tab bar isn't the sidebar, which lists the sections itself (regular width with the
    /// sidebar closed). That's iOS only: a Mac's sidebar is always on screen, and a `nil` placement, with no tab bar to read, counts as the sidebar.
    static func isShown(
        isCompact: Bool, showsSection: Bool, hasSections: Bool, tabBarPlacement: TabBarPlacement?
    ) -> Bool {
        guard hasSections else { return false }
        if isCompact || showsSection { return true }
        #if os(iOS)
            guard let tabBarPlacement else { return false }
            return tabBarPlacement != .sidebar
        #else
            // `TabBarPlacement.sidebar` is unavailable on macOS, whose sidebar is always on screen.
            return false
        #endif
    }
}

/// A menu of the Library root's sections, labelled with the one shown. SwiftUI doesn't give its
/// entries accessibility identifiers, so UI tests find them by symbol (``AppTab/systemImage``).
private struct LibrarySectionPicker: View {
    @Bindable var router: Router

    var body: some View {
        let current = router.librarySection ?? .library
        Menu {
            Picker(selection: $router.librarySection) {
                LibrarySectionLabel.label(.library).tag(AppTab?.none)
                ForEach(router.visibleSections, id: \.self) { section in
                    LibrarySectionLabel.label(section).tag(Optional(section))
                }
            } label: {
                Text(verbatim: L10n.string("HeaderBrowse"))
            }
            .pickerStyle(.inline)
        } label: {
            LibrarySectionLabel(section: current)
        }
        .accessibilityShowsLargeContentViewer {
            LibrarySectionLabel.label(current)
        }
        .accessibilityLabel(Text(verbatim: L10n.string("HeaderBrowse")))
        .accessibilityValue(Text(verbatim: L10n.string(current.titleKey)))
        // For UI tests.
        .accessibilityIdentifier("library.sectionPicker")
    }
}

/// The menu's label: the section's symbol and title. A bar shows a `Label` as its symbol alone
/// and drops the menu's accessibility value, so a horizontal bar gets a stack instead; a vertical
/// bar has room for the symbol only, and titles the entry itself in its overflow menu.
private struct LibrarySectionLabel: View {
    let section: AppTab

    var body: some View {
        #if os(iOS)
            if #available(iOS 27.1, *) {
                VerticalBarAware(section: section)
            } else {
                Self.titled(section)
            }
        #else
            Self.titled(section)
        #endif
    }

    /// The section's title and symbol, as its tab and sidebar row show them.
    static func label(_ section: AppTab) -> some View {
        Label {
            Text(verbatim: L10n.string(section.titleKey))
        } icon: {
            Image(systemName: section.systemImage)
        }
    }

    static func titled(_ section: AppTab) -> some View {
        HStack(spacing: 6) {
            Image(systemName: section.systemImage)
            Text(verbatim: L10n.string(section.titleKey))
        }
    }

    #if os(iOS)
        @available(iOS 27.1, *)
        private struct VerticalBarAware: View {
            let section: AppTab
            @Environment(\.toolbarVerticalEdge) private var verticalEdge

            var body: some View {
                if verticalEdge != nil {
                    LibrarySectionLabel.label(section)
                } else {
                    LibrarySectionLabel.titled(section)
                }
            }
        }
    #endif
}

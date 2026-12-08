#if DEBUG
    import ABSAppModel
    import SwiftUI

    /// Fixture-only controls for testing programmatic navigation through a mounted tab view.
    struct TabSelectionProbe: View {
        let router: Router
        let player: any PlayerSlotState
        @Environment(\.horizontalSizeClass) private var sizeClass
        @State private var compact = false
        @State private var mount = 0

        private var regularProbe: Bool {
            sizeClass == .regular && ProcessInfo.processInfo.arguments.contains("-ABSTabRegularProbe")
        }

        var body: some View {
            MainTabView(router: router, player: player)
                .id(mount)
                .environment(\.horizontalSizeClass, regularProbe ? (compact ? .compact : .regular) : sizeClass)
                .overlay(alignment: .bottom) {
                    VStack {
                        HStack {
                            Button("Home") { router.selectedTab = .home }
                                .accessibilityIdentifier("tabProbe.home")
                            Button("Search") { router.selectedTab = .search }
                                .accessibilityIdentifier("tabProbe.search")
                            Button("Restore") {
                                var snapshot = router.snapshot
                                snapshot.selectedTab = .search
                                snapshot.paths[.search] = [.item(id: "li_pride")]
                                router.restore(from: try? JSONEncoder().encode(snapshot))
                            }
                            .accessibilityIdentifier("tabProbe.restore")
                            Button("Search link") { router.open(DeepLink(.search(query: "pride"))) }
                                .accessibilityIdentifier("tabProbe.searchLink")
                            Button("Item link") { router.open(DeepLink(.item(id: "li_pride", episodeID: nil))) }
                                .accessibilityIdentifier("tabProbe.itemLink")
                        }
                        HStack {
                            Button("Remount") { mount += 1 }
                                .accessibilityIdentifier("tabProbe.remount")
                            Button("Series") { router.selectedTab = .series }
                                .accessibilityIdentifier("tabProbe.series")
                            Button("Compact") { compact = true }
                                .accessibilityIdentifier("tabProbe.compact")
                            Button("Normalize") {
                                router.selectedTab = .series
                                router.normalize(isCompact: true)
                            }
                            .accessibilityIdentifier("tabProbe.normalize")
                        }
                    }
                    .padding(4)
                    .background(.regularMaterial)
                    // Bottom-aligned to avoid the Duo's status area; the padding clears the home indicator.
                    // It covers the compact tab bar, so probe tests switch tabs with these controls.
                    .padding(.bottom, 36)
                }
        }
    }
#endif

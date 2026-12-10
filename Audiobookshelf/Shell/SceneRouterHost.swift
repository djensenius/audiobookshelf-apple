import ABSAppModel
import ABSUI
import SwiftUI

/// Hosts one window scene's navigation for one signed-in identity (ADR 0004). `RootView` gives it
/// `.id(identity)`, so a server or user switch builds a new host, a new router and a new
/// scene-storage entry; the key is the identity's ``SessionIdentity/snapshotKey``.
///
/// The scene's saved navigation is restored once, when the host appears: first the snapshot,
/// then the size class, then the link that launched the scene. The tabs show only after that, so
/// they never flash their defaults. The rules for when the scene may open a link or save are in
/// ``SceneNavigation``, which this view only wires to SwiftUI.
struct SceneRouterHost: View {
    let player: any PlayerSlotState
    /// A link waiting for a scene that can open it. The host takes it, opens it and clears it.
    @Binding var pendingLink: DeepLink?
    /// Hands a link back to the root, which holds it for the next account's host; used after a
    /// confirmed server switch (``ServerSwitchConfirmation``).
    let reopen: LinkReopener
    /// The continued Handoff activities the root received (``SceneLinks/handoffArrivals``). Each
    /// replaces the server switch asked about, even if it opens nothing.
    let handoffArrivals: UInt64

    @State private var navigation: SceneNavigation
    @State private var serverSwitchPrompt = ServerSwitchPrompt()
    /// The screens with a Refresh command, for View ▸ Refresh.
    @State private var refreshCommands = RefreshCommandRegistry()
    @SceneStorage private var snapshot: Data?
    /// The screen this window was opened for, by Open in New Window; cleared once it's applied.
    @Environment(\.windowRoute) private var windowRoute
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    init(
        identity: SessionIdentity, player: any PlayerSlotState, pendingLink: Binding<DeepLink?>,
        reopen: LinkReopener = LinkReopener(), handoffArrivals: UInt64 = 0
    ) {
        self.player = player
        _pendingLink = pendingLink
        self.reopen = reopen
        self.handoffArrivals = handoffArrivals
        _navigation = State(initialValue: SceneNavigation(identity: identity))
        _snapshot = SceneStorage(identity.snapshotKey)
    }

    var body: some View {
        Group {
            if navigation.isRestored {
                #if DEBUG
                    if FixtureServer.isEnabled && ProcessInfo.processInfo.arguments.contains("-ABSTabSelectionProbe") {
                        TabSelectionProbe(router: navigation.router, player: player)
                    } else {
                        MainTabView(router: navigation.router, player: player)
                    }
                #else
                    MainTabView(router: navigation.router, player: player)
                #endif
            } else {
                LoadingView()
            }
        }
        .modifier(
            ServerSwitchConfirmationModifier(router: navigation.router, reopen: reopen, prompt: $serverSwitchPrompt)
        )
        .focusedSceneValue(navigation.router)
        .playbackCommandAlert()
        .refreshCommands(refreshCommands, router: navigation.router)
        .onAppear(perform: restoreOnce)
        // Watched together, so an activity's arrival replaces the switch before a link that
        // reaches this host in the same update opens.
        .onChange(of: RootLinks(link: pendingLink, handoffArrivals: handoffArrivals)) { old, new in
            if new.handoffArrivals != old.handoffArrivals { serverSwitchPrompt.supersede(in: navigation.router) }
            openPendingLink()
        }
        // Written through as the navigation changes, so a quit or a crash loses at most the last
        // move. This runs after the restore has finished, so a link opened by it is saved too.
        .onChange(of: navigation.router.snapshot) { save() }
        // Also when the scene leaves the foreground, as a backup: `.inactive` counts, because
        // macOS may quit a scene without passing through `.background`.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { save() }
        }
    }

    private func restoreOnce() {
        let isCompact = horizontalSizeClass == .compact
        let window = windowRoute.wrappedValue
        if navigation.restoreOnce(from: snapshot, window: window, isCompact: isCompact, opening: pendingLink) {
            pendingLink = nil
            // From now on an ordinary window, restored from its own saved state.
            if window != nil { windowRoute.wrappedValue = nil }
        }
    }

    private func openPendingLink() {
        // Through the prompt: a newer link replaces the one the server switch dialog asks about.
        if let link = pendingLink, serverSwitchPrompt.open(link, with: navigation.open) { pendingLink = nil }
    }

    private func save() {
        if let data = navigation.snapshotToSave { snapshot = data }
    }
}

/// What the root hands ``SceneRouterHost``: the waiting link and the Handoff arrivals.
private struct RootLinks: Equatable {
    let link: DeepLink?
    let handoffArrivals: UInt64
}

#Preview {
    SceneRouterHost(
        identity: SessionIdentity(connectionID: UUID(), userID: "preview"),
        player: PlaceholderPlayerState(),
        pendingLink: .constant(nil)
    )
}

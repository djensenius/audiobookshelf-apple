import ABSAPI
import ABSAppModel
import ABSCore
import ABSData
import ABSDownloads
import ABSUI
import PDFKit
import SwiftUI

/// One item's ebook file to read, on one connection: what Read opens. Codable, so it can open the
/// macOS reader window (``ReaderWindow``).
struct ReaderPresentation: Codable, Hashable, Identifiable {
    let connectionID: UUID
    let itemID: String
    let title: String
    let file: EbookFile
    /// Genuine server library ID when opened from an item; `nil` for restored windows without it.
    var libraryID: String? = nil

    var id: String { [connectionID.uuidString, itemID, file.ino].joined(separator: "|") }
    var kind: ReaderKind { ReaderKind(file) }
    var request: EbookFileRequest { EbookFileRequest(connectionID: connectionID, itemID: itemID, file: file) }
}

extension EnvironmentValues {
    /// Builds an opened book's progress model with the account's `LocalProgressStore` and
    /// `ProgressSyncer`, for the current session's connection only (``ReaderProgressEnvironment``).
    /// `nil` between sessions: readers then open at the server's position and save nothing.
    @Entry var makeEbookProgress: EbookProgressFactory?
    /// Finds an ebook's downloaded copy (``EbookFileLoader/downloadedFileLookup(items:locations:)``);
    /// `nil` without the on-device store.
    @Entry var downloadedEbookFile: (@Sendable (EbookFileRequest) async -> URL?)?
    /// A trusted readiness event, separate from ordinary reader file/client/progress identity.
    @Entry var readerContentReadiness: ReaderContentReadiness?
    /// Source-owned derived-content binding; nil never disables ordinary/offline reading.
    @Entry var makeReaderContentSource: (@MainActor (EbookFileRequest, ReaderContentReadiness) -> ReaderContentSource?)?
    /// The generation-checked credentials ebook fetches use, shared with downloads
    /// (``AccountDownloadCredentials`` over `AccountManager.downloadAccess(for:read:)`); `nil`
    /// without an account manager, when the fetch uses the serving client.
    @Entry var ebookCredentials: (any DownloadCredentialProviding)?
}

/// Observes trusted session/account state in a View body, including for restored reader windows.
/// The factory uses the event's captured provenance; it never asks for permission on its behalf.
struct ReaderContentEnvironment: ViewModifier {
    let lifecycle: SessionLifecycle
    let accounts: AccountManager?

    func body(content: Content) -> some View {
        content
            .environment(\.readerContentReadiness, lifecycle.readerContentReadiness)
            .environment(
                \.makeReaderContentSource,
                { request, readiness in
                    accounts?.makeReaderContentSource(request: request, ready: readiness.session)
                })
    }
}

/// Where readers keep what they fetch and generate; the system may purge both.
enum ReaderCaches {
    static let ebooks = URL.cachesDirectory.appending(path: "Ebooks", directoryHint: .isDirectory)
    static let locations = EPUBLocationsCache(
        directory: URL.cachesDirectory.appending(path: "EPUBLocations", directoryHint: .isDirectory))
}

/// The reader for one ebook file (#101, ADR 0008, legacy `Reader.vue`): EPUB in the epub.js web
/// host, PDF in PDFKit, CBZ in the comic pager, and the unsupported state for other formats. A tap shows or hides the
/// chrome (close, title and the reader settings). Full screen on iPhone and iPad, a window on Mac.
///
/// It needs the scene's library store serving the presentation's connection, for the account's
/// client and known progress. The reader follows the store: signing out or switching accounts
/// drops the book (the "not signed in" state), and the account's client attaching again reopens
/// it. Progress is flushed when the reader disappears (however it closes), when the app moves to
/// the background, and when the account goes.
struct ReaderContainer: View {
    let presentation: ReaderPresentation
    let onClose: () -> Void
    @Environment(\.libraryStore) private var store
    @Environment(\.makeEbookProgress) private var makeEbookProgress
    @Environment(\.downloadedEbookFile) private var downloadedEbookFile
    @Environment(\.ebookCredentials) private var ebookCredentials
    @Environment(\.makeReaderContentSource) private var makeReaderContentSource
    @Environment(\.readerContentReadiness) private var readerContentReadiness
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: ReaderContainerModel?
    /// The account ``model`` was built for.
    @State private var modelSource: Source?
    @State private var isUnavailable = false
    @State private var serverURL: URL?
    /// Close intent survives any account/client-driven ordinary model replacement during dismissal.
    @State private var isClosing = false

    /// The book, the client of the account serving it, if the store is on its connection, and the
    /// session's progress factory: the store attaches an account before its session's playback
    /// starts, so a reader opened in between gets its progress model when the factory arrives.
    private struct Source: Hashable {
        let presentation: ReaderPresentation
        let client: ObjectIdentifier?
        let progress: ObjectIdentifier?
    }

    private var servingClient: APIClient? {
        guard let store, store.connectionKey?.connectionID == presentation.connectionID else { return nil }
        return store.client as? APIClient
    }

    private var source: Source {
        Source(
            presentation: presentation, client: servingClient.map(ObjectIdentifier.init),
            progress: makeEbookProgress.map(ObjectIdentifier.init))
    }

    var body: some View {
        // A container, not a `Group`, whose modifiers go to the children it shows: the load, the
        // flush and the release belong to the reader, not to the loading view giving way to it.
        ZStack {
            if let model {
                ReaderContent(
                    model: model, title: presentation.title, libraryID: presentation.libraryID,
                    serverURL: serverURL, close: close)
            } else if isUnavailable {
                ErrorStateView(title: L10n.string("MessageReaderUnavailable"), systemImage: "book")
                    .overlay(alignment: .topLeading) { ReaderCloseButton(action: close).padding() }
            } else {
                LoadingView()
            }
        }
        .task(id: source) {
            guard !isClosing else { return }
            let source = source
            if modelSource != source {
                if let model {
                    model.releaseFile()
                    Task { await model.flush() }
                }
                model = makeModel()
                modelSource = source
                serverURL = nil
            }
            isUnavailable = model == nil
            guard let model else { return }
            await model.load()
            // The account may have changed while it loaded; the next run replaces the model.
            guard !Task.isCancelled, self.source == source else { return }
            serverURL = try? await store?.makeServices()?.serverURL()
        }
        .onChange(of: readerContentReadiness, initial: true) { _, readiness in
            guard !isClosing, let model else { return }
            // Trusted state event, never a load/extraction completion. Only the derived binding
            // changes: the ordinary model, file pin, reader location and progress remain intact.
            model.bindDerivedContentSource(makeDerivedContentSource(for: readiness))
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background, let model { Task { await model.flush() } }
        }
        // However it closes: the close button, or on Mac the window's close button or Command-W.
        // The cache may then delete the file.
        .onDisappear {
            if let model {
                model.releaseFile()
                Task { await model.flush() }
            }
        }
        .modifier(ReaderKeepsScreenAwake())
    }

    private func makeModel() -> ReaderContainerModel? {
        guard let store, let client = servingClient else { return nil }
        let fetcher = APIEbookFileFetcher(
            connectionID: presentation.connectionID,
            credentials: ebookCredentials ?? AccountDownloadCredentials(client: { [client] _ in client }))
        let kind = presentation.kind
        let serverProgress = store.progress.progress(libraryItemID: presentation.itemID)
        let key = MediaKey(serverConnectionID: presentation.connectionID, libraryItemId: presentation.itemID)
        let loader = EbookFileLoader(
            directory: ReaderCaches.ebooks, fetcher: fetcher, downloadedFile: downloadedEbookFile ?? { _ in nil })
        let itemID = presentation.itemID
        // Restored with its window, the reader can start before the session's progress seed has
        // arrived: each load waits for it (offline, the cache as it is).
        return ReaderContainerModel(
            request: presentation.request, kind: kind, loader: loader,
            progress: ReaderContainerModel.opens(kind) ? makeEbookProgress?(key, kind, serverProgress) : nil,
            derivedContentSource: makeDerivedContentSource(for: readerContentReadiness)
        ) { [store] in
            await store.seededProgress(libraryItemID: itemID)
        }
    }

    private func makeDerivedContentSource(for readiness: ReaderContentReadiness?) -> ReaderContentSource? {
        guard !isClosing, let readiness else { return nil }
        return makeReaderContentSource?(presentation.request, readiness)
    }

    /// Progress is flushed and the file unpinned only when the reader actually disappears.
    private func close() {
        isClosing = true
        model?.closeDerivedContent()
        onClose()
    }
}

/// The loaded reader with its chrome.
struct ReaderContent: View {
    let model: ReaderContainerModel
    let title: String
    var libraryID: String? = nil
    let serverURL: URL?
    let close: () -> Void
    @Environment(AppSettings.self) private var settings: AppSettings?
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    #endif
    @State private var size = CGSize.zero
    /// The hinge's width while a Duo is spanned across it (``ReaderHingeReader``).
    @State private var hingeWidth: CGFloat?
    /// The height of the chrome over the top of the page, for the PDF thumbnails to keep clear of.
    @State private var chromeHeight: CGFloat = 0

    var body: some View {
        let readerSettings = settings?.readerSettings ?? ReaderSettings()
        let theme = ReaderTheme(readerSettings.theme, resolvedAppearance: colorScheme == .dark ? .dark : .light)
        let layout = spreadLayout(readerSettings.spread)
        ZStack(alignment: .top) {
            theme.chromeBackground.ignoresSafeArea()
            reader(settings: readerSettings, theme: theme, layout: layout)
                .onGeometryChange(for: CGSize.self) {
                    $0.size
                } action: {
                    size = $0
                }
                .modifier(ReaderHingeReader(hingeWidth: $hingeWidth))
            if model.isChromeVisible {
                ReaderChrome(model: model, title: title, close: close)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: {
                        chromeHeight = $0
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.default, value: model.isChromeVisible)
        .environment(\.readerChromeIsPinned, model.isChromePinned)
        #if os(iOS)
            // VoiceOver on iOS focuses the elements inside the page's web or PDF view, and whether it
            // offers their container's Show Controls action there isn't certain, so with it running
            // the chrome stays shown and its buttons reachable (#675).
            .onChange(of: voiceOverEnabled, initial: true) { _, enabled in model.isChromePinned = enabled }
        #endif
        // A replacement model (the account's client changed) gets fresh reader state: the EPUB
        // session, PDF view and their resume points belong to the model they were made for.
        .id(ObjectIdentifier(model))
        // Native text and controls follow the reader's theme, not the app's appearance; "match
        // system" was resolved from the appearance outside.
        .environment(\.colorScheme, theme.colorScheme)
        #if os(iOS)
            .statusBarHidden(!model.isChromeVisible)
        #endif
    }

    @ViewBuilder
    private func reader(settings: ReaderSettings, theme: ReaderTheme, layout: ReaderSpreadLayout) -> some View {
        switch model.display {
        case .loading:
            LoadingView()
        case .failed:
            ErrorStateView(title: L10n.string("MessageReaderLoadFailed"), systemImage: "book") {
                Task { await model.load() }
            }
        case .unsupported(let file):
            ReaderUnsupportedView(model: model, file: file, serverURL: serverURL)
        case .pdf(let url):
            PDFReaderHost(model: model, url: url, isSpread: layout.isTwoUp, theme: theme, topInset: chromeHeight)
        case .epub(let url):
            EPUBReaderView(
                model: model, fileURL: url,
                payload: ReaderSettingsPayload(
                    settings: settings, resolvedAppearance: colorScheme == .dark ? .dark : .light,
                    layout: layout),
                libraryID: libraryID, title: title)
        case .comic(let url):
            ComicReaderView(
                fileURL: url, startLocation: model.resumePoint.location, layout: layout,
                background: theme.chromeBackground,
                webURL: serverURL.map { ItemDetailModel.webURL(serverURL: $0, itemID: model.request.itemID) },
                preferencesKey: "\(model.request.connectionID.uuidString)|\(model.request.itemID)",
                showsControls: model.isChromeVisible, onTap: model.toggleChrome
            ) { location, progress in
                model.record(location, progress: progress)
            }
        }
    }

    private func spreadLayout(_ spread: ReaderSettings.Spread) -> ReaderSpreadLayout {
        #if os(iOS)
            ReaderSpreadPolicy.layout(
                setting: spread, platform: .iOS, sizeClass: horizontalSizeClass == .regular ? .regular : .compact,
                size: size, hingeWidth: hingeWidth)
        #else
            ReaderSpreadPolicy.layout(setting: spread, platform: .macOS, sizeClass: nil, size: size, hingeWidth: nil)
        #endif
    }
}

/// Measures the hinge the reader spans from iOS 27.1: its active `.division` reserved regions
/// (``ReaderHinge``). Before that and on macOS it measures nothing, so the reader never spreads
/// around a hinge.
private struct ReaderHingeReader: ViewModifier {
    @Binding var hingeWidth: CGFloat?

    func body(content: Content) -> some View {
        #if os(iOS)
            if #available(iOS 27.1, *) {
                content
                    .onGeometryChange(for: CGFloat?.self) { proxy in
                        ReaderHinge.width(
                            readerWidth: proxy.size.width,
                            divisions: proxy.reservedRegions(kind: .division).map { ($0.frame, $0.isActive) })
                    } action: {
                        hingeWidth = $0
                    }
            } else {
                content
            }
        #else
            content
        #endif
    }
}

/// Close, the title, and the reader settings, over the top of the page.
private struct ReaderChrome: View {
    let model: ReaderContainerModel
    let title: String
    let close: () -> Void

    var body: some View {
        HStack(spacing: ABSSpacing.medium) {
            ReaderCloseButton(action: close)
            Text(verbatim: title)
                .font(.headline)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .accessibilityAddTraits(.isHeader)
            ReaderSettingsMenu(kind: model.kind)
                .disabled(!ReaderContainerModel.opens(model.kind))
        }
        .padding(.horizontal, ABSSpacing.medium)
        .padding(.vertical, ABSSpacing.small)
        .frame(minHeight: 44)
        .background(.bar)
    }
}

private struct ReaderCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text(verbatim: L10n.string("ButtonItemDetailClose"))
            } icon: {
                Image(systemName: "xmark")
            }
            .labelStyle(.iconOnly)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
    }
}

/// A format the app doesn't open: CBR, MOBI and AZW3 in v1 (ADR 0008 §4 and §5). "Open In…" hands
/// the file to another app, fetching it first unless it's downloaded, and the web client reads it.
private struct ReaderUnsupportedView: View {
    let model: ReaderContainerModel
    let file: ReaderContainerModel.UnsupportedFile
    let serverURL: URL?

    var body: some View {
        ContentUnavailableView {
            Label {
                Text(verbatim: L10n.string("MessageReaderUnsupported", model.formatName))
            } icon: {
                Image(systemName: "book.closed").accessibilityHidden(true)
            }
        } description: {
            if file == .failed {
                Text(verbatim: L10n.string("MessageReaderLoadFailed"))
            }
        } actions: {
            switch file {
            case .ready(let url):
                ShareLink(item: url) {
                    Text(verbatim: L10n.string("ButtonOpenIn"))
                }
            case .loading:
                ProgressView().accessibilityLabel(Text(verbatim: L10n.string("MessageLoading")))
            case .notLoaded, .failed:
                Button {
                    Task { await model.loadUnsupportedFile() }
                } label: {
                    Text(verbatim: L10n.string("ButtonOpenIn"))
                }
            }
            if let serverURL {
                Link(destination: ItemDetailModel.webURL(serverURL: serverURL, itemID: model.request.itemID)) {
                    Text(verbatim: L10n.string("ButtonReadInBrowser"))
                        .onAccentForeground()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }
}

/// Opens the PDF from disk, then shows it at the resume page.
private struct PDFReaderHost: View {
    let model: ReaderContainerModel
    let url: URL
    let isSpread: Bool
    let theme: ReaderTheme
    /// The height of the reader's chrome over the top of the page.
    let topInset: CGFloat
    @State private var document: PDFDocument?
    @State private var failure: PDFDocumentLoadError?

    var body: some View {
        // A container, so the load belongs to the reader rather than its loading view.
        ZStack {
            if let document {
                let pageCount = document.pageCount
                PDFPageNavigator(
                    document: document, initialPage: model.resumePoint.location?.startPage(pageCount: pageCount) ?? 1,
                    isSpread: isSpread, background: PDFReaderBackground(theme),
                    showsControls: model.isChromeVisible, topInset: topInset, onTap: model.toggleChrome
                ) { page in
                    model.record(.page(page), progress: EbookLocation.progress(page: page, pageCount: pageCount))
                }
            } else if let failure {
                ErrorStateView(
                    title: L10n.string(failure == .locked ? "MessageReaderPDFLocked" : "MessageReaderLoadFailed"),
                    systemImage: failure == .locked ? "lock" : "book")
            } else {
                LoadingView()
            }
        }
        .task(id: url) {
            do throws(PDFDocumentLoadError) {
                document = try await PDFDocumentLoader.load(from: url)
            } catch {
                failure = error
            }
        }
    }
}

extension PDFReaderBackground {
    init(_ theme: ReaderTheme) {
        switch theme {
        case .light: self = .light
        case .dark: self = .dark
        case .black: self = .black
        case .sepia: self = .sepia
        }
    }
}

extension ReaderTheme {
    /// The appearance of native views over the page.
    var colorScheme: ColorScheme {
        switch self {
        case .light, .sepia: .light
        case .dark, .black: .dark
        }
    }

    /// The page colour behind the reader and its safe areas.
    var chromeBackground: Color {
        switch self {
        case .light: .white
        case .dark: Color(red: 35 / 255, green: 35 / 255, blue: 35 / 255)
        case .black: .black
        case .sepia: Color(red: 244 / 255, green: 236 / 255, blue: 216 / 255)
        }
    }
}

/// Opens the reader on one ebook (``ReaderPresenter``).
struct OpenReaderAction {
    let presentation: ReaderPresentation
    let open: @MainActor (ReaderPresentation) -> Void

    @MainActor func callAsFunction() { open(presentation) }
}

extension EnvironmentValues {
    /// Opens the reader on the item detail's ebook; `nil` without one.
    @Entry var openReader: OpenReaderAction?
}

/// Presents an item's ebook in ``ReaderContainer``: full screen on iPhone and iPad, its own window
/// on Mac (``ReaderWindow``). It provides ``EnvironmentValues/openReader`` while the item has an
/// ebook file and the library store has a connection.
struct ReaderPresenter: ViewModifier {
    var libraryID: String? = nil
    let itemID: String
    let title: String
    let file: EbookFile?
    @Environment(\.libraryStore) private var store
    #if os(macOS)
        @Environment(\.openWindow) private var openWindow
    #else
        @State private var presented: ReaderPresentation?
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
            content.environment(\.openReader, action { [openWindow] in openWindow(id: ReaderWindow.id, value: $0) })
        #else
            content
                .environment(\.openReader, action { [$presented] in $presented.wrappedValue = $0 })
                .fullScreenCover(item: $presented) { presentation in
                    ReaderContainer(presentation: presentation) { presented = nil }
                }
        #endif
    }

    private func action(_ open: @escaping @MainActor (ReaderPresentation) -> Void) -> OpenReaderAction? {
        guard let file, let key = store?.connectionKey else { return nil }
        return OpenReaderAction(
            presentation: ReaderPresentation(
                connectionID: key.connectionID, itemID: itemID, title: title, file: file, libraryID: libraryID),
            open: open)
    }
}

#if os(macOS)
    /// The macOS reader window: a reader for the presentation, if the app's library store is still
    /// on its connection.
    struct ReaderWindow: View {
        static let id = "reader"
        let presentation: ReaderPresentation?
        let store: LibraryStore?
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            if let presentation {
                ReaderContainer(presentation: presentation) { dismiss() }
                    .environment(\.libraryStore, store)
                    .navigationTitle(Text(verbatim: presentation.title))
                    .frame(minWidth: 480, minHeight: 600)
            }
        }
    }
#endif

import ABSCore
import Foundation
import Observation

/// The reader container's state for one ebook file (#101, ADR 0008): which reader opens it, the
/// file on disk, where it opens, and whether the chrome shows.
///
/// - **Formats.** EPUB, PDF and CBZ open, each in its own reader (``display``); CBR, MOBI and AZW3
///   aren't opened in v1 (ADR 0008 §4 and §5) and show the unsupported state. A `.cbz` that is
///   really a RAR archive is found by the comic reader, which shows the same state.
/// - **Open In.** The unsupported state can hand the file to another app. Loading it finds only
///   the item's download; anything else is fetched when asked for (``loadUnsupportedFile()``), so
///   a book the app can't show isn't downloaded unless it's wanted.
/// - **Progress.** With an ``EbookProgressModel``, the reader resumes from it and every page turn
///   goes through it (local first, then the debounced sync); ``flush()`` sends at once, for
///   closing and backgrounding. Without one (until the account's progress store and syncer are
///   wired, #184), the reader opens at the server's position as known and saves nothing.
/// - **Opening.** A reader reports where it opened; that report is the resume point, not a
///   turn, so opening a book doesn't mark its progress changed. A reader that renders the book
///   somewhere else on opening (epub.js reports the start of the page holding the saved CFI, or
///   the first page's CFI for an unread book) reports it through ``recordOpening(_:progress:)``.
@MainActor
@Observable
public final class ReaderContainerModel {
    public enum Content: Sendable, Equatable {
        case loading
        /// The file is on disk at the URL.
        case ready(URL)
        /// The app doesn't open this format (yet); the file for Open In.
        case unsupported(UnsupportedFile)
        /// The file couldn't be fetched.
        case failed
    }

    /// An unsupported format's file, for Open In.
    public enum UnsupportedFile: Sendable, Equatable {
        /// Not on disk yet: ``loadUnsupportedFile()`` gets it.
        case notLoaded
        case loading
        case ready(URL)
        /// The file couldn't be fetched; ``loadUnsupportedFile()`` again retries.
        case failed
    }

    /// What the container shows: ``content`` routed to the reader for ``kind`` once the file is
    /// on disk.
    public enum Display: Sendable, Equatable {
        case loading
        case failed
        case unsupported(UnsupportedFile)
        case epub(URL)
        case pdf(URL)
        case comic(URL)
    }

    public let request: EbookFileRequest
    public let kind: ReaderKind
    /// The current derived binding. Each request captures its own origin before suspending.
    /// Only a trusted readiness/book-open event may replace it, never an extraction completion.
    public private(set) var derivedContentSource: ReaderContentSource?

    /// Begins a NEW derived book/open intent without reloading or releasing the ordinary reader.
    /// The caller is the trusted readiness owner; old captured sources remain permanently retired.
    public func bindDerivedContentSource(_ source: ReaderContentSource?) {
        guard !isReleased, !isDerivedContentClosed else { return }
        guard source !== derivedContentSource else { return }
        derivedContentSource?.retire()
        derivedContentSource = source?.matches(request) == true ? source : nil
    }

    /// Synchronous Close intent: revoke derived work, but keep the file pinned during dismissal.
    /// Readiness changes cannot rearm this model before onDisappear releases its file.
    public func closeDerivedContent() {
        isDerivedContentClosed = true
        derivedContentSource?.retire()
    }

    public var pairingAuthority: EPUBPairingSessionAuthority? { derivedContentSource?.pairingAuthority }

    /// Admission/retrieval only: the caller must independently establish safe rendered content.
    /// Retain the request's original source before asynchronous work and pass it back unchanged.
    public func admitProvisionalText(_ text: String, from origin: ReaderContentSource) -> ReaderProvisionalText? {
        guard admitsDerivedContent(from: origin) else { return nil }
        return origin.admitProvisionalText(text)
    }

    /// Metadata admission only, not a reusable permission. Never reacquires a replacement source.
    public func admitsDerivedContent(from origin: ReaderContentSource) -> Bool {
        guard !isReleased, !isDerivedContentClosed, case .ready = content,
            origin === derivedContentSource
        else { return false }
        return origin.isCurrent
    }
    public private(set) var content = Content.loading
    /// Where the reader opens, once loaded.
    public private(set) var resumePoint = EbookResumePoint.beginning
    /// The latest location reported, or the resume point's.
    public private(set) var location: EbookLocation?
    /// `0...1` with ``location``.
    public private(set) var progress: Double?
    public private(set) var isChromeVisible = true

    @ObservationIgnored private let loader: EbookFileLoader
    /// The loaded file, pinned in the cache until ``releaseFile()``.
    @ObservationIgnored private var loadedFile: URL?
    /// The reader has closed: a load finishing later releases its file at once.
    @ObservationIgnored private var isReleased = false
    @ObservationIgnored private var isDerivedContentClosed = false
    @ObservationIgnored private let progressModel: EbookProgressModel?
    /// Resolves the progress known for the item when the book loads.
    @ObservationIgnored private let serverProgress: @MainActor () async -> MediaProgress?
    /// Whether a location other than where the reader opened was reported.
    @ObservationIgnored private var turned = false
    /// Where the reader rendered the book on opening, if it said (``recordOpening(_:progress:)``).
    @ObservationIgnored private var openedAt: EbookLocation?

    /// - Parameters:
    ///   - progress: The book's progress model; `nil` opens at `serverProgress` and saves nothing.
    ///   - serverProgress: The progress known for the item, used without `progress`.
    public convenience init(
        request: EbookFileRequest, kind: ReaderKind, loader: EbookFileLoader, progress: EbookProgressModel?,
        serverProgress: MediaProgress?, derivedContentSource: ReaderContentSource? = nil
    ) {
        self.init(
            request: request, kind: kind, loader: loader, progress: progress,
            derivedContentSource: derivedContentSource
        ) { serverProgress }
    }

    /// - Parameters:
    ///   - progress: The book's progress model; `nil` opens at `serverProgress` and saves nothing.
    ///   - serverProgress: Resolves the progress known for the item, awaited by each ``load()``
    ///     before the book shows (alongside the fetch): the app waits for the session's progress
    ///     seed, so a reader restored before the seed arrived opens at the server's location
    ///     (``LibraryStore/seededProgress(libraryItemID:timeout:)``). With `progress`, it's the
    ///     model's fallback when the server can't be reached and there's no local row.
    public init(
        request: EbookFileRequest, kind: ReaderKind, loader: EbookFileLoader, progress: EbookProgressModel?,
        derivedContentSource: ReaderContentSource? = nil,
        serverProgress: @escaping @MainActor () async -> MediaProgress?
    ) {
        self.request = request
        self.derivedContentSource = derivedContentSource?.matches(request) == true ? derivedContentSource : nil
        self.kind = kind
        self.loader = loader
        self.progressModel = progress
        self.serverProgress = serverProgress
    }

    /// Whether the container has a reader for `kind`: EPUB, PDF and comics (CBZ).
    public static func opens(_ kind: ReaderKind) -> Bool {
        switch kind {
        case .epub, .pdf, .comic: true
        case .unsupported: false
        }
    }

    public var display: Display {
        switch content {
        case .loading: .loading
        case .failed: .failed
        case .unsupported(let file): .unsupported(file)
        case .ready(let url):
            switch kind {
            case .epub: .epub(url)
            case .pdf: .pdf(url)
            case .comic: .comic(url)
            case .unsupported: .unsupported(.ready(url))
            }
        }
    }

    /// The format's name for the unsupported state, such as `CBR` or `MOBI`.
    public var formatName: String {
        switch kind {
        case .epub: "EPUB"
        case .pdf: "PDF"
        case .comic: "CBZ"
        case .unsupported(let format):
            (format.rawValue.isEmpty ? request.fileExtension : format.rawValue).uppercased()
        }
    }

    /// Whether page turns are saved: there's a progress model.
    public var savesProgress: Bool { progressModel != nil }

    /// Fetches the file (or finds it on disk) and the resume point together. Again after a failure
    /// retries. An unsupported format only looks for the item's download (``UnsupportedFile``).
    public func load() async {
        guard Self.opens(kind) else {
            if case .unsupported(.ready) = content { return }
            let downloaded = await loader.downloadedCopy(request)
            content = .unsupported(downloaded.map { .ready($0) } ?? .notLoaded)
            return
        }
        content = .loading
        let (loader, request) = (loader, request)
        let file = Task { try await loader.load(request) }
        let point = await resume()
        do {
            let url = try await withTaskCancellationHandler {
                try await file.value.url
            } onCancel: {
                file.cancel()
            }
            keep(url)
            resumePoint = point
            if !turned {
                location = point.location
                progress = point.progress
            }
            content = .ready(url)
        } catch {
            guard !(error is CancellationError), !Task.isCancelled else { return }
            content = .failed
        }
    }

    /// Gets an unsupported format's file onto disk for Open In: the download, a cached copy, or the
    /// server's bytes, kept like a reader's file until ``releaseFile()``.
    public func loadUnsupportedFile() async {
        guard case .unsupported(let file) = content, file == .notLoaded || file == .failed else { return }
        content = .unsupported(.loading)
        do {
            let url = try await loader.load(request).url
            keep(url)
            content = .unsupported(.ready(url))
        } catch {
            content = .unsupported(error is CancellationError || Task.isCancelled ? .notLoaded : .failed)
        }
    }

    /// Pins `url` as the loaded file in place of the last, or releases it at once once the reader
    /// has closed.
    private func keep(_ url: URL) {
        if let loadedFile { loader.release(loadedFile) }
        loadedFile = isReleased ? nil : url
        if isReleased { loader.release(url) }
    }

    private func resume() async -> EbookResumePoint {
        let server = await serverProgress()
        if let progressModel {
            if let server { progressModel.know(server) }
            return await progressModel.resume()
        }
        return EbookResumePoint.resolve(kind: kind, local: nil, server: server)
    }

    /// Where the reader rendered the book on opening, before any turn: shown, but not saved, and
    /// not a turn when reported again. Ignored once the reader has turned.
    public func recordOpening(_ location: EbookLocation, progress: Double?) {
        guard !turned, location.isValid(for: kind) else { return }
        openedAt = location
        self.location = location
        self.progress = EbookResumePoint.normalized(progress)
    }

    /// A location the reader reports. One that isn't valid for the format is ignored; the resume
    /// point or the opening location before any other location is where the reader opened, not a
    /// turn.
    public func record(_ location: EbookLocation, progress: Double?) {
        guard location.isValid(for: kind) else { return }
        if !turned, location == resumePoint.location || location == openedAt {
            // EPUB locations can refine the opening percentage without a turn/edit. Other
            // formats keep their existing repeated-opening behavior.
            if case .epub = kind {
                self.location = location
                self.progress = EbookResumePoint.normalized(progress)
            }
            return
        }
        turned = true
        self.location = location
        self.progress = EbookResumePoint.normalized(progress)
        progressModel?.record(location, progress: progress)
    }

    /// Keeps the chrome shown, so its Close, contents and settings stay reachable: set while
    /// VoiceOver runs on iOS, where it can't be relied on to offer the page's Show Controls
    /// action. Pinning shows the chrome; page taps leave it shown while pinned.
    public var isChromePinned = false {
        didSet {
            if isChromePinned { isChromeVisible = true }
        }
    }

    public func toggleChrome() {
        guard !isChromePinned else { return }
        isChromeVisible.toggle()
    }

    /// Lets the cache delete the loaded file: call when the reader closes or is replaced.
    public func releaseFile() {
        closeDerivedContent()
        isReleased = true
        if let loadedFile { loader.release(loadedFile) }
        loadedFile = nil
    }

    /// Sends unsent progress now: call when the reader closes and when the app moves to the
    /// background.
    public func flush() async {
        await progressModel?.flush()
    }
}

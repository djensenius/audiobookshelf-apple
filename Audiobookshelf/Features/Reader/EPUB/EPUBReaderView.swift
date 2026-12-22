import ABSAppModel
import ABSCore
import ABSUI
import OSLog
import SwiftUI

/// An EPUB in the epub.js web host (ADR 0008 §1): opens the book at the resume CFI with its cached
/// locations and the reader settings, records each `relocated` page, and turns pages on taps at
/// the sides (a tap in the middle shows or hides the chrome) and with the arrow keys, which follow
/// the book's page direction, not the app's language. With the chrome, a bar at the bottom opens
/// the book's table of contents (``EPUBContentsSheet``).
struct EPUBReaderView: View {
    let model: ReaderContainerModel
    let fileURL: URL
    let payload: ReaderSettingsPayload
    var libraryID: String? = nil
    var title: String = ""
    @Environment(SessionTranscriptModel.self) private var transcription: SessionTranscriptModel?
    @State private var session: EPUBReaderSession?

    var body: some View {
        Group {
            if let session, session.failed {
                ErrorStateView(title: L10n.string("MessageReaderLoadFailed"), systemImage: "book")
            } else if let session {
                EPUBWebView(controller: session.controller)
                    .ignoresSafeArea()
                    // A container of the page's elements, so the actions below are kept: on the web
                    // view alone SwiftUI drops them on Mac (the tests check there). On iOS, VoiceOver
                    // focuses the elements inside, and VoiceOver running pins the chrome instead.
                    .accessibilityElement(children: .contain)
                    // For VoiceOver and Switch Control; the hidden buttons below are the keyboard's.
                    .accessibilityAction(named: Text(verbatim: L10n.string("ButtonReaderPreviousPage"))) {
                        session.turn(.prev)
                    }
                    .accessibilityAction(named: Text(verbatim: L10n.string("ButtonReaderNextPage"))) {
                        session.turn(.next)
                    }
                    .readerChromeAccessibilityAction(
                        isChromeVisible: model.isChromeVisible, toggle: model.toggleChrome
                    )
                    .background {
                        // Hidden buttons, so the arrow keys turn pages wherever focus is. Not mirrored
                        // in right-to-left languages: the handler maps the physical key by the book's
                        // direction.
                        Group {
                            Button {
                                session.turn(toward: .left)
                            } label: {
                                EmptyView()
                            }
                            .keyboardShortcut(.leftArrow, modifiers: [], localization: .withoutMirroring)
                            Button {
                                session.turn(toward: .right)
                            } label: {
                                EmptyView()
                            }
                            .keyboardShortcut(.rightArrow, modifiers: [], localization: .withoutMirroring)
                        }
                        .opacity(0)
                        .accessibilityHidden(true)
                    }
                    .overlay(alignment: .bottom) {
                        if model.isChromeVisible {
                            EPUBContentsBar(session: session)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .animation(.default, value: model.isChromeVisible)
                    .onChange(of: model.derivedContentSource.map(ObjectIdentifier.init)) { _, _ in
                        session.cancelPreparation()
                    }
                    .sheet(item: Bindable(session).sheet) { sheet in
                        if case .contents = sheet {
                            EPUBContentsSheet(
                                contents: session.contents.contents, currentEntryID: session.contents.currentEntryID,
                                onSelect: session.show)
                        } else if case .preparation(let intent) = sheet {
                            VStack(alignment: .leading, spacing: ABSSpacing.medium) {
                                Text(verbatim: L10n.string(session.preparationDisplayStatus.messageKey))
                                if session.preparedSectionText != nil {
                                    ScrollView {
                                        LazyVStack(alignment: .leading, spacing: ABSSpacing.medium) {
                                            let matchedCues = session.currentMatchedCues
                                            if !matchedCues.isEmpty {
                                                HStack {
                                                    Text(verbatim: L10n.string("HeaderReaderLinkedPassages")).font(
                                                        .headline)
                                                    Spacer()
                                                    Button(L10n.string("ButtonReaderRevokeCurrentPair")) {
                                                        session.revokeCurrentPair()
                                                    }
                                                    .disabled(session.isNavigatingAlignedCue)
                                                }
                                                Text(verbatim: L10n.string("MessageReaderLinkedCoarseNavigation"))
                                                    .font(.caption).foregroundStyle(.secondary)
                                                if let feedback = session.matchedSeekFeedback {
                                                    Text(verbatim: L10n.string(feedback.messageKey))
                                                        .font(.callout).foregroundStyle(.secondary)
                                                }
                                                let isBusyAction =
                                                    session.isNavigatingAlignedCue || session.isSeekingMatchedPassage
                                                ForEach(matchedCues) { cue in
                                                    VStack(alignment: .leading, spacing: ABSSpacing.small) {
                                                        Button {
                                                            Task { await session.navigateToAlignedCue(cue.cueIndex) }
                                                        } label: {
                                                            VStack(alignment: .leading, spacing: ABSSpacing.xSmall) {
                                                                Text(verbatim: cue.text)
                                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                                Text(
                                                                    verbatim: L10n.string(
                                                                        "ButtonReaderJumpToMatchedPassage")
                                                                )
                                                                .font(.caption).foregroundStyle(.secondary)
                                                            }
                                                        }
                                                        .buttonStyle(.plain)
                                                        .disabled(isBusyAction)
                                                        if session.preparedSectionText != nil {
                                                            Text(verbatim: L10n.string("LabelReaderMatchedEPUBQuote"))
                                                                .font(.caption2).foregroundStyle(.secondary)
                                                            Text(verbatim: cue.passageQuote)
                                                                .font(.callout)
                                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                            Button(L10n.string("ButtonReaderListenFromMatchedPassage"))
                                                            {
                                                                Task {
                                                                    await session.seekAudioToMatchedPassage(
                                                                        cue.cueIndex)
                                                                }
                                                            }
                                                            .buttonStyle(.bordered)
                                                            .disabled(isBusyAction)
                                                        }
                                                    }
                                                    .padding(ABSSpacing.small)
                                                    .background(
                                                        ABSColor.secondarySurface,
                                                        in: .rect(cornerRadius: ABSRadius.small))
                                                }
                                            } else if let candidate = session.pairCandidate {
                                                if let refusal = session.alignmentRefusal {
                                                    Text(verbatim: L10n.string(refusal.messageKey))
                                                        .font(.callout).foregroundStyle(.secondary)
                                                }
                                                Text(
                                                    verbatim: L10n.string(
                                                        "MessageReaderPairConfirmation",
                                                        candidate.ebookTitle, candidate.audioTitle)
                                                )
                                                .font(.callout).foregroundStyle(.secondary)
                                                Button(L10n.string("ButtonReaderConfirmCurrentPair")) {
                                                    session.confirmCurrentPair(expectedPair: candidate.pair)
                                                }
                                                .buttonStyle(.borderedProminent)
                                            } else if session.hasUnpairableSessionTranscript {
                                                Text(verbatim: L10n.string("MessageReaderLinkedMissingIdentity"))
                                                    .font(.callout).foregroundStyle(.secondary)
                                            }
                                            ForEach(
                                                Array(session.preparedSectionParagraphs.enumerated()), id: \.offset
                                            ) { _, text in
                                                Text(verbatim: text)
                                            }
                                        }
                                    }
                                }
                                Button(L10n.string("ButtonDone")) { session.isPreparationPresented = false }
                            }
                            .padding()
                            .frame(minWidth: 280, minHeight: 200)
                            .onDisappear { session.dismissPreparation(intent: intent) }
                        }
                    }
            } else {
                // Shown until the session exists: an empty `Group` has no child to run `onAppear`.
                LoadingView()
            }
        }
        .onAppear {
            if session?.isClosed ?? true {
                session = EPUBReaderSession(
                    model: model, fileURL: fileURL, payload: payload,
                    transcription: transcription, libraryID: libraryID, bookTitle: title)
            }
        }
        // Dismissed, or replaced on an account switch (`ReaderContent`'s identity): as the
        // container releases the file, the page is closed, so nothing it was doing keeps it alive.
        .onDisappear { session?.close() }
        .onChange(of: payload) { _, payload in session?.apply(payload) }
    }
}

/// The bottom of the reader's chrome: the table of contents button.
private struct EPUBContentsBar: View {
    let session: EPUBReaderSession
    @State private var confirmsPreparation = false

    var body: some View {
        HStack {
            Button {
                session.showContents()
            } label: {
                Label {
                    Text(verbatim: L10n.string("HeaderTableOfContents"))
                } icon: {
                    Image(systemName: "list.bullet")
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            Spacer()
            Button {
                confirmsPreparation = true
            } label: {
                Label(L10n.string("ButtonReaderPrepareSection"), systemImage: "text.viewfinder")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.plain)
            .disabled(session.isPreparing || session.sheet != nil)
            .confirmationDialog(
                L10n.string("ButtonReaderPrepareSection"), isPresented: $confirmsPreparation,
                titleVisibility: .visible
            ) {
                Button(L10n.string("ButtonReaderPrepareSection")) { session.prepareSection() }
            } message: {
                Text(verbatim: L10n.string("MessageReaderPreparationConsent"))
            }
        }
        .padding(.horizontal, ABSSpacing.medium)
        .background(.bar)
    }
}

/// One opened EPUB: the web view's controller and what the page's events change. The page's event
/// closure holds the session weakly, so the controller doesn't keep it alive.
@MainActor @Observable
final class EPUBReaderSession {
    private(set) var failed = false
    private(set) var isPreparing = false
    enum Sheet: Identifiable {
        case contents, preparation(Int)
        nonisolated var id: Int { if case .preparation(let intent) = self { return intent }; return -1 }
    }
    enum MatchedPassageSeekFeedback: Equatable {
        case busy, exhausted, stale, unavailable

        var messageKey: String {
            switch self {
            case .busy: "MessageReaderMatchedSeekBusy"
            case .exhausted: "MessageReaderMatchedSeekExhausted"
            case .stale: "MessageReaderLinkedUnavailable"
            case .unavailable: "MessageReaderMatchedSeekUnavailable"
            }
        }
    }
    var sheet: Sheet? {
        didSet {
            if case .preparation(let previous) = oldValue, sheet?.id != previous {
                closePendingSeekIntent()
            }
            contents.isPresented = sheet?.id == -1
        }
    }
    var isPreparationPresented: Bool {
        get { if case .preparation = sheet { return true }; return false }
        set {
            if newValue { sheet = .preparation(preparationIntent) } else if isPreparationPresented { sheet = nil }
        }
    }
    func showContents() { cancelPreparation(); sheet = .contents }
    func dismissPreparation(intent: Int) {
        if intent == preparationIntent {
            closePendingSeekIntent()
            cancelPreparation()
        }
    }
    private struct PendingMatchedPassageSeekIntent {
        let nonce: UUID
        let cueIndex, preparationIntent: Int
        let receipt: EPUBSectionAlignmentMap.PreparedReceipt
        let segmentCFI: String
        let bookEpoch: UInt64
    }
    @ObservationIgnored private var preparationTask: Task<Void, Never>?
    @ObservationIgnored private var preparationIntent = 0
    @ObservationIgnored private var preparedText: ReaderProvisionalText?
    @ObservationIgnored private var preparationCFI: String?
    @ObservationIgnored private var preparedParagraphs: [String] = []
    @ObservationIgnored private(set) var preparedSegments: [EPUBSectionAlignmentMap.PreparedSegment] = []
    @ObservationIgnored private(set) var preparedReceipt: EPUBSectionAlignmentMap.PreparedReceipt?
    @ObservationIgnored private let transcription: SessionTranscriptModel?
    @ObservationIgnored private let libraryID: String?
    @ObservationIgnored private let bookTitle: String
    @ObservationIgnored private var pendingSeekIntent: PendingMatchedPassageSeekIntent?
    /// Internal read-only diagnostic for asserting immediate closure before receipt teardown.
    var hasPendingSeekIntent: Bool { pendingSeekIntent != nil }
    private(set) var alignmentMap: EPUBSectionAlignmentMap?
    private(set) var alignmentRefusal: EPUBSectionAlignmentMap.Refusal?
    private(set) var matchedSeekFeedback: MatchedPassageSeekFeedback?
    private(set) var isNavigatingAlignedCue = false
    private(set) var isSeekingMatchedPassage = false
    private(set) var bookEpoch: UInt64
    private(set) var isBookEpochExhausted = false

    private func closePendingSeekIntent() { pendingSeekIntent = nil }

    private func advanceBookEpoch() {
        closePendingSeekIntent()
        if bookEpoch == .max { isBookEpochExhausted = true } else { bookEpoch += 1 }
    }

    var preparedSectionParagraphs: [String] {
        preparedSectionText == nil ? [] : preparedParagraphs
    }
    private(set) var preparationStatus = EPUBPreparedSection.Status.unavailable

    var preparationDisplayStatus: EPUBPreparedSection.Status {
        if preparationStatus == .prepared, preparedSectionText == nil { return .sourceDenied }
        return preparationStatus
    }

    var isReadyForPreparation: Bool { isOpen && !isClosed }
    @ObservationIgnored private var preparationOrigin: ReaderContentSource?

    var preparedSectionText: String? {
        guard let origin = preparationOrigin, model.admitsDerivedContent(from: origin) else { return nil }
        return preparedText?.text
    }

    let controller: EPUBReaderController
    /// The table of contents sheet.
    let contents = EPUBContentsModel()
    @ObservationIgnored private let model: ReaderContainerModel
    @ObservationIgnored private var payload: ReaderSettingsPayload
    @ObservationIgnored private var isOpen = false
    @ObservationIgnored private var isOpening = false
    @ObservationIgnored private var commandLedger = EPUBCommandLedger()
    /// Transient seam only: unknown renderer relocation clears it. Explicit aligned navigation
    /// revalidates the live frame and all captured origins synchronously before recording here.
    private(set) var commandResult: EPUBVerifiedCommandResult?
    /// A contents entry chosen before the book opened, shown once it has.
    @ObservationIgnored private(set) var pendingDestination: EPUBBridgeCommand?
    /// Whether the next `relocated` is where the book rendered on opening rather than a turn.
    @ObservationIgnored private var awaitsOpeningLocation = true
    /// Whether the book's pages run right to left, from its last `relocated`.
    @ObservationIgnored private(set) var isRightToLeft = false
    @ObservationIgnored private let locationsKey: EPUBLocationsKey
    private static let bookURL = URL(string: "\(EPUBSchemeHandler.scheme)://book/book.epub")!
    private static let log = Logger(subsystem: "org.davidjensenius.Audiobookshelf", category: "EPUBReader")

    /// `initialBookEpoch` is an internal test seam for verifying monotonic `.max` exhaustion fails
    /// closed; it is read-only after init and cannot grant or bypass seek authority.
    init(
        model: ReaderContainerModel, fileURL: URL, payload: ReaderSettingsPayload,
        transcription: SessionTranscriptModel? = nil, libraryID: String? = nil, bookTitle: String = "",
        initialBookEpoch: UInt64 = 0
    ) {
        self.model = model
        self.payload = payload
        self.transcription = transcription
        self.libraryID = libraryID
        self.bookTitle = bookTitle
        self.bookEpoch = initialBookEpoch
        let request = model.request
        // With the file's version, so a file edited in place (same ino) gets new locations, as it
        // gets a new cached copy.
        locationsKey = EPUBLocationsKey(
            connectionID: request.connectionID, itemID: request.itemID,
            ebookFileIno: "\(request.fileIno ?? "")\u{0}\(request.version)")
        controller = EPUBReaderController { _ in try await Self.read(fileURL) }
        controller.onEvent = { [weak self] data in self?.handle(data) }
    }

    var isClosed: Bool { controller.isClosed }

    /// Ends the page (``EPUBReaderController/close()``); a closed session sends nothing more.
    func close() {
        advanceBookEpoch()
        cancelPreparation()
        sheet = nil
        isOpen = false
        commandLedger.invalidate()
        commandResult = nil
        controller.close()
    }

    func turn(_ command: EPUBBridgeCommand, userInitiated: Bool = true) {
        closePendingSeekIntent()
        guard isOpen else { return }
        cancelPreparation(showStatus: isPreparing)
        send(command, purpose: .userNavigation, userInitiated: userInitiated)
    }

    /// Turns toward the screen's left or right edge, in the book's page direction.
    func turn(toward edge: ComicReaderLayout.Arrow) {
        turn(EPUBBridgeCommand.pageTurn(toward: edge, rightToLeft: isRightToLeft))
    }

    /// Shows a table of contents entry, closing the sheet. Chosen before the book has opened
    /// (the page can list its contents first), it's shown once the book has.
    func show(_ entry: EPUBContentsEntry) {
        closePendingSeekIntent()
        cancelPreparation(showStatus: isPreparing)
        let command = contents.select(entry)
        if case .contents = sheet { sheet = nil }
        guard isOpen else {
            pendingDestination = command
            return
        }
        send(command, purpose: .bookNavigation)
    }

    func apply(_ payload: ReaderSettingsPayload) {
        closePendingSeekIntent()
        cancelPreparation(showStatus: isPreparing)
        self.payload = payload
        guard isOpen, let settings = try? EPUBSettingsJSON(encoding: payload) else { return }
        send(.applySettings(settings), purpose: .settings)
    }

    /// Called only by the explicit, explained consent action. Capture original source + CFI ONCE.
    func prepareSection() {
        guard !isPreparing, sheet == nil else { return }
        cancelPreparation()
        guard isReadyForPreparation, case .cfi(let cfi) = model.location else {
            preparationStatus = .unavailable
            isPreparationPresented = true
            return
        }
        guard let origin = model.derivedContentSource, model.admitsDerivedContent(from: origin) else {
            preparationStatus = .sourceDenied
            isPreparationPresented = true
            return
        }
        let intent = preparationIntent
        preparationOrigin = origin
        preparationCFI = cfi
        isPreparing = true
        preparationTask = Task { [weak self] in
            guard let self else { return }
            let result: EPUBPreparedSection
            do {
                result = try await controller.prepareSection(at: cfi)
            } catch {
                guard preparationIntent == intent, !isClosed else { return }
                isPreparing = false
                preparationTask = nil
                if error is CancellationError {
                    preparationStatus = .cancelled
                } else if error as? EPUBReaderController.CommandError == .inspectionInProgress {
                    preparationStatus = .busy
                } else {
                    preparationStatus = .unavailable
                }
                isPreparationPresented = true
                return
            }
            guard !Task.isCancelled, preparationIntent == intent, !isClosed else { return }
            isPreparing = false
            preparationTask = nil
            // The ORIGINAL origin is retained across the await; never mint newer permission here.
            guard model.admitsDerivedContent(from: origin) else {
                controller.invalidatePreparedSection()
                preparationStatus = .sourceDenied
                isPreparationPresented = true
                return
            }
            preparationStatus = result.status
            if let text = result.validatedText, let segments = result.segments,
                let requestID = result.requestID, let rendererEpoch = result.rendererEpoch,
                let openGeneration = result.openGeneration
            {
                guard let admitted = model.admitProvisionalText(text, from: origin) else {
                    controller.invalidatePreparedSection()
                    preparationStatus = .sourceDenied
                    isPreparationPresented = true
                    return
                }
                preparedText = admitted
                preparedParagraphs = result.paragraphs
                preparedSegments = segments.map {
                    EPUBSectionAlignmentMap.PreparedSegment(
                        text: $0.text, start: $0.start, end: $0.end, cfi: $0.cfi, paragraph: $0.paragraph)
                }
                preparedReceipt = EPUBSectionAlignmentMap.PreparedReceipt(
                    requestID: requestID, rendererEpoch: rendererEpoch,
                    openGeneration: openGeneration, locationCFI: cfi)
            }
            isPreparationPresented = true
        }
    }

    var pairCandidate: EPUBSectionAlignmentMap.PairCandidate? {
        guard preparationStatus == .prepared, preparedSectionText != nil, preparedReceipt != nil,
            !preparedSegments.isEmpty, let origin = preparationOrigin, let transcription,
            let capture = transcription.captureCurrentSlot()
        else { return nil }
        return EPUBSectionAlignmentMap.pairCandidate(
            origin: origin, readerModel: model, ebookLibraryID: libraryID,
            ebookTitle: bookTitle, transcriptModel: transcription, capture: capture)
    }

    var hasUnpairableSessionTranscript: Bool {
        guard preparationStatus == .prepared, preparedSectionText != nil, preparedReceipt != nil,
            !preparedSegments.isEmpty, let capture = transcription?.captureCurrentSlot(),
            capture.key.episodeId == nil, capture.key.serverConnectionID == model.request.connectionID
        else { return false }
        return pairCandidate == nil && currentMatchedCues.isEmpty
    }

    var currentMatchedCues: [EPUBSectionAlignmentMap.MatchedCue] {
        guard preparedSectionText != nil else { return [] }
        return alignmentMap?.matchedCues(
            transcriptModel: transcription, readerModel: model, currentReceipt: preparedReceipt) ?? []
    }

    private func clearAlignmentMap() {
        closePendingSeekIntent()
        alignmentMap?.withdraw()
        alignmentMap = nil
        alignmentRefusal = nil
        matchedSeekFeedback = nil
    }

    /// Explicit current-pair confirmation inside the preparation sheet (`.unverifiable`, session-only).
    /// Binds to the exact `expectedPair` shown to the user before invoking `EPUBPairing`.
    func confirmCurrentPair(expectedPair: EPUBPairIdentity) {
        closePendingSeekIntent()
        clearAlignmentMap()
        guard preparationStatus == .prepared, preparedSectionText != nil,
            let origin = preparationOrigin, let receipt = preparedReceipt, !preparedSegments.isEmpty,
            let transcription, let capture = transcription.captureCurrentSlot()
        else { alignmentRefusal = .unavailable; return }
        switch EPUBSectionAlignmentMap.confirmAndBuild(
            origin: origin, readerModel: model, ebookLibraryID: libraryID, ebookTitle: bookTitle,
            expectedPair: expectedPair, transcriptModel: transcription, capture: capture,
            receipt: receipt, segments: preparedSegments)
        {
        case .ready(let map): alignmentMap = map
        case .refused(let refusal): alignmentRefusal = refusal
        }
    }

    func revokeCurrentPair() {
        closePendingSeekIntent()
        alignmentMap?.revoke()
        clearAlignmentMap()
    }

    /// Requests and natively admits one fresh one-use JS grant against this session's single
    /// private pending intent. Consumes the pending intent in the exact MainActor turn the JS
    /// call returns; any invalidation observed before return denies regardless of JS issuance order.
    func admitPendingSeekGrant(
        receipt: EPUBSectionAlignmentMap.PreparedReceipt, segmentCFI: String, cueIndex: Int
    ) async -> EPUBReaderController.MatchedPassageSeekGrantEcho? {
        guard !isNavigatingAlignedCue, pendingSeekIntent == nil,
            isOpen, !isClosed, !isBookEpochExhausted, bookEpoch > 0,
            preparedSectionText != nil, preparedReceipt == receipt
        else { return nil }
        matchedSeekFeedback = nil
        let nonce = UUID()
        pendingSeekIntent = PendingMatchedPassageSeekIntent(
            nonce: nonce, cueIndex: cueIndex, preparationIntent: preparationIntent,
            receipt: receipt, segmentCFI: segmentCFI, bookEpoch: bookEpoch)
        defer {
            if pendingSeekIntent?.nonce == nonce { pendingSeekIntent = nil }
        }
        let grantResult: EPUBReaderController.MatchedPassageSeekGrantResult
        do {
            grantResult = try await controller.requestMatchedPassageSeekGrant(
                receipt: receipt, segmentCFI: segmentCFI, nonce: nonce)
        } catch {
            if pendingSeekIntent?.nonce == nonce {
                pendingSeekIntent = nil
                matchedSeekFeedback = .unavailable
            }
            return nil
        }
        guard let active = pendingSeekIntent, active.nonce == nonce else { return nil }
        pendingSeekIntent = nil
        guard case .granted(let echo) = grantResult else {
            switch grantResult {
            case .busy:
                matchedSeekFeedback = .busy
            case .exhausted:
                matchedSeekFeedback = .exhausted
            case .stale:
                if preparationIntent == active.preparationIntent { cancelPreparation() }
                matchedSeekFeedback = .stale
            case .replayed, .unavailable, .granted:
                matchedSeekFeedback = .unavailable
            }
            return nil
        }
        guard echo.nonce.utf8.elementsEqual(active.nonce.uuidString.utf8),
            echo.requestID.utf8.elementsEqual(active.receipt.requestID.utf8),
            echo.rendererEpoch == active.receipt.rendererEpoch,
            echo.openGeneration == active.receipt.openGeneration,
            echo.segmentCFI.utf8.elementsEqual(active.segmentCFI.utf8),
            isOpen, !isClosed, !isBookEpochExhausted, bookEpoch == active.bookEpoch,
            preparationIntent == active.preparationIntent, preparedSectionText != nil,
            preparedReceipt == active.receipt
        else {
            matchedSeekFeedback = .stale
            return nil
        }
        return echo
    }

    /// Explicit matched-EPUB-passage -> audio seek action. One action issues at most one
    /// original-capture-bound audio seek without starting/pausing playback, retrying, or writing
    /// separate progress. Never withdraws or suspends between final native checks and the seek.
    /// Live slot/generation enforcement runs synchronously in `SessionTranscriptModel.seekCue`.
    @discardableResult
    func seekAudioToMatchedPassage(_ cueIndex: Int) async -> Bool {
        guard !isSeekingMatchedPassage, !isNavigatingAlignedCue, pendingSeekIntent == nil else { return false }
        guard isOpen, !isClosed, !isBookEpochExhausted, bookEpoch > 0,
            preparedSectionText != nil, let transcription, let expectedMap = alignmentMap,
            let target = expectedMap.verifiedTarget(
                forCueIndex: cueIndex, transcriptModel: transcription, readerModel: model,
                currentReceipt: preparedReceipt),
            expectedMap.currentOriginalCapture(
                for: target, transcriptModel: transcription, readerModel: model,
                currentReceipt: preparedReceipt) != nil
        else {
            matchedSeekFeedback = alignmentMap != nil ? .stale : .unavailable
            return false
        }
        isSeekingMatchedPassage = true
        defer { isSeekingMatchedPassage = false }
        guard
            await admitPendingSeekGrant(
                receipt: target.receipt, segmentCFI: target.segmentCFI, cueIndex: cueIndex) != nil
        else { return false }
        guard alignmentMap === expectedMap,
            let capture = expectedMap.currentOriginalCapture(
                for: target, transcriptModel: transcription, readerModel: model,
                currentReceipt: preparedReceipt)
        else {
            if pendingSeekIntent == nil { matchedSeekFeedback = .stale }
            return false
        }
        // Same MainActor turn as admitPendingSeekGrant's return; zero suspension before userRead.
        let sought = await transcription.userRead(cueIndex: target.cueIndex, for: capture)
        if !sought, pendingSeekIntent == nil { matchedSeekFeedback = .unavailable }
        return sought
    }

    /// Explicit transcript-cue -> same-section coarse EPUB node-start navigation action.
    /// Revalidates all captured origins before and after live-frame resolution, withdraws the old
    /// map handle, leaves audio playback untouched, and never retries or falls back.
    @discardableResult
    func navigateToAlignedCue(_ cueIndex: Int) async -> Bool {
        // Isolated re-entry guard: a second tap must not clear the map owned by an in-flight navigation.
        guard !isNavigatingAlignedCue, !isSeekingMatchedPassage else { return false }
        closePendingSeekIntent()
        guard isOpen, !isClosed, let expectedMap = alignmentMap,
            let target = expectedMap.verifiedTarget(
                forCueIndex: cueIndex, transcriptModel: transcription, readerModel: model,
                currentReceipt: preparedReceipt)
        else { clearAlignmentMap(); return false }
        let expectedIntent = preparationIntent
        isNavigatingAlignedCue = true
        defer { isNavigatingAlignedCue = false }
        guard
            let resolution = try? await controller.resolvePreparedNodeStartCFI(
                receipt: target.receipt, segmentCFI: target.segmentCFI)
        else { clearAlignmentMap(); return false }
        guard case .ok(let startCfi) = resolution else {
            clearAlignmentMap()
            if resolution == .stale, preparationIntent == expectedIntent { cancelPreparation() }
            return false
        }
        guard isOpen, !isClosed, preparationIntent == expectedIntent, alignmentMap === expectedMap,
            expectedMap.verifiedTarget(
                forCueIndex: cueIndex, transcriptModel: transcription, readerModel: model,
                currentReceipt: preparedReceipt) == target
        else {
            expectedMap.withdraw()
            if alignmentMap === expectedMap { clearAlignmentMap() }
            return false
        }
        cancelPreparation()
        let command = EPUBBridgeCommand.display(target: startCfi)
        let context = commandLedger.record(
            command, purpose: .userNavigation, userInitiated: true, targetOrigin: .nativeGenerated)
        commandResult = nil
        do {
            try await controller.send(command.jsonData(context: context))
            return true
        } catch {
            if commandLedger.isCurrent(context) { commandResult = nil }
            Self.log.error("Reader aligned navigation failed: \(Log.redacted(error), privacy: .public)")
            return false
        }
    }

    func cancelPreparation(showStatus: Bool = false) {
        closePendingSeekIntent()
        controller.invalidatePreparedSection()
        preparationIntent += 1
        preparationTask?.cancel()
        preparationTask = nil
        isPreparing = false
        preparationStatus = .cancelled
        isPreparationPresented = showStatus
        preparedText = nil
        preparedParagraphs = []
        preparedSegments = []
        preparedReceipt = nil
        clearAlignmentMap()
        preparationCFI = nil
        preparationOrigin = nil
    }

    private func handle(_ data: Data) {
        let event: EPUBBridgeEvent
        do {
            // The table of contents is decoded off the main actor (below).
            event = try EPUBBridgeEvent.decode(data, skipping: ["toc"])
        } catch {
            commandResult = nil
            Self.log.error("Undecodable reader event: \(Log.redacted(error), privacy: .public)")
            return
        }
        switch event {
        case .ready:
            advanceBookEpoch()
            if isOpen || isPreparing || preparedReceipt != nil || alignmentMap != nil { cancelPreparation() }
            Task { await open() }
        case .commandLocationResult(let snapshot):
            commandResult = commandLedger.verify(snapshot)
        case .unknown("commandLocationResult"):
            commandResult = nil
        case .relocated(let relocation):
            closePendingSeekIntent()
            commandResult = nil
            // Always preserve ordinary reading progress; only the derived intent is invalidated.
            if let cfi = preparationCFI, !cfi.utf8.elementsEqual(relocation.startCfi.utf8) {
                cancelPreparation(showStatus: isPreparing)
            }
            isRightToLeft = relocation.rightToLeft
            contents.relocated(to: relocation.href)
            if awaitsOpeningLocation {
                awaitsOpeningLocation = false
                model.recordOpening(.cfi(relocation.startCfi), progress: relocation.progress)
            } else {
                model.record(.cfi(relocation.startCfi), progress: relocation.progress)
            }
        case .locationsReady(let locations):
            let key = locationsKey
            Task { await ReaderCaches.locations.store(locations, for: key) }
        case .tap(let x, _):
            closePendingSeekIntent()
            commandResult = nil
            commandLedger.invalidate()
            clearAlignmentMap()
            if let command = EPUBBridgeCommand.pageTurn(forTapAt: x, rightToLeft: isRightToLeft) {
                // A web tap echo is not itself a positively qualified native user action.
                turn(command, userInitiated: false)
            } else {
                model.toggleChrome()
            }
        case .error(let message, let phase):
            closePendingSeekIntent()
            commandResult = nil
            Self.log.error(
                "Reader \(Log.redact(phase ?? "?"), privacy: .public) failed: \(Log.redact(message), privacy: .public)")
            if phase == "open" { failed = true }
            // The sheet says the book has none rather than waiting for good.
            if phase == "toc" { contents.receive(EPUBTableOfContents([])) }
        case .unknown("toc"):
            Task {
                let decoded = await Self.decodeContents(data)
                contents.receive(decoded ?? EPUBTableOfContents([]))
            }
        case .toc, .unknown:
            break
        }
    }

    private func open() async {
        guard !isOpen, !isOpening, !isClosed else { return }
        isOpening = true
        defer { isOpening = false }
        let locations = await ReaderCaches.locations.locations(for: locationsKey)
        guard !isClosed else { return }
        let location: String? = if case .cfi(let cfi) = model.resumePoint.location { cfi } else { nil }
        let opening = payload
        do {
            let settings = try EPUBSettingsJSON(encoding: opening)
            let command = EPUBBridgeCommand.open(
                url: Self.bookURL, location: location, locations: locations, settings: settings)
            let context = commandLedger.record(command, purpose: location == nil ? .open : .restore)
            commandResult = nil
            try await controller.send(command.jsonData(context: context))
            guard !isClosed else { return }
            didOpen()
            // Settings changed while the book opened.
            if payload != opening { apply(payload) }
        } catch {
            failed = true
        }
    }

    /// The book is open: commands go to it, starting with a contents entry chosen while it opened.
    func didOpen() {
        advanceBookEpoch()
        isOpen = true
        if let destination = pendingDestination {
            pendingDestination = nil
            send(destination, purpose: .bookNavigation)
        }
    }

    private func send(
        _ command: EPUBBridgeCommand, purpose: EPUBCommandPurpose, userInitiated: Bool = false
    ) {
        // Record synchronously before creating the asynchronous submission task.
        let context = commandLedger.record(command, purpose: purpose, userInitiated: userInitiated)
        commandResult = nil
        Task {
            do {
                try await controller.send(command.jsonData(context: context))
            } catch {
                if commandLedger.isCurrent(context) { commandResult = nil }
                Self.log.error("Reader command failed: \(Log.redacted(error), privacy: .public)")
            }
        }
    }

    /// A book's table of contents can be large, so it's decoded off the main actor.
    @concurrent private static func decodeContents(_ data: Data) async -> EPUBTableOfContents? {
        EPUBTableOfContents.decode(data)
    }

    /// Reads the book off the main actor.
    @concurrent private static func read(_ url: URL) async throws -> Data {
        try Data(contentsOf: url, options: .mappedIfSafe)
    }
}

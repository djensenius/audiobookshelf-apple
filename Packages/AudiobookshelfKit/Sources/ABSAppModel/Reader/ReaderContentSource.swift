import Foundation

/// An admitted historical value, NOT a capability to highlight, seek, or present current content.
/// Source lifetime admission says nothing about DOM safety, visibility, byte identity or narration.
public struct ReaderProvisionalText: Sendable {
    public let text: String
    public let request: EbookFileRequest
    /// Distinguishes release/reopen of even the exact same file request.
    public let bookLifetime: UUID
}

/// One derived book/open intent, bound once to trusted account provenance. Only AccountManager mints it.
/// Capture this object at request origin; a stale completion must never ask for a newer source.
@MainActor
public final class ReaderContentSource {
    public let request: EbookFileRequest
    private let account: SessionIdentity
    private let activation: ReaderAccountActivation
    private let sessionID: UInt64
    private let bookLifetime = UUID()
    private var retired = false

    public private(set) lazy var pairingAuthority: EPUBPairingSessionAuthority = {
        let authority = EPUBPairingSessionAuthority(source: self)
        authority.activate(account: account, sessionID: sessionID)
        return authority
    }()

    init(request: EbookFileRequest, account: SessionIdentity, activation: ReaderAccountActivation, sessionID: UInt64) {
        self.request = request
        self.account = account
        self.activation = activation
        self.sessionID = sessionID
    }

    /// The account mutex check is the ADMISSION linearization point. Book release and pairing
    /// operations serialize on MainActor. Expiry/selection changes serialize through that mutex.
    /// No callbacks, UI, I/O, await, or value destruction run under the account mutex.
    /// A returned immutable value may outlive revocation as historical data; every future access
    /// needs another admission. This is not instantaneous recall of values or displayed pixels.
    var isCurrent: Bool { !retired && activation.isCurrent }

    /// Match all five stored request fields. If EbookFileRequest gains a field, extend this
    /// origin comparison too; its synthesized Unicode-canonical equality is not sufficient.
    func matches(_ other: EbookFileRequest) -> Bool {
        request.connectionID == other.connectionID
            && request.itemID.utf8.elementsEqual(other.itemID.utf8)
            && request.fileIno.map { Data($0.utf8) } == other.fileIno.map { Data($0.utf8) }
            && request.fileExtension.utf8.elementsEqual(other.fileExtension.utf8)
            && request.version.utf8.elementsEqual(other.version.utf8)
    }

    func admitProvisionalText(_ text: String) -> ReaderProvisionalText? {
        guard isCurrent else { return nil }
        return ReaderProvisionalText(text: text, request: request, bookLifetime: bookLifetime)
    }

    /// Synchronous and irreversible. A replacement/reopen must get a new source, never reuse this.
    public func retire() { retired = true }
}

import Foundation

/// The reader settings sent with `open` and `applySettings`: a JSON object, encoded by the caller.
///
/// The bridge doesn't define the settings model (`ReaderSettingsPayload` in the bridge contract,
/// #104a); it carries the encoded object as is, so the two don't depend on each other.
public struct EPUBSettingsJSON: Sendable, Hashable {
    /// The JSON object's bytes.
    public let data: Data

    /// Encodes `payload`, which must encode to a JSON object.
    public init(encoding payload: some Encodable) throws(EPUBBridgeCommandError) {
        let data: Data
        do {
            data = try JSONEncoder().encode(payload)
        } catch {
            throw .settingsNotAnObject
        }
        try self.init(jsonObject: data)
    }

    /// Wraps JSON that is already encoded; it must be an object.
    public init(jsonObject data: Data) throws(EPUBBridgeCommandError) {
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw .settingsNotAnObject }
        self.data = data
    }

    fileprivate var object: Any {
        // `init` checked that it parses.
        (try? JSONSerialization.jsonObject(with: data)) ?? [String: Any]()
    }
}

public enum EPUBBridgeCommandError: Error, Sendable, Equatable {
    /// The settings didn't encode to a JSON object.
    case settingsNotAnObject
}

/// A command to the EPUB reader page (Swift → JS), per the bridge contract and ADR 0008 §1.
///
/// The app passes ``jsonData(context:)`` as an object to `window.absReader.handle(command)`.
public enum EPUBBridgeCommand: Sendable, Hashable {
    /// Opens a book. `url` is an `absreader://book/…` URL. `location` is a CFI already checked to
    /// start with `epubcfi`, or `nil` for the start. `locations` is a cached
    /// `book.locations.save()` string, or `nil` to generate them.
    case open(url: URL, location: String?, locations: String?, settings: EPUBSettingsJSON)
    /// Shows a CFI or a spine href.
    case display(target: String)
    case next
    case prev
    case applySettings(EPUBSettingsJSON)

    /// The command as a JSON object with a `type` and the contract's fields. A `nil` `location` or
    /// `locations` is left out. Optional metadata does not change the command's value/equality.
    public func jsonData(context: EPUBCommandContext? = nil) throws -> Data {
        var object = jsonObject
        if let context {
            object["context"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(context))
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private var jsonObject: [String: Any] {
        switch self {
        case .open(let url, let location, let locations, let settings):
            var object: [String: Any] = ["type": "open", "url": url.absoluteString, "settings": settings.object]
            object["location"] = location
            object["locations"] = locations
            return object
        case .display(let target):
            return ["type": "display", "target": target]
        case .next:
            return ["type": "next"]
        case .prev:
            return ["type": "prev"]
        case .applySettings(let settings):
            return ["type": "applySettings", "settings": settings.object]
        }
    }
}

/// Correlation plumbing only, NOT a live EPUB/transcript pair or permission to seek.
/// Actual open bytes/manifest/frame and the transcript's validSlot/input.binding are not joined.
public enum EPUBCommandPurpose: String, Sendable, Hashable, Codable {
    case open, restore, follow, settings, userNavigation, bookNavigation
}

/// Labels the ORIGINAL native target data, not its string shape or a web-authored assertion.
/// Book links (including literal CFI links) are unqualified. No production matched-CFI route exists yet.
public enum EPUBCommandTargetOrigin: Sendable, Equatable {
    case unqualified, nativeGenerated
}

/// Native-minted operation identity, not a permission token. Equal commands get different IDs.
public struct EPUBCommandContext: Sendable, Hashable, Codable {
    public let commandID: UUID
    public let openID: UUID
    public let openGeneration: Int
    public let purpose: EPUBCommandPurpose
    fileprivate init(openID: UUID, openGeneration: Int, purpose: EPUBCommandPurpose) {
        commandID = UUID()
        self.openID = openID
        self.openGeneration = openGeneration
        self.purpose = purpose
    }
}

/// A verified echo of the current ORIGINAL native operation. Explicit target intent and coarse
/// containing-page placement are separate from correlation and from each other; neither is
/// settled scrolling/reading proof, byte attestation, or inverse-seek authority.
public struct EPUBVerifiedCommandResult: Sendable, Equatable {
    public let context: EPUBCommandContext
    public let explicitTargetCFI: String?
    /// Set only when the current frame verified DOM/viewport containment of a native-generated
    /// user-navigation node-start target whose containing page starts at an earlier CFI.
    public let containingPageTargetCFI: String?
    fileprivate init(
        context: EPUBCommandContext, explicitTargetCFI: String?, containingPageTargetCFI: String? = nil
    ) {
        self.context = context
        self.explicitTargetCFI = explicitTargetCFI
        self.containingPageTargetCFI = containingPageTargetCFI
    }
}

/// One reader's bounded ledger: one open identity and at most one current command, never a registry.
/// The owner records BEFORE enqueue, and supplies userInitiated only at a native action boundary.
public struct EPUBCommandLedger: Sendable {
    private var openID = UUID()
    private var generation = 0
    private var current:
        (
            command: EPUBBridgeCommand, context: EPUBCommandContext,
            userInitiated: Bool, targetOrigin: EPUBCommandTargetOrigin
        )?

    public init() {}

    public mutating func record(
        _ command: EPUBBridgeCommand, purpose: EPUBCommandPurpose, userInitiated: Bool = false,
        targetOrigin: EPUBCommandTargetOrigin = .unqualified
    ) -> EPUBCommandContext {
        if case .open = command {
            openID = UUID()
            generation += 1
        }
        let context = EPUBCommandContext(openID: openID, openGeneration: generation, purpose: purpose)
        current = (command, context, userInitiated, targetOrigin)
        return context
    }

    public mutating func invalidate() { current = nil }

    public func isCurrent(_ context: EPUBCommandContext) -> Bool { current?.context == context }

    /// Only commandLocationResult is verified here, never an ordinary renderer relocation.
    /// Missing/malformed/old metadata never changes ordinary saved-place handling. A matched echo
    /// is consumed once; a late older echo cannot confer intent on a newer, even equal, command.
    public mutating func verify(_ relocation: EPUBRelocation) -> EPUBVerifiedCommandResult? {
        guard generation > 0, let original = current, let echo = relocation.correlation,
            echo.context == original.context, echo.openGeneration == generation,
            echo.cause == .commandResult || echo.cause == .explicitTarget || echo.cause == .containingPageTarget
        else { return nil }
        current = nil
        var target: String?
        var containingTarget: String?
        if original.userInitiated, original.targetOrigin == .nativeGenerated,
            original.context.purpose == .userNavigation,
            case .display(let requested) = original.command, requested.hasPrefix("epubcfi("),
            echo.target == requested
        {
            if echo.cause == .explicitTarget, relocation.startCfi == requested {
                target = requested
            } else if echo.cause == .containingPageTarget {
                containingTarget = requested
            }
        }
        return EPUBVerifiedCommandResult(
            context: original.context, explicitTargetCFI: target, containingPageTargetCFI: containingTarget)
    }
}

extension EPUBBridgeCommand {
    /// The tap zone at each side of the page, as a fraction of the viewport's width: a tap nearer
    /// the edge turns the page, one between them shows or hides the chrome.
    public static let pageTurnZone = 0.25

    /// The page turn for the arrow key pointing at `edge`: toward the next page on the book's
    /// reading side. epub.js lays a right-to-left book's pages (`page-progression-direction="rtl"`)
    /// from right to left, so there the left arrow goes forward. It's the book's direction, not the
    /// app's language, as in the comic reader (``ComicReaderLayout/step(for:rightToLeft:)``).
    public static func pageTurn(toward edge: ComicReaderLayout.Arrow, rightToLeft: Bool) -> EPUBBridgeCommand {
        ComicReaderLayout.step(for: edge, rightToLeft: rightToLeft) > 0 ? .next : .prev
    }

    /// The page turn for a tap `x` of the way across the viewport (from its left edge, 0...1), or
    /// `nil` for a tap in the middle, which shows or hides the chrome. The edges follow the book's
    /// direction, as ``pageTurn(toward:rightToLeft:)``.
    public static func pageTurn(forTapAt x: Double, rightToLeft: Bool) -> EPUBBridgeCommand? {
        if x < pageTurnZone { return pageTurn(toward: .left, rightToLeft: rightToLeft) }
        if x > 1 - pageTurnZone { return pageTurn(toward: .right, rightToLeft: rightToLeft) }
        return nil
    }
}

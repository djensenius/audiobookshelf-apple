import Foundation
import Testing

@testable import ABSAppModel

@Suite struct EPUBBridgeEventTests {
    private func decode(_ json: String) throws(EPUBBridgeDecodingError) -> EPUBBridgeEvent {
        try EPUBBridgeEvent.decode(Data(json.utf8))
    }

    /// A valid `relocated` event with `fields` replaced (`NSNull()` for null) and `removing` left out.
    private static func relocated(_ fields: [String: Any] = [:], removing: String? = nil) -> String {
        var object: [String: Any] = [
            "type": "relocated", "startCfi": "a", "endCfi": "b", "progress": 0, "atStart": false, "atEnd": false,
        ]
        object.merge(fields) { $1 }
        if let removing { object[removing] = nil }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    @Test func decodesReady() throws {
        #expect(try decode(#"{"type":"ready"}"#) == .ready)
    }

    @Test func decodesTOC() throws {
        let json = """
            {"type":"toc","items":[
              {"id":"c1","label":"Chapter 1","href":"ch1.xhtml","subitems":[
                {"id":"c1a","label":"Part A","href":"ch1.xhtml#a","subitems":[]}]},
              {"id":"c2","label":"Chapter 2","href":"ch2.xhtml"}]}
            """
        let expected: [EPUBTOCItem] = [
            EPUBTOCItem(
                id: "c1", label: "Chapter 1", href: "ch1.xhtml",
                subitems: [EPUBTOCItem(id: "c1a", label: "Part A", href: "ch1.xhtml#a")]),
            EPUBTOCItem(id: "c2", label: "Chapter 2", href: "ch2.xhtml"),
        ]
        #expect(try decode(json) == .toc(expected))
    }

    @Test func decodesLocationsReady() throws {
        let locations = #"["epubcfi(/6/2!/4/1:0)","epubcfi(/6/4!/4/2:150)"]"#
        let json = try String(
            decoding: JSONSerialization.data(withJSONObject: ["type": "locationsReady", "locations": locations]),
            as: UTF8.self)
        #expect(try decode(json) == .locationsReady(locations))
    }

    @Test func decodesRelocated() throws {
        let json = """
            {"type":"relocated","startCfi":"epubcfi(/6/4!/4/2:0)","endCfi":"epubcfi(/6/4!/4/2:300)",
             "progress":0.25,"href":"ch1.xhtml","atStart":false,"atEnd":true}
            """
        let expected = EPUBRelocation(
            startCfi: "epubcfi(/6/4!/4/2:0)", endCfi: "epubcfi(/6/4!/4/2:300)", progress: 0.25, href: "ch1.xhtml",
            atStart: false, atEnd: true)
        #expect(try decode(json) == .relocated(expected))
    }

    @Test func relocatedWithoutHrefDecodes() throws {
        let json = Self.relocated(["atStart": true])
        #expect(try decode(json) == .relocated(EPUBRelocation(startCfi: "a", endCfi: "b", progress: 0, atStart: true)))
    }

    /// The book's page direction; a page that leaves it out (an older reader script) reads left to
    /// right.
    @Test(arguments: [(true as Bool?, true), (false, false), (nil, false)])
    func relocatedCarriesThePageDirection(sent: Bool?, expected: Bool) throws {
        let json = sent.map { Self.relocated(["rightToLeft": $0]) } ?? Self.relocated()
        guard case .relocated(let relocation) = try decode(json) else {
            Issue.record("not relocated")
            return
        }
        #expect(relocation.rightToLeft == expected)
    }

    @Test(arguments: [(-0.5, 0.0), (1.7, 1.0), (1, 1), (0.5, 0.5)])
    func progressIsClamped(sent: Double, expected: Double) throws {
        let json = Self.relocated(["progress": sent])
        guard case .relocated(let relocation) = try decode(json) else {
            Issue.record("not relocated")
            return
        }
        #expect(relocation.progress == expected)
    }

    @Test func decodesTap() throws {
        #expect(try decode(#"{"type":"tap","x":0.1,"y":0.9}"#) == .tap(x: 0.1, y: 0.9))
        #expect(try decode(#"{"type":"tap","x":-1,"y":2}"#) == .tap(x: 0, y: 1))
    }

    @Test func decodesErrorWithAndWithoutPhase() throws {
        #expect(
            try decode(#"{"type":"error","message":"Bad zip","phase":"open"}"#)
                == .error(message: "Bad zip", phase: "open"))
        #expect(try decode(#"{"type":"error","message":"Oops"}"#) == .error(message: "Oops", phase: nil))
        #expect(try decode(#"{"type":"error","message":"Oops","phase":null}"#) == .error(message: "Oops", phase: nil))
    }

    @Test func unknownTypesAreNotErrors() throws {
        #expect(try decode(#"{"type":"selected","cfiRange":"x"}"#) == .unknown("selected"))
        #expect(try decode(#"{"type":""}"#) == .unknown(""))
    }

    @Test func skippedTypesAreNotDecoded() throws {
        // An invalid body, so decoding it would throw.
        let toc = Data(#"{"type":"toc","items":[{"id":5}]}"#.utf8)
        #expect(try EPUBBridgeEvent.decode(toc, skipping: ["toc"]) == .unknown("toc"))
        #expect(throws: EPUBBridgeDecodingError.self) { try EPUBBridgeEvent.decode(toc) }
        #expect(try EPUBBridgeEvent.decode(Data(#"{"type":"ready"}"#.utf8), skipping: ["toc"]) == .ready)
    }

    @Test func messagesOverTheLimitAreNotParsed() throws {
        let prefix = #"{"type":"locationsReady","locations":""#
        let fits = String(repeating: "a", count: EPUBBridgeEvent.maxMessageBytes - prefix.utf8.count - 2)
        #expect(try EPUBBridgeEvent.decode(Data((prefix + fits + #""}"#).utf8)) == .locationsReady(fits))
        let over = Data((prefix + fits + #"a"}"#).utf8)
        #expect(over.count == EPUBBridgeEvent.maxMessageBytes + 1)
        #expect(throws: EPUBBridgeDecodingError.tooLarge) { try EPUBBridgeEvent.decode(over) }
    }

    @Test func extraFieldsAreIgnored() throws {
        #expect(try decode(#"{"type":"ready","version":2}"#) == .ready)
    }

    @Test(arguments: [
        (#"{"type":"locationsReady"}"#, "locationsReady", "locations"),
        (relocated(removing: "startCfi"), "relocated", "startCfi"),
        (relocated(removing: "endCfi"), "relocated", "endCfi"),
        (relocated(removing: "progress"), "relocated", "progress"),
        (relocated(["progress": NSNull()]), "relocated", "progress"),
        (relocated(removing: "atEnd"), "relocated", "atEnd"),
        (#"{"type":"tap","x":0.5}"#, "tap", "y"),
        (#"{"type":"error","phase":"open"}"#, "error", "message"),
        (#"{"type":"toc"}"#, "toc", "items"),
        (#"{"type":"toc","items":[{"id":"c1","href":"ch1.xhtml"}]}"#, "toc", "items.0.label"),
    ])
    func missingRequiredFieldsThrow(json: String, type: String, field: String) {
        #expect(throws: EPUBBridgeDecodingError.missingField(type: type, field: field)) { try decode(json) }
    }

    @Test func wrongFieldTypesThrow() {
        #expect(throws: EPUBBridgeDecodingError.invalidField(type: "tap", field: "x")) {
            try decode(#"{"type":"tap","x":"left","y":0.5}"#)
        }
        #expect(throws: EPUBBridgeDecodingError.invalidField(type: "relocated", field: "atEnd")) {
            try decode(Self.relocated(["atEnd": 1]))
        }
    }

    @Test(arguments: ["", "not json", "[]", "\"ready\"", "null", "42"])
    func nonObjectsThrow(json: String) {
        #expect(throws: EPUBBridgeDecodingError.notAnObject) { try decode(json) }
    }

    @Test(arguments: ["{}", #"{"type":5}"#, #"{"type":null}"#, #"{"kind":"ready"}"#])
    func objectsWithoutAStringTypeThrow(json: String) {
        #expect(throws: EPUBBridgeDecodingError.missingType) { try decode(json) }
    }
}

@Suite struct EPUBBridgeCommandTests {
    private struct Payload: Encodable {
        var theme = "sepia"
        var fontScale = 120
        var spread = "auto"
        var themeRules = ["body": ["color": "#5b4636"]]
    }

    private func object(_ command: EPUBBridgeCommand) throws -> NSDictionary {
        try #require(try JSONSerialization.jsonObject(with: command.jsonData()) as? NSDictionary)
    }

    private var settings: EPUBSettingsJSON {
        get throws { try EPUBSettingsJSON(encoding: Payload()) }
    }

    private var settingsObject: NSDictionary {
        ["theme": "sepia", "fontScale": 120, "spread": "auto", "themeRules": ["body": ["color": "#5b4636"]]]
    }

    @Test func encodesOpen() throws {
        let url = try #require(URL(string: "absreader://book/li_1.epub"))
        let command = EPUBBridgeCommand.open(
            url: url, location: "epubcfi(/6/4!/4/2:0)", locations: #"["epubcfi(/6/2)"]"#, settings: try settings)
        let expected: NSDictionary = [
            "type": "open", "url": "absreader://book/li_1.epub", "location": "epubcfi(/6/4!/4/2:0)",
            "locations": #"["epubcfi(/6/2)"]"#, "settings": settingsObject,
        ]
        #expect(try object(command) == expected)
    }

    @Test func openLeavesOutAMissingLocationAndLocations() throws {
        let url = try #require(URL(string: "absreader://book/li_1.epub"))
        let command = EPUBBridgeCommand.open(url: url, location: nil, locations: nil, settings: try settings)
        let expected: NSDictionary = ["type": "open", "url": "absreader://book/li_1.epub", "settings": settingsObject]
        #expect(try object(command) == expected)
    }

    @Test func encodesDisplayNextPrevAndApplySettings() throws {
        #expect(try object(.display(target: "ch2.xhtml")) == ["type": "display", "target": "ch2.xhtml"])
        #expect(try object(.next) == ["type": "next"])
        #expect(try object(.prev) == ["type": "prev"])
        #expect(try object(.applySettings(try settings)) == ["type": "applySettings", "settings": settingsObject])
    }

    @Test func outputIsStableAndKeepsSlashes() throws {
        let data = try EPUBBridgeCommand.display(target: "OEBPS/ch1.xhtml").jsonData()
        #expect(String(decoding: data, as: UTF8.self) == #"{"target":"OEBPS/ch1.xhtml","type":"display"}"#)
    }

    @Test func preEncodedSettingsAreSplicedAsAnObject() throws {
        let settings = try EPUBSettingsJSON(jsonObject: Data(#"{"gap":24,"spread":"none"}"#.utf8))
        #expect(
            try object(.applySettings(settings)) == [
                "type": "applySettings", "settings": ["gap": 24, "spread": "none"],
            ])
    }

    @Test(arguments: [#"[1,2]"#, #""light""#, "nope", ""])
    func settingsMustBeAnObject(json: String) {
        #expect(throws: EPUBBridgeCommandError.settingsNotAnObject) {
            try EPUBSettingsJSON(jsonObject: Data(json.utf8))
        }
    }

    @Test func settingsThatEncodeToANonObjectThrow() {
        #expect(throws: EPUBBridgeCommandError.settingsNotAnObject) { try EPUBSettingsJSON(encoding: ["a", "b"]) }
    }

    // MARK: Page turns

    /// Arrow keys follow the book: in a right-to-left book the left arrow goes forward.
    @Test func arrowKeysFollowTheBooksDirection() {
        #expect(EPUBBridgeCommand.pageTurn(toward: .right, rightToLeft: false) == .next)
        #expect(EPUBBridgeCommand.pageTurn(toward: .left, rightToLeft: false) == .prev)
        #expect(EPUBBridgeCommand.pageTurn(toward: .left, rightToLeft: true) == .next)
        #expect(EPUBBridgeCommand.pageTurn(toward: .right, rightToLeft: true) == .prev)
    }

    /// A tap near the left or right edge turns toward it in the book's direction; one in the middle
    /// doesn't turn (it toggles the chrome).
    @Test(arguments: [
        (0.0, false, EPUBBridgeCommand.prev as EPUBBridgeCommand?), (0.1, false, .prev), (0.9, false, .next),
        (1.0, false, .next), (0.1, true, .next), (0.9, true, .prev), (0.25, false, nil), (0.5, true, nil),
        (0.75, true, nil),
    ])
    func tapsAtTheSidesTurnInTheBooksDirection(x: Double, rightToLeft: Bool, expected: EPUBBridgeCommand?) {
        #expect(EPUBBridgeCommand.pageTurn(forTapAt: x, rightToLeft: rightToLeft) == expected)
    }
}

@Suite struct EPUBCommandLedgerTests {
    private let cfi = "epubcfi(/6/2!/4/2/1:0)"

    private func open(_ ledger: inout EPUBCommandLedger) throws -> EPUBCommandContext {
        ledger.record(
            .open(
                url: URL(string: "absreader://book/test.epub")!, location: nil, locations: nil,
                settings: try EPUBSettingsJSON(jsonObject: Data("{}".utf8))), purpose: .open)
    }

    private func nativeTarget(_ ledger: inout EPUBCommandLedger) -> EPUBCommandContext {
        ledger.record(
            .display(target: cfi), purpose: .userNavigation, userInitiated: true, targetOrigin: .nativeGenerated)
    }

    private func relocation(
        _ context: EPUBCommandContext, cause: String = "explicitTarget", target: String? = nil
    ) throws -> EPUBRelocation {
        let metadata = try JSONSerialization.jsonObject(with: JSONEncoder().encode(context))
        let data = try JSONSerialization.data(withJSONObject: [
            "type": "commandLocationResult", "startCfi": cfi, "endCfi": cfi, "progress": 0.4,
            "atStart": false, "atEnd": false,
            "correlation": [
                "context": metadata, "openGeneration": context.openGeneration,
                "cause": cause, "target": target ?? cfi,
            ],
        ])
        guard case .commandLocationResult(let result) = try EPUBBridgeEvent.decode(data) else {
            throw EPUBBridgeDecodingError.notAnObject
        }
        return result
    }

    @Test func equalCommandsHaveUniqueIDsAndOptionalJSONMetadata() throws {
        var ledger = EPUBCommandLedger()
        _ = try open(&ledger)
        let command = EPUBBridgeCommand.display(target: cfi)
        let first = ledger.record(command, purpose: .userNavigation, userInitiated: true)
        let second = ledger.record(command, purpose: .userNavigation, userInitiated: true)
        #expect(first.commandID != second.commandID)
        #expect(first.openID == second.openID)
        #expect(command == .display(target: cfi))
        let object = try #require(
            try JSONSerialization.jsonObject(with: command.jsonData(context: second)) as? [String: Any])
        let metadata = try #require(object["context"] as? [String: Any])
        #expect(metadata["commandID"] as? String == second.commandID.uuidString)
        #expect(metadata["purpose"] as? String == "userNavigation")
        #expect(
            try JSONSerialization.jsonObject(with: command.jsonData()) as? [String: String]
                == ["type": "display", "target": cfi])
    }

    @Test func repeatedSameCFIIsNotConflatedAndEchoIsConsumedOnce() throws {
        var ledger = EPUBCommandLedger()
        _ = try open(&ledger)
        for _ in 0..<2 {
            let context = nativeTarget(&ledger)
            let event = try relocation(context)
            #expect(ledger.verify(event)?.explicitTargetCFI == cfi)
            #expect(ledger.verify(event) == nil)
        }
    }

    @Test func delayedEqualCommandAndPreviousOpenCannotAuthorizeNewerCommand() throws {
        var ledger = EPUBCommandLedger()
        _ = try open(&ledger)
        let first = nativeTarget(&ledger)
        let newer = nativeTarget(&ledger)
        #expect(!ledger.isCurrent(first) && ledger.isCurrent(newer))
        #expect(ledger.verify(try relocation(first)) == nil)
        #expect(ledger.verify(try relocation(newer))?.explicitTargetCFI == cfi)
        #expect(!ledger.isCurrent(first))  // An older send catch must not clear the newer result.
        _ = try open(&ledger)
        let reopened = nativeTarget(&ledger)
        #expect(reopened.openID != newer.openID)
        #expect(reopened.openGeneration == newer.openGeneration + 1)
        #expect(ledger.verify(try relocation(newer)) == nil)
        #expect(ledger.verify(try relocation(reopened))?.explicitTargetCFI == cfi)
    }

    @Test(arguments: [EPUBCommandPurpose.open, .restore, .follow, .settings, .userNavigation, .bookNavigation])
    func correlationDoesNotImplyUserIntent(purpose: EPUBCommandPurpose) throws {
        var ledger = EPUBCommandLedger()
        _ = try open(&ledger)
        let context = ledger.record(.display(target: cfi), purpose: purpose)
        let verified = try #require(ledger.verify(try relocation(context)))
        #expect(verified.context == context && verified.context.purpose == purpose)
        #expect(verified.explicitTargetCFI == nil)  // No positive ORIGINAL native user action.
        let labelled = ledger.record(
            .display(target: cfi), purpose: purpose, userInitiated: true, targetOrigin: .nativeGenerated)
        let result = try #require(ledger.verify(try relocation(labelled)))
        #expect(result.context == labelled && result.context.purpose == purpose)
        #expect(result.explicitTargetCFI == (purpose == .userNavigation ? cfi : nil))
    }

    @Test func unknownWrongTargetAndPageTurnsDoNotQualify() throws {
        var ledger = EPUBCommandLedger()
        _ = try open(&ledger)
        let context = nativeTarget(&ledger)
        var unknown = try relocation(context)
        unknown.correlation = EPUBRelocationCorrelation(
            context: context, openGeneration: context.openGeneration, cause: .unknown, target: cfi)
        #expect(ledger.verify(unknown) == nil)
        let wrong = try #require(ledger.verify(try relocation(context, target: "epubcfi(/6/4!)")))
        #expect(wrong.context == context && wrong.explicitTargetCFI == nil)
        for command in [EPUBBridgeCommand.next, .prev, .display(target: "chapter.xhtml")] {
            let turn = ledger.record(command, purpose: .userNavigation, userInitiated: true)
            let result = try #require(ledger.verify(try relocation(turn)))
            #expect(result.context == turn && result.explicitTargetCFI == nil)
        }
    }

    @Test func legacyWrongGenerationAndUnrecordedIDsCannotQualify() throws {
        var ledger = EPUBCommandLedger()
        let beforeOpen = ledger.record(.display(target: cfi), purpose: .userNavigation, userInitiated: true)
        let premature = EPUBRelocation(
            startCfi: cfi, endCfi: cfi, progress: 0,
            correlation: EPUBRelocationCorrelation(
                context: beforeOpen, openGeneration: 0, cause: .explicitTarget, target: cfi))
        #expect(ledger.verify(premature) == nil)
        _ = try open(&ledger)
        let context = ledger.record(.display(target: cfi), purpose: .userNavigation, userInitiated: true)
        let legacy = EPUBRelocation(startCfi: cfi, endCfi: cfi, progress: 0.4)
        #expect(ledger.verify(legacy) == nil)
        var wrongGeneration = try relocation(context)
        wrongGeneration.correlation = EPUBRelocationCorrelation(
            context: context, openGeneration: context.openGeneration + 1, cause: .explicitTarget, target: cfi)
        #expect(ledger.verify(wrongGeneration) == nil)
        var unrelated = EPUBCommandLedger()
        _ = try open(&unrelated)
        let unrecorded = unrelated.record(.display(target: cfi), purpose: .userNavigation, userInitiated: true)
        #expect(ledger.verify(try relocation(unrecorded)) == nil)
        let response = try #require(ledger.verify(try relocation(context, cause: "commandResult")))
        #expect(response.context == context && response.context.purpose == .userNavigation)
        #expect(response.explicitTargetCFI == nil)
        #expect(legacy.startCfi == cfi && wrongGeneration.progress == 0.4)
    }

    @MainActor @Test func bookTOCLiteralCFIAndUnlabelledTargetsCannotQualify() throws {
        var ledger = EPUBCommandLedger()
        _ = try open(&ledger)
        let entry = EPUBContentsEntry(id: 0, label: "Book-authored link", href: cfi, level: 0)
        let command = EPUBContentsModel().select(entry)
        #expect(command == .display(target: cfi))
        let book = ledger.record(
            command, purpose: .bookNavigation, userInitiated: true, targetOrigin: .nativeGenerated)
        let response = try #require(ledger.verify(try relocation(book)))
        #expect(response.context == book && response.context.purpose == .bookNavigation)
        #expect(response.explicitTargetCFI == nil)
        let unlabelled = ledger.record(command, purpose: .userNavigation, userInitiated: true)
        let result = try #require(ledger.verify(try relocation(unlabelled)))
        #expect(result.context == unlabelled && result.explicitTargetCFI == nil)
    }

    @Test(arguments: ["null", "{}", #"{"context":{"commandID":"bad"}}"#, #"{"cause":"future"}"#])
    func malformedOrMissingCorrelationPreservesOrdinaryPlace(raw: String) throws {
        let json = """
            {"type":"relocated","startCfi":"saved","endCfi":"end","progress":0.7,
             "atStart":false,"atEnd":false,"correlation":\(raw)}
            """
        guard case .relocated(let event) = try EPUBBridgeEvent.decode(Data(json.utf8)) else {
            Issue.record("ordinary relocation was lost")
            return
        }
        #expect(event.startCfi == "saved")
        #expect(event.progress == 0.7)
        #expect(event.correlation == nil)
        var ledger = EPUBCommandLedger()
        #expect(ledger.verify(event) == nil)
        let response = json.replacingOccurrences(of: "\"relocated\"", with: "\"commandLocationResult\"")
        #expect(try EPUBBridgeEvent.decode(Data(response.utf8)) == .unknown("commandLocationResult"))
    }

    @Test func containingPageTargetIsSeparateFromExplicitTargetAndRequiresNativeOrigin() throws {
        var ledger = EPUBCommandLedger()
        _ = try open(&ledger)
        let midPageCFI = "epubcfi(/6/2!/4/4/1:0)"
        let context = ledger.record(
            .display(target: midPageCFI), purpose: .userNavigation, userInitiated: true, targetOrigin: .nativeGenerated)
        let contained = try #require(
            ledger.verify(try relocation(context, cause: "containingPageTarget", target: midPageCFI)))
        #expect(contained.context == context && contained.explicitTargetCFI == nil)
        #expect(contained.containingPageTargetCFI == midPageCFI)
        let generic = ledger.record(
            .display(target: midPageCFI), purpose: .userNavigation, userInitiated: true, targetOrigin: .nativeGenerated)
        let genericResult = try #require(
            ledger.verify(try relocation(generic, cause: "commandResult", target: midPageCFI)))
        #expect(genericResult.explicitTargetCFI == nil && genericResult.containingPageTargetCFI == nil)
        for (purpose, origin) in [
            (EPUBCommandPurpose.bookNavigation, EPUBCommandTargetOrigin.nativeGenerated),
            (.userNavigation, .unqualified),
        ] {
            let denied = ledger.record(
                .display(target: midPageCFI), purpose: purpose, userInitiated: true, targetOrigin: origin)
            let result = try #require(
                ledger.verify(try relocation(denied, cause: "containingPageTarget", target: midPageCFI)))
            #expect(result.explicitTargetCFI == nil && result.containingPageTargetCFI == nil)
        }
    }
}

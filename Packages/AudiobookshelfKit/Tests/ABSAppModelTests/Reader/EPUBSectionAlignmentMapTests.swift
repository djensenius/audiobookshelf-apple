#if os(macOS)
    import ABSCore
    import ABSPlayback
    import Foundation
    import Testing

    @testable import ABSAppModel
    @testable import ABSData
    @testable import ABSDownloads

    @MainActor @Suite(.timeLimit(.minutes(1)))
    struct EPUBSectionAlignmentMapTests {
        private struct NoFetch: EbookFileFetching {
            func downloadEbook(itemID: String, fileIno: String?, to destination: URL, maxBytes: Int) async throws {
                try Data("epub".utf8).write(to: destination)
            }
        }

        private struct Harness {
            let root: URL
            let source: GenerateAccounts
            let lifecycle: SessionLifecycle
            let input: GenerateInput
            let control: FakePlaybackControl
            let current: CurrentPlayback
            let transcriptModel: SessionTranscriptModel
            let readerModel: ReaderContainerModel
            let origin: ReaderContentSource
            let receipt: EPUBSectionAlignmentMap.PreparedReceipt
            let segments: [EPUBSectionAlignmentMap.PreparedSegment]
            @MainActor func cleanUp() { readerModel.releaseFile(); try? FileManager.default.removeItem(at: root) }
        }

        private static let proseA = "The lantern glows softly across the quiet stone bridge tonight."
        private static let proseB = "Beyond the harbor bells ring clearly over dark autumn water."

        private func setup(
            fileIno: String? = "ebook-ino-1", currentTime: Double = 7.5,
            speechCues: [(String, Double, Double)] = [(proseA, 0, 1), (proseB, 1, 2)],
            segments: [EPUBSectionAlignmentMap.PreparedSegment]? = nil
        ) async throws -> Harness {
            let source = try GenerateAccounts()
            try await source.signIn()
            let connection = try #require(source.accounts.activeConnection)
            let input = try await GenerateInput(connections: source.store, connection: connection)
            let lifecycle = SessionLifecycle(source: source)
            let current = CurrentPlayback()
            let control = FakePlaybackControl()
            control.load(FakePlaybackControl.bookSession(), at: currentTime, playing: false)
            control.mediaKey = input.key
            control.timeline = PlaybackTimeline(tracks: [AudioTrack(startOffset: 7, duration: 2)], chapters: [])
            control.linksIssuedAudio = true
            current.bind(control)
            let production = SessionTranscriptGeneration(
                accounts: source.accounts, lifecycle: lifecycle, downloads: input.manager,
                testingSpeech: { _, _, _, _, sink in
                    for (text, start, end) in speechCues { try await sink(.init(text: text, start: start, end: end)) }
                })
            let transcriptModel = SessionTranscriptModel(playback: current, production: production)
            lifecycle.register(transcriptModel, stage: .progressSource)
            await lifecycle.start()
            #expect(transcriptModel.generate(for: input.key))
            await transcriptModel.waitForAttempt()
            // Follow-along admission is player-linked; generation itself remains standalone.
            #expect(await transcriptModel.linkTranscriptToCurrentPlayback(for: input.key))
            let root = FileManager.default.temporaryDirectory.appending(path: "map-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let request = EbookFileRequest(
                connectionID: connection.id, itemID: "ebook-1", fileIno: fileIno, fileExtension: "epub", version: "1")
            let ready = try #require(lifecycle.readerContentReadiness?.session)
            let origin = try #require(source.accounts.makeReaderContentSource(request: request, ready: ready))
            let readerModel = ReaderContainerModel(
                request: request, kind: .epub, loader: EbookFileLoader(directory: root, fetcher: NoFetch()),
                progress: nil, serverProgress: nil, derivedContentSource: origin)
            await readerModel.load()
            let builtSegments =
                segments ?? [
                    .init(
                        text: Self.proseA, start: 0, end: Self.proseA.utf16.count,
                        cfi: "epubcfi(/6/2!/4/2,/1:0,/1:\(Self.proseA.utf16.count))", paragraph: 0),
                    .init(
                        text: Self.proseB, start: Self.proseA.utf16.count,
                        end: Self.proseA.utf16.count + Self.proseB.utf16.count,
                        cfi: "epubcfi(/6/2!/4/4,/1:0,/1:\(Self.proseB.utf16.count))", paragraph: 1),
                ]
            let receipt = EPUBSectionAlignmentMap.PreparedReceipt(
                requestID: "req-1", rendererEpoch: 1, openGeneration: 1, locationCFI: "epubcfi(/6/2!/4/2/1:0)")
            return Harness(
                root: root, source: source, lifecycle: lifecycle, input: input, control: control, current: current,
                transcriptModel: transcriptModel, readerModel: readerModel, origin: origin,
                receipt: receipt, segments: builtSegments)
        }

        private func build(
            _ h: Harness, libraryID: String? = "ebooks", expectedPair: EPUBPairIdentity? = nil
        ) throws -> EPUBSectionAlignmentMap.AdmissionResult {
            let capture = try #require(h.transcriptModel.captureCurrentSlot())
            let pair: EPUBPairIdentity
            if let expectedPair {
                pair = expectedPair
            } else if let candidate = EPUBSectionAlignmentMap.pairCandidate(
                origin: h.origin, readerModel: h.readerModel, ebookLibraryID: libraryID,
                ebookTitle: "Ebook", transcriptModel: h.transcriptModel, capture: capture)
            {
                pair = candidate.pair
            } else {
                return .refused(.unavailable)
            }
            return EPUBSectionAlignmentMap.confirmAndBuild(
                origin: h.origin, readerModel: h.readerModel, ebookLibraryID: libraryID, ebookTitle: "Ebook",
                expectedPair: pair, transcriptModel: h.transcriptModel, capture: capture,
                receipt: h.receipt, segments: h.segments)
        }

        @Test func confirmedCurrentPairBuildsMapWithoutAlteringPausedAudioOrPersistingReuse() async throws {
            let h = try await setup(); defer { h.cleanUp() }
            let capture = try #require(h.transcriptModel.captureCurrentSlot())
            let candidate = try #require(
                EPUBSectionAlignmentMap.pairCandidate(
                    origin: h.origin, readerModel: h.readerModel, ebookLibraryID: "ebooks",
                    ebookTitle: "Ebook", transcriptModel: h.transcriptModel, capture: capture))
            #expect(candidate.audioTitle == "Generated")
            guard case .ready(let map) = try build(h, expectedPair: candidate.pair) else {
                Issue.record("Expected ready map"); return
            }
            let sessionToken = try #require(h.origin.pairingAuthority.sessionToken)
            let selectionToken = try #require(h.origin.pairingAuthority.pairing.selectionToken(for: sessionToken))
            #expect(!h.origin.pairingAuthority.pairing.hasReusableConfirmation(for: selectionToken))
            let transcript = try #require(h.transcriptModel.transcript(for: h.input.key))
            let cues = map.matchedCues(
                transcriptModel: h.transcriptModel, readerModel: h.readerModel, currentReceipt: h.receipt)
            #expect(!cues.isEmpty && map.windowCueIndices.contains(map.anchorCueIndex) && map.anchorPlaybackTime == 7.5)
            for cue in cues {
                #expect(map.windowCueIndices.contains(cue.cueIndex))
                #expect(cue.text == transcript.cues[cue.cueIndex].segment.text)
                let target = try #require(
                    map.verifiedTarget(
                        forCueIndex: cue.cueIndex, transcriptModel: h.transcriptModel,
                        readerModel: h.readerModel, currentReceipt: h.receipt))
                #expect(target.segmentCFI == h.segments[cue.startSegmentIndex].cfi && target.receipt == h.receipt)
            }
            #expect(h.control.calls.isEmpty && !h.control.isPlaybackRequested && h.control.currentTime == 7.5)
        }

        @Test func longTranscriptUsesBoundedWindowAroundCurrentMiddleCueAndIgnoresFarClippedCue() async throws {
            var cues: [(String, Double, Double)] = []
            cues.reserveCapacity(2_201)
            for index in 0..<2_200 {
                // Exact binary power-of-two step avoids IEEE-754 boundary rounding overlaps.
                let start = Double(index) / 2_048.0
                let end = Double(index + 1) / 2_048.0
                let text =
                    index == 1_100
                    ? Self.proseA
                    : index == 1_101
                        ? Self.proseB
                        : "Filler spoken passage number \(index) outside target."
                cues.append((text, start, end))
            }
            cues.append(("Unrelated clipped trailing passage far outside window.", 1.9, 3.0))
            let middleTime = 7.0 + (Double(1_100) + 0.5) / 2_048.0
            let h = try await setup(currentTime: middleTime, speechCues: cues); defer { h.cleanUp() }
            guard case .ready(let map) = try build(h) else { Issue.record("Expected bounded local window map"); return }
            let transcript = try #require(h.transcriptModel.transcript(for: h.input.key))
            #expect(map.anchorCueIndex == 1_100 && map.windowCueIndices.contains(1_100))
            #expect(map.windowCueIndices.contains(1_101) && !map.windowCueIndices.contains(2_200))
            #expect(map.windowCueIndices.count <= AlignmentWindow.maxCues)
            let windowUnits = map.windowCueIndices.reduce(0) { $0 + transcript.cues[$1].segment.text.utf16.count }
            #expect(windowUnits <= AlignmentWindow.maxTextUnits)
            let matched = map.matchedCues(
                transcriptModel: h.transcriptModel, readerModel: h.readerModel, currentReceipt: h.receipt)
            #expect(matched.map(\.cueIndex) == [1_100, 1_101])
            #expect(matched.map(\.text) == [Self.proseA, Self.proseB])
            #expect(h.control.calls.isEmpty && !h.control.isPlaybackRequested)
        }

        @Test func cueWindowSelectionEnforcesCapsGapNoSkipAndOversizeAnchor() throws {
            let timeline = PlaybackTimeline(tracks: [AudioTrack(startOffset: 0, duration: 100)], chapters: [])
            // Gap & non-finite playback time refuse with .noCurrentCue (no snapping).
            let gapped = try TimedTranscript(
                segments: [
                    .init(sourceIndex: 0, start: 0, end: 1, text: "First"),
                    .init(sourceIndex: 0, start: 5, end: 6, text: "Second"),
                ],
                timeline: timeline)
            #expect(EPUBSectionAlignmentMap.selectCueWindow(in: gapped, at: 2.5) == .failure(.noCurrentCue))
            #expect(EPUBSectionAlignmentMap.selectCueWindow(in: gapped, at: .nan) == .failure(.noCurrentCue))
            #expect(EPUBSectionAlignmentMap.selectCueWindow(in: gapped, at: .infinity) == .failure(.noCurrentCue))

            // Oversized anchor cue (> AlignmentWindow.maxCueUnits) refuses with .limitExceeded.
            let oversized = try TimedTranscript(
                segments: [
                    .init(
                        sourceIndex: 0, start: 0, end: 1,
                        text: String(repeating: "a", count: AlignmentWindow.maxCueUnits + 1))
                ],
                timeline: timeline)
            #expect(EPUBSectionAlignmentMap.selectCueWindow(in: oversized, at: 0.5) == .failure(.limitExceeded))

            // Adjacent clipped cue stops growth without skipping across it.
            let twoTrack = PlaybackTimeline(
                tracks: [AudioTrack(startOffset: 0, duration: 10), AudioTrack(startOffset: 10, duration: 10)],
                chapters: [])
            let adjacentClipped = try TimedTranscript(
                segments: [
                    .init(sourceIndex: 0, start: 0, end: 4, text: "Before anchor"),
                    .init(sourceIndex: 0, start: 4, end: 8, text: "Valid anchor"),
                    .init(sourceIndex: 0, start: 8, end: 12, text: "Clipped adjacent"),
                    .init(sourceIndex: 1, start: 1, end: 5, text: "Beyond clipped"),
                ], timeline: twoTrack)
            let clippedBoundary = EPUBSectionAlignmentMap.selectCueWindow(in: adjacentClipped, at: 5.0)
            #expect(clippedBoundary == .success(.init(anchorIndex: 1, cueIndices: 0..<2)))
            #expect(EPUBSectionAlignmentMap.selectCueWindow(in: adjacentClipped, at: 9.0) == .failure(.clippedTiming))

            // Exact maxCues ceiling (2,100 short cues -> stops at 2,048).
            let many = try TimedTranscript(
                segments: (0..<2_100).map {
                    .init(sourceIndex: 0, start: Double($0) / 32.0, end: Double($0 + 1) / 32.0, text: "cue")
                },
                timeline: timeline)
            guard case .success(let capped) = EPUBSectionAlignmentMap.selectCueWindow(in: many, at: 1_050.5 / 32.0)
            else {
                Issue.record("Expected capped window"); return
            }
            #expect(
                capped.cueIndices.count == AlignmentWindow.maxCues && capped.cueIndices.contains(capped.anchorIndex))
        }

        @Test(arguments: [
            "audioSetSwap", "transcriptCancel", "pairRevoke", "sourceRetire", "accountLogout",
            "receiptRequest", "receiptEpoch", "receiptOpen", "receiptLocation",
        ])
        func staleBindingSlotPairSourceOrReceiptWithdrawsMap(control: String) async throws {
            let h = try await setup(); defer { h.cleanUp() }
            guard case .ready(let map) = try build(h) else { Issue.record("Expected ready map"); return }
            var checkReceipt = h.receipt
            var issuedOther: TranscriptionInputOwner?
            do {
                switch control {
                case "audioSetSwap":
                    let duplicate = try await GenerateInput(
                        connections: h.source.store, connection: #require(h.source.accounts.activeConnection))
                    let other = try await duplicate.issue()
                    issuedOther = other
                    #expect(other.binding.key == h.input.key && other.binding !== h.control.loadedAudioSet)
                    h.control.loadedAudioSet = other.binding
                case "transcriptCancel": h.transcriptModel.cancel()
                case "pairRevoke": map.revoke()
                case "sourceRetire": h.origin.retire()
                case "accountLogout": _ = await h.source.logout()
                case "receiptRequest":
                    checkReceipt = .init(
                        requestID: "req-2", rendererEpoch: 1, openGeneration: 1, locationCFI: h.receipt.locationCFI)
                case "receiptEpoch":
                    checkReceipt = .init(
                        requestID: "req-1", rendererEpoch: 2, openGeneration: 1, locationCFI: h.receipt.locationCFI)
                case "receiptOpen":
                    checkReceipt = .init(
                        requestID: "req-1", rendererEpoch: 1, openGeneration: 2, locationCFI: h.receipt.locationCFI)
                default:
                    checkReceipt = .init(
                        requestID: "req-1", rendererEpoch: 1, openGeneration: 1, locationCFI: "epubcfi(/6/2!/4/4/1:0)")
                }
                #expect(
                    map.matchedCues(
                        transcriptModel: h.transcriptModel, readerModel: h.readerModel, currentReceipt: checkReceipt
                    ).isEmpty)
                #expect(
                    map.verifiedTarget(
                        forCueIndex: 0, transcriptModel: h.transcriptModel, readerModel: h.readerModel,
                        currentReceipt: checkReceipt) == nil)
            } catch {
                if let issuedOther { await issuedOther.abandonBeforeStart() }
                throw error
            }
            if let issuedOther { await issuedOther.abandonBeforeStart() }
        }

        @Test func mismatchedExpectedPairWeakCaptureAndRefusalsFailClosed() async throws {
            let h = try await setup(); defer { h.cleanUp() }
            let capture = try #require(h.transcriptModel.captureCurrentSlot())
            let candidate = try #require(
                EPUBSectionAlignmentMap.pairCandidate(
                    origin: h.origin, readerModel: h.readerModel, ebookLibraryID: "ebooks",
                    ebookTitle: "Ebook", transcriptModel: h.transcriptModel, capture: capture))
            let wrongPair = try #require(
                EPUBPairIdentity(
                    account: candidate.pair.account, ebookItem: candidate.pair.ebookItem,
                    ebookSourceID: "other-ebook-ino", audioItem: candidate.pair.audioItem,
                    audioSourceIDs: candidate.pair.audioSourceIDs))
            if case .refused(.pairRejected) = try build(h, expectedPair: wrongPair) {
            } else {
                Issue.record("Expected pairRejected for mismatched displayed pair")
            }
            let sessionToken = try #require(h.origin.pairingAuthority.sessionToken)
            #expect(h.origin.pairingAuthority.pairing.selectionToken(for: sessionToken) == nil)
            // Blank libraryID and admitted mismatched-account origin both fail closed.
            #expect(
                EPUBSectionAlignmentMap.pairCandidate(
                    origin: h.origin, readerModel: h.readerModel, ebookLibraryID: "   ",
                    ebookTitle: "Ebook", transcriptModel: h.transcriptModel, capture: capture) == nil)
            let otherFence = ActivationFence()
            otherFence.setReaderIdentity(UUID())
            let otherOrigin = ReaderContentSource(
                request: h.readerModel.request,
                account: SessionIdentity(connectionID: h.readerModel.request.connectionID, userID: "other-user"),
                activation: otherFence.readerActivation(), sessionID: 1)
            h.readerModel.bindDerivedContentSource(otherOrigin)
            #expect(h.readerModel.admitsDerivedContent(from: otherOrigin))
            #expect(
                EPUBSectionAlignmentMap.pairCandidate(
                    origin: otherOrigin, readerModel: h.readerModel, ebookLibraryID: "ebooks",
                    ebookTitle: "Ebook", transcriptModel: h.transcriptModel, capture: capture) == nil)
            // Weak capture does not retain LocalAudioSetBinding after cancel + unload.
            weak var weakAudioSet = h.control.loadedAudioSet
            #expect(weakAudioSet != nil)
            h.transcriptModel.cancel()
            h.control.loadedAudioSet = nil
            #expect(weakAudioSet == nil && !h.transcriptModel.isCurrent(capture))

            let noIno = try await setup(fileIno: nil); defer { noIno.cleanUp() }
            if case .refused(.unavailable) = try build(noIno) {
            } else {
                Issue.record("Expected missing fileIno refusal")
            }
            let short = try await setup(speechCues: [("short cue", 0, 1)]); defer { short.cleanUp() }
            if case .refused(.noReliableAnchor) = try build(short) {
            } else {
                Issue.record("Expected noReliableAnchor refusal")
            }
            let clipped = try await setup(speechCues: [(Self.proseA, 0, 3)]); defer { clipped.cleanUp() }
            if case .refused(.clippedTiming) = try build(clipped) {
            } else {
                Issue.record("Expected clippedTiming refusal")
            }
            let blockA = "one two three four five six seven eight"
            let blockB = "nine ten eleven twelve thirteen fourteen fifteen sixteen"
            let crossing: [EPUBSectionAlignmentMap.PreparedSegment] = [
                .init(
                    text: blockA, start: 0, end: blockA.utf16.count, cfi: "epubcfi(/6/2!/4/2,/1:0,/1:39)", paragraph: 0),
                .init(
                    text: blockB, start: blockA.utf16.count, end: blockA.utf16.count + blockB.utf16.count,
                    cfi: "epubcfi(/6/2!/4/4,/1:0,/1:56)", paragraph: 1),
            ]
            let crossed = try await setup(speechCues: [(blockB, 0, 1), (blockA, 1, 2)], segments: crossing);
            defer { crossed.cleanUp() }
            if case .refused(.ambiguous) = try build(crossed) {} else { Issue.record("Expected ambiguous refusal") }
        }

        @Test func captureBoundSeekMovesPausedAudioOnceWithoutProgressOrRetry() async throws {
            let h = try await setup(); defer { h.cleanUp() }
            guard case .ready(let map) = try build(h) else { Issue.record("Expected ready map"); return }
            let cues = map.matchedCues(
                transcriptModel: h.transcriptModel, readerModel: h.readerModel, currentReceipt: h.receipt)
            let cue = try #require(cues.first { $0.cueIndex == 1 })
            let target = try #require(
                map.verifiedTarget(
                    forCueIndex: cue.cueIndex, transcriptModel: h.transcriptModel,
                    readerModel: h.readerModel, currentReceipt: h.receipt))
            let capture = try #require(
                map.currentOriginalCapture(
                    for: target, transcriptModel: h.transcriptModel,
                    readerModel: h.readerModel, currentReceipt: h.receipt))
            let readerLocation = h.readerModel.location
            let readerProgress = h.readerModel.progress
            #expect(await h.transcriptModel.userRead(cueIndex: target.cueIndex, for: capture))
            #expect(h.control.calls == [.seek(cue.startTime)])
            #expect(!h.control.isPlaybackRequested && !h.control.isPlaying && h.control.currentTime == cue.startTime)
            #expect(h.readerModel.location == readerLocation && h.readerModel.progress == readerProgress)
            // Superseded seek performs no retry, never restores play, and leaves paused time unchanged.
            h.control.seeksLand = false
            #expect(await h.transcriptModel.userRead(cueIndex: 0, for: capture))
            #expect(h.control.calls == [.seek(cue.startTime), .seek(7.0)])
            #expect(!h.control.isPlaybackRequested && !h.control.isPlaying && h.control.currentTime == cue.startTime)
            #expect(!(await h.transcriptModel.userRead(cueIndex: 99, for: capture)))
            #expect(h.control.calls == [.seek(cue.startTime), .seek(7.0)])
        }

        @Test func extractedPassageQuoteUsesActualSegmentsBoundsLengthAndHidesOnSourceDenial() async throws {
            let longWords = (1...45).map { "passage\($0)" }.joined(separator: " ")
            let parts: [(String, String, Int)] = [
                ("The lantern 😀 ", "epubcfi(/6/2!/4/2,/1:0,/1:15)", 0),
                ("glows softly — cafe\u{301},", "epubcfi(/6/2!/4/2/2,/1:0,/1:21)", 0),
                (" across the quiet stone bridge tonight!", "epubcfi(/6/2!/4/2,/3:0,/3:39)", 0),
                (longWords, "epubcfi(/6/2!/4/4,/1:0,/1:\(longWords.utf16.count))", 1),
            ]
            var offset = 0
            let segments: [EPUBSectionAlignmentMap.PreparedSegment] = parts.map { text, cfi, paragraph in
                let start = offset
                offset += text.utf16.count
                return .init(text: text, start: start, end: offset, cfi: cfi, paragraph: paragraph)
            }
            let transcriptText = "the lantern glows softly café across the quiet stone bridge tonight"
            let h = try await setup(
                speechCues: [(transcriptText, 0, 1), (longWords, 1, 2)], segments: segments)
            defer { h.cleanUp() }
            guard case .ready(let map) = try build(h) else { Issue.record("Expected ready map"); return }
            let cues = map.matchedCues(
                transcriptModel: h.transcriptModel, readerModel: h.readerModel, currentReceipt: h.receipt)
            #expect(cues.count == 2)
            let expectedQuote = "The lantern 😀 glows softly — cafe\u{301}, across the quiet stone bridge tonight"
            #expect(cues[0].text == transcriptText && cues[0].passageQuote != cues[0].text)
            #expect(cues[0].passageQuote.utf16.elementsEqual(expectedQuote.utf16))
            #expect(cues[1].passageQuote.utf16.count <= EPUBSectionAlignmentMap.maxPassageQuoteUTF16)
            #expect(cues[1].passageQuote.hasSuffix("…") && cues[1].passageQuote.utf16.count < longWords.utf16.count)
            h.origin.retire()
            #expect(
                map.matchedCues(
                    transcriptModel: h.transcriptModel, readerModel: h.readerModel, currentReceipt: h.receipt
                ).isEmpty)
        }

        @Test(arguments: [
            "regenerateSlot", "keyChange", "rebindControl", "startGeneration",
            "audioSetSwap", "sourceRetire", "pairRevoke", "accountLogout",
        ])
        func captureGenerationKeySlotRebindSourcePairAndAccountDenialsRefuseSeek(control: String) async throws {
            let h = try await setup(); defer { h.cleanUp() }
            guard case .ready(let map) = try build(h) else { Issue.record("Expected ready map"); return }
            let target = try #require(
                map.verifiedTarget(
                    forCueIndex: 1, transcriptModel: h.transcriptModel,
                    readerModel: h.readerModel, currentReceipt: h.receipt))
            let capture = try #require(
                map.currentOriginalCapture(
                    for: target, transcriptModel: h.transcriptModel,
                    readerModel: h.readerModel, currentReceipt: h.receipt))
            var issuedOther: TranscriptionInputOwner?
            do {
                switch control {
                case "regenerateSlot":
                    h.transcriptModel.cancel()
                    h.control.loadedAudioSet = nil
                    try await h.input.storage.retryCleanup()
                    #expect(h.transcriptModel.generate(for: h.input.key))
                    await h.transcriptModel.waitForAttempt()
                    #expect(h.transcriptModel.transcript(for: h.input.key) != nil)
                case "keyChange":
                    h.control.mediaKey = MediaKey(
                        serverConnectionID: h.input.key.serverConnectionID, libraryItemId: "other-item")
                case "rebindControl":
                    let other = FakePlaybackControl()
                    other.load(FakePlaybackControl.bookSession(), at: 7.5, playing: false)
                    other.mediaKey = h.input.key
                    other.timeline = h.control.timeline
                    other.loadedAudioSet = h.control.loadedAudioSet
                    h.current.bind(other)
                case "startGeneration": h.control.startGeneration += 1
                case "audioSetSwap":
                    let duplicate = try await GenerateInput(
                        connections: h.source.store, connection: #require(h.source.accounts.activeConnection))
                    let other = try await duplicate.issue()
                    issuedOther = other
                    h.control.loadedAudioSet = other.binding
                case "sourceRetire": h.origin.retire()
                case "pairRevoke": map.revoke()
                default: _ = await h.source.logout()
                }
                #expect(
                    map.currentOriginalCapture(
                        for: target, transcriptModel: h.transcriptModel,
                        readerModel: h.readerModel, currentReceipt: h.receipt) == nil)
                if control != "sourceRetire" && control != "pairRevoke" {
                    #expect(!(await h.transcriptModel.userRead(cueIndex: target.cueIndex, for: capture)))
                }
                #expect(h.control.calls.isEmpty)
            } catch {
                if let issuedOther { await issuedOther.abandonBeforeStart() }
                throw error
            }
            if let issuedOther { await issuedOther.abandonBeforeStart() }
        }
    }
#endif

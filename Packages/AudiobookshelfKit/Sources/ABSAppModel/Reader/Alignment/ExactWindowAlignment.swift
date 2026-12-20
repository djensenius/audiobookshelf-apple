/// Structural refusals only. Repeated seeds alone are diagnostic, not an ambiguous outcome.
enum ExactAlignmentRejection: Error, Sendable, Equatable {
    case invalidWindow, invalidTiming, clippedTiming, limitExceeded, noReliableAnchor, ambiguous
}

/// Fixed counts, not confidence, probabilities, measured accuracy or edition evidence.
struct ExactAlignmentDiagnostics: Sendable, Equatable {
    var workUnits = 0
    /// Section seed positions present in both inputs but nonunique in either; not distinct seed keys.
    var ambiguousSeeds = 0
    /// Maximal blocks before the minimum-length filter; cap refusal may report cap + 1.
    var rawBlocks = 0
    /// Tokens in kept blocks, including partial cues that produce no span.
    var matchedTokens = 0
    var keptBlocks = 0
    /// Chosen blocks dropped by an unchosen block's equal-or-longer overlap or crossing.
    var droppedConflicts = 0
}

/// Coarse historical whole-cue intervals only: never word timing or sub-cue interpolation.
/// Equal normalized keys can describe the wrong window, edition or recording. These values are internal,
/// nonpersistent proposals, not live CFI/DOM proof and not authority to highlight or seek.
struct ExactWindowAlignment: Sendable {
    enum Outcome: Sendable, Equatable {
        case aligned
        case rejected(ExactAlignmentRejection)
    }

    struct Span: Sendable, Equatable {
        let cueIndex: Int
        let sourceIndex: Int
        let start: Double
        let end: Double
        let sectionUTF16: Range<Int>
        let startEndpoint: AlignmentSection.Endpoint
        let endEndpoint: AlignmentSection.Endpoint
    }

    let outcome: Outcome
    let spans: [Span]
    let diagnostics: ExactAlignmentDiagnostics
    private let section: AlignmentSection

    /// Unchecked internal assembly seam for historical proposals, not an authority or current capability.
    /// Precondition for non-rejected input: spans are sorted and nonoverlapping in both global time and
    /// section UTF-16, with endpoints validated against this section. The matcher establishes these invariants.
    /// Later live authority must trust only matcher-derived values behind an installed-origin wrapper;
    /// calling this initializer does not establish that origin or authorize current use.
    init(
        section: AlignmentSection, spans: [Span], diagnostics: ExactAlignmentDiagnostics,
        rejection: ExactAlignmentRejection?
    ) {
        self.section = section
        self.spans = rejection == nil ? spans : []
        self.diagnostics = diagnostics
        self.outcome = rejection.map(Outcome.rejected) ?? .aligned
    }

    /// Half-open time lookup; silence, tokenless cues, omitted partial cues and non-finite times never snap.
    func span(at time: Double) -> Span? {
        guard time.isFinite else { return nil }
        let index = insertionPoint { spans[$0].start <= time } - 1
        guard index >= 0, time < spans[index].end else { return nil }
        return spans[index]
    }

    /// A caret addresses the unit following it. An upper bound belongs to the next span, or to nothing.
    func span(atGlobalUTF16 offset: Int) -> Span? {
        guard section.startEndpoint(atGlobalOffset: offset) != nil, section.isCharacterBoundary(offset) else {
            return nil
        }
        let index = insertionPoint { spans[$0].sectionUTF16.lowerBound <= offset } - 1
        guard index >= 0, spans[index].sectionUTF16.contains(offset) else { return nil }
        return spans[index]
    }

    func span(at endpoint: AlignmentSection.Endpoint) -> Span? {
        guard let offset = section.globalOffset(ofStart: endpoint) else { return nil }
        return span(atGlobalUTF16: offset)
    }

    /// Anchors stay opaque and byte-exact. This does not resolve or validate an anchor against a current DOM.
    func span(anchor: String, utf16Offset: Int) -> Span? {
        guard let index = section.segments.firstIndex(where: { $0.anchor.utf8.elementsEqual(anchor.utf8) }) else {
            return nil
        }
        return span(at: AlignmentSection.Endpoint(segmentIndex: index, utf16Offset: utf16Offset))
    }

    private func insertionPoint(_ precedes: (Int) -> Bool) -> Int {
        var low = 0
        var high = spans.count
        while low < high {
            let middle = low + (high - low) / 2
            if precedes(middle) { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

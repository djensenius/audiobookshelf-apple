/// Exact normalized matching within two supplied bounded inputs; no source-identity or current-use authority.
/// Defaults are conservative UNMEASURED engineering limits, not quality thresholds or a short-text UX policy.
/// No full-book or m×n DP: only O(b²) chain DP over at most 1,024 raw blocks, followed by O(b²) conflicts.
/// Dictionaries are lookup-only: ordered input scans and position-sorted arrays determine every output and tie.
/// Each chosen K is dropped if any unchosen block of at least eight tokens and length >= K overlaps either
/// token axis or crosses its monotone order. Thus equal crossing alternatives both disappear, not an arbitrary
/// winner. Only that conflict rule can produce `.ambiguous`; repeated seeds alone cannot.
enum ExactWindowMatcher {
    static let seedLength = 4
    static let minimumBlock = 8
    static let maxRawBlocks = 1_024
    static let maxWorkUnits = 8_000_000

    /// Tests may reduce the budget, never raise the production ceiling.
    struct Budget: Sendable {
        let workUnits: Int
        init(workUnits: Int = ExactWindowMatcher.maxWorkUnits) {
            self.workUnits = min(max(workUnits, 0), ExactWindowMatcher.maxWorkUnits)
        }
    }

    private struct Seed: Sendable, Hashable {
        let a: Int
        let b: Int
        let c: Int
        let d: Int
    }

    private struct Occurrence: Sendable {
        var count: Int
        let position: Int
    }

    private struct Block: Sendable {
        let section: Range<Int>
        let cues: Range<Int>
        var length: Int { section.count }
    }

    private struct Meter: Sendable {
        let limit: Int
        var diagnostics = ExactAlignmentDiagnostics()
        mutating func charge(_ units: Int = 1) throws(ExactAlignmentRejection) {
            guard units <= limit - diagnostics.workUnits else { throw .limitExceeded }
            diagnostics.workUnits += units
        }
    }

    static func align(
        section: AlignmentSection, window: AlignmentWindow, budget: Budget = Budget()
    ) -> ExactWindowAlignment {
        var meter = Meter(limit: budget.workUnits)
        do throws(ExactAlignmentRejection) {
            let sectionTokens = try tokenize(section, meter: &meter)
            var cueTokens: [AlignmentToken] = []
            var cueRanges: [Range<Int>] = []
            // Retained word-key units across the window; temporary computed keys (including overlong-key
            // barriers) also obey the unchanged tokenizer's per-input cap before each cue returns.
            var retainedKeyUnits = 0
            for cue in window.cues {
                try meter.charge()
                let start = cueTokens.count
                if !cue.text.isEmpty {
                    // Reserve before creating the temporary section, normalizing or creating any tokens.
                    try meter.charge(cue.utf16Count * 4)
                    let input: AlignmentSection
                    do {
                        input = try AlignmentSection(segments: [.init(text: cue.text, anchor: "cue", paragraph: 0)])
                    } catch { throw .limitExceeded }
                    let tokens = try tokenize(input, meter: &meter)
                    guard tokens.count <= AlignmentTokenizer.maxTokens - cueTokens.count else { throw .limitExceeded }
                    for token in tokens {
                        try meter.charge()
                        if case .word(let key) = token.kind {
                            retainedKeyUnits += key.utf16.count
                            guard retainedKeyUnits <= AlignmentTokenizer.maxTotalKeyUnits else { throw .limitExceeded }
                        }
                        cueTokens.append(token)
                    }
                }
                cueRanges.append(start..<cueTokens.count)
            }
            var interned: [String: Int] = [:]
            let left = try identifiers(sectionTokens, interned: &interned, meter: &meter)
            let right = try identifiers(cueTokens, interned: &interned, meter: &meter)
            let leftSeeds = try occurrences(left, meter: &meter)
            let rightSeeds = try occurrences(right, meter: &meter)
            var blocks: [Block] = []
            // Scanning section positions also orders positions on each diagonal. A maximal block's end
            // covers every later seed on that diagonal until that end; no repeated expansion there.
            var coveredEnd: [Int: Int] = [:]
            if left.count >= seedLength {
                for position in 0...(left.count - seedLength) {
                    try meter.charge()
                    guard let seed = seed(at: position, in: left), let lhs = leftSeeds[seed], let rhs = rightSeeds[seed]
                    else { continue }
                    guard lhs.count == 1, rhs.count == 1 else {
                        meter.diagnostics.ambiguousSeeds += 1
                        continue
                    }
                    let diagonal = rhs.position - position
                    if position < (coveredEnd[diagonal] ?? 0) { continue }
                    var start = position
                    var otherStart = rhs.position
                    while start > 0, otherStart > 0 {
                        try meter.charge()  // Includes unsuccessful comparisons, not just successful extensions.
                        guard left[start - 1] >= 0, left[start - 1] == right[otherStart - 1] else { break }
                        start -= 1
                        otherStart -= 1
                    }
                    var end = position + seedLength
                    var otherEnd = rhs.position + seedLength
                    while end < left.count, otherEnd < right.count {
                        try meter.charge()
                        guard left[end] >= 0, left[end] == right[otherEnd] else { break }
                        end += 1
                        otherEnd += 1
                    }
                    coveredEnd[diagonal] = end
                    meter.diagnostics.rawBlocks += 1
                    // RAW cap is checked before retaining even a short block, before the length filter.
                    guard meter.diagnostics.rawBlocks <= maxRawBlocks else { throw .limitExceeded }
                    blocks.append(Block(section: start..<end, cues: otherStart..<otherEnd))
                }
            }
            try meter.charge(blocks.count)
            blocks = blocks.filter { $0.length >= minimumBlock }.sorted {
                if $0.section.lowerBound != $1.section.lowerBound {
                    return $0.section.lowerBound < $1.section.lowerBound
                }
                if $0.cues.lowerBound != $1.cues.lowerBound { return $0.cues.lowerBound < $1.cues.lowerBound }
                return $0.length > $1.length
            }
            let chosen = try chain(blocks, meter: &meter)
            var kept: [Block] = []
            var isChosen = Array(repeating: false, count: blocks.count)
            for index in chosen { isChosen[index] = true }
            for index in chosen {
                let block = blocks[index]
                var conflict = false
                for otherIndex in blocks.indices {
                    try meter.charge()
                    if isChosen[otherIndex] { continue }
                    let other = blocks[otherIndex]
                    if other.length >= block.length, conflicts(block, other) { conflict = true }
                }
                if conflict { meter.diagnostics.droppedConflicts += 1 } else { kept.append(block) }
            }
            meter.diagnostics.keptBlocks = kept.count
            meter.diagnostics.matchedTokens = kept.reduce(0) { $0 + $1.length }
            var spans: [ExactWindowAlignment.Span] = []
            for block in kept {
                for (index, range) in cueRanges.enumerated() {
                    try meter.charge()
                    guard !range.isEmpty, range.lowerBound >= block.cues.lowerBound,
                        range.upperBound <= block.cues.upperBound
                    else { continue }
                    let lower = block.section.lowerBound + range.lowerBound - block.cues.lowerBound
                    let upper = lower + range.count
                    let offsets =
                        sectionTokens[lower].utf16Range.lowerBound..<sectionTokens[upper - 1].utf16Range.upperBound
                    // Never extend or snap a grapheme-splitting span. Both endpoint round trips are checked.
                    guard section.isCharacterBoundary(offsets.lowerBound),
                        section.isCharacterBoundary(offsets.upperBound),
                        let start = section.startEndpoint(atGlobalOffset: offsets.lowerBound),
                        let end = section.endEndpoint(atGlobalOffset: offsets.upperBound),
                        section.globalOffset(ofStart: start) == offsets.lowerBound,
                        section.globalOffset(ofEnd: end) == offsets.upperBound
                    else { continue }
                    let cue = window.cues[index]
                    spans.append(
                        .init(
                            cueIndex: cue.cueIndex, sourceIndex: cue.sourceIndex, start: cue.start, end: cue.end,
                            sectionUTF16: offsets, startEndpoint: start, endEndpoint: end))
                }
            }
            let rejection: ExactAlignmentRejection? =
                spans.isEmpty
                ? (meter.diagnostics.droppedConflicts > 0 ? .ambiguous : .noReliableAnchor) : nil
            return ExactWindowAlignment(
                section: section, spans: spans, diagnostics: meter.diagnostics, rejection: rejection)
        } catch {
            return ExactWindowAlignment(section: section, spans: [], diagnostics: meter.diagnostics, rejection: error)
        }
    }

    private static func tokenize(
        _ section: AlignmentSection, meter: inout Meter
    ) throws(ExactAlignmentRejection) -> [AlignmentToken] {
        // Prepay per original UTF-16 unit before calling the unchanged lower layer: two scanning credits,
        // one token-creation credit and one normalization-invocation credit. Tokens and normalization calls
        // cannot outnumber original units. Expanded key units are separately charged when interning below.
        // Credits are not CPU cycles: Foundation internals retain the lower layer's fixed expansion caps.
        try meter.charge(section.utf16Count * 4)
        do { return try AlignmentTokenizer.tokens(in: section) } catch { throw .limitExceeded }
    }

    private static func identifiers(
        _ tokens: [AlignmentToken], interned: inout [String: Int], meter: inout Meter
    ) throws(ExactAlignmentRejection) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(tokens.count)
        for token in tokens {
            try meter.charge()
            switch token.kind {
            case .barrier: result.append(-1)  // Barriers never seed or expand, including against each other.
            case .word(let key):
                try meter.charge(key.utf16.count)
                if let identifier = interned[key] {
                    result.append(identifier)
                } else {
                    let identifier = interned.count
                    interned[key] = identifier
                    result.append(identifier)
                }
            }
        }
        return result
    }

    private static func seed(at index: Int, in tokens: [Int]) -> Seed? {
        guard tokens[index] >= 0, tokens[index + 1] >= 0, tokens[index + 2] >= 0, tokens[index + 3] >= 0 else {
            return nil
        }
        return Seed(a: tokens[index], b: tokens[index + 1], c: tokens[index + 2], d: tokens[index + 3])
    }

    private static func occurrences(
        _ tokens: [Int], meter: inout Meter
    ) throws(ExactAlignmentRejection) -> [Seed: Occurrence] {
        var result: [Seed: Occurrence] = [:]
        if tokens.count < seedLength { return result }
        for index in 0...(tokens.count - seedLength) {
            try meter.charge()
            guard let key = seed(at: index, in: tokens) else { continue }
            if var existing = result[key] {
                existing.count += 1
                result[key] = existing
            } else {
                result[key] = Occurrence(count: 1, position: index)
            }
        }
        return result
    }

    private static func chain(_ blocks: [Block], meter: inout Meter) throws(ExactAlignmentRejection) -> [Int] {
        try meter.charge(blocks.count)
        var scores = blocks.map(\.length)
        var previous = Array<Int?>(repeating: nil, count: blocks.count)
        var best: Int?
        for index in blocks.indices {
            try meter.charge()
            for earlier in 0..<index {
                try meter.charge()
                guard blocks[earlier].section.upperBound <= blocks[index].section.lowerBound,
                    blocks[earlier].cues.upperBound <= blocks[index].cues.lowerBound
                else { continue }
                let score = scores[earlier] + blocks[index].length
                // Equal scores keep the earlier position-sorted predecessor, never a hash-order choice.
                if score > scores[index] { scores[index] = score; previous[index] = earlier }
            }
            if best == nil || scores[index] > scores[best!] { best = index }
        }
        var result: [Int] = []
        while let index = best {
            try meter.charge()
            result.append(index)
            best = previous[index]
        }
        return Array(result.reversed())
    }

    private static func conflicts(_ left: Block, _ right: Block) -> Bool {
        if left.section.overlaps(right.section) || left.cues.overlaps(right.cues) { return true }
        return (left.section.lowerBound < right.section.lowerBound) != (left.cues.lowerBound < right.cues.lowerBound)
    }
}

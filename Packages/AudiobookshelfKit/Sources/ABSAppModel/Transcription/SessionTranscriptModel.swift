import ABSCore
import ABSData
import ABSPlayback
import Foundation
import Observation
import Synchronization

/// First request wins; the mutex protects metadata only, never stream or Task operations.
private final class TranscriptCancellationMailbox: Sendable {
    enum Request: Sendable { case cancel, finish }
    let events = AsyncStream<Request>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let firstRequest = Mutex<Request?>(nil)

    func request(_ request: Request) {
        let accepted = firstRequest.withLock { first in
            guard first == nil else { return false }
            first = request
            return true
        }
        guard accepted else { return }
        events.continuation.yield(request)
        events.continuation.finish()
    }
}

/// All joins touching the engine or its arbitrary cancellation handlers stay off MainActor.
private final class TranscriptOwnedAttempt: Sendable {
    typealias Outcome = Result<TimedTranscript, any Error>
    let mailbox: TranscriptCancellationMailbox
    let completion: AsyncStream<Outcome>
    let worker: Task<Outcome, Never>
    let listener: Task<Void, Never>
    let drain: Task<Void, Never>

    init(engine: @escaping SessionTranscriptModel.Engine, timeline: PlaybackTimeline) {
        let mailbox = TranscriptCancellationMailbox()
        self.mailbox = mailbox
        let completed = AsyncStream<Outcome>.makeStream(bufferingPolicy: .bufferingNewest(1))
        completion = completed.stream
        let worker = Task.detached { () -> Outcome in
            do {
                var buffer = try await engine(timeline)
                return .success(try buffer.finish(timeline: timeline))
            } catch {
                return .failure(error)
            }
        }
        self.worker = worker
        let listener = Task.detached {
            for await request in mailbox.events.stream {
                if case .cancel = request { worker.cancel() }
            }
        }
        self.listener = listener
        drain = Task.detached {
            let outcome = await worker.value
            // A finish request is safe only after the worker returned; never overwrite cancel.
            mailbox.request(.finish)
            await listener.value
            completed.continuation.yield(outcome)
            completed.continuation.finish()
        }
    }
}

/// One foreground attempt and one session-memory slot. Production has no engine in this slice.
/// Lifecycle fencing is NOT credential admission: enabling Generate requires AccountManager
/// admission, a live player-source binding and an admitted private input owner first.
@MainActor @Observable
public final class SessionTranscriptModel: SessionParticipant {
    public struct ParagraphID: Hashable, Sendable {
        public let generation: UInt64
        public let cueIndex: Int

        public init(generation: UInt64, cueIndex: Int) {
            self.generation = generation
            self.cueIndex = cueIndex
        }
    }

    public enum ScrollPhase: Sendable, Equatable { case idle, tracking, interacting, decelerating, animating }
    public private(set) var generation: UInt64 = 0
    public private(set) var isBusy = false
    public private(set) var failed = false
    public var isAvailable: Bool { engine != nil }

    typealias Engine = @Sendable (PlaybackTimeline) async throws -> SessionTranscriptBuffer

    private struct Session: Equatable {
        let identity: SessionIdentity
        let id: UInt64
        let activation = UUID()
    }

    private struct Binding {
        let control: any PlayerPlaybackControlling
        let bindingGeneration: Int
        let startGeneration: Int
        let key: MediaKey
        let timeline: PlaybackTimeline
    }

    private struct Slot {
        let session: Session
        let binding: Binding
        let generation: UInt64
        let transcript: TimedTranscript
        let paragraphIDs: [ParagraphID]
    }

    private let playback: CurrentPlayback
    private let engine: Engine?
    private var session: Session?
    private var slot: Slot?
    private var lastSought: ParagraphID?
    @ObservationIgnored private var attempt: TranscriptOwnedAttempt?
    @ObservationIgnored private var join: Task<Void, Never>?

    /// No production caller can supply generated text or enable transcription yet.
    public init(playback: CurrentPlayback) {
        self.playback = playback
        engine = nil
    }

    init(playback: CurrentPlayback, engine: @escaping Engine) {
        self.playback = playback
        self.engine = engine
    }

    public func sessionDidStart(_ context: SessionContext) async {
        cancel()
        session = Session(identity: context.identity, id: context.sessionID)
    }

    public func sessionWillEnd(_ reason: SessionEndReason) async {
        // Hide and invalidate before any suspension; never invoke arbitrary cancel handlers here.
        session = nil
        cancel()
    }

    public func handle(scenePhase: SessionScenePhase) {
        guard scenePhase == .background, isBusy else { return }
        cancel()
    }

    public func cancel() {
        generation &+= 1
        slot = nil
        lastSought = nil
        failed = false
        // Never touch engine Task status locks on MainActor, including via await registration.
        attempt?.mailbox.request(.cancel)
    }

    @discardableResult public func generate(for key: MediaKey) -> Bool {
        guard let engine, !isBusy, let session,
            session.identity.connectionID == key.serverConnectionID,
            let binding = capture(key: key)
        else { return false }
        cancel()
        let token = generation
        isBusy = true
        let attempt = TranscriptOwnedAttempt(engine: engine, timeline: binding.timeline)
        self.attempt = attempt
        let completion = attempt.completion
        join = Task { [weak self] in
            var events = completion.makeAsyncIterator()
            guard let outcome = await events.next(), let self else { return }
            if self.generation == token, self.session == session, self.matches(binding) {
                switch outcome {
                case .success(let transcript):
                    let paragraphIDs = transcript.cues.indices.map {
                        ParagraphID(generation: token, cueIndex: $0)
                    }
                    self.slot = Slot(
                        session: session, binding: binding, generation: token,
                        transcript: transcript, paragraphIDs: paragraphIDs)
                case .failure:
                    self.failed = true
                }
            }
            self.attempt = nil
            self.join = nil
            self.isBusy = false
        }
        return true
    }

    func waitForAttempt() async { await join?.value }

    /// Opening another book never retires the completed slot. These are gated reads, not authority
    /// to reuse historical text with a newly bound player or a different arrangement.
    public func transcript(for key: MediaKey) -> TimedTranscript? {
        validSlot(key: key)?.transcript
    }

    public func currentParagraph(for key: MediaKey) -> ParagraphID? {
        guard let slot = validSlot(key: key),
            let cue = slot.transcript.cue(at: playback.currentTime),
            let index = slot.transcript.cues.firstIndex(where: { $0.start == cue.start })
        else { return nil }
        return slot.paragraphIDs[index]
    }

    public func paragraphIDs(for key: MediaKey) -> [ParagraphID] {
        validSlot(key: key)?.paragraphIDs ?? []
    }

    public func paragraphID(at index: Int, for key: MediaKey) -> ParagraphID? {
        guard let slot = validSlot(key: key), slot.paragraphIDs.indices.contains(index) else { return nil }
        return slot.paragraphIDs[index]
    }

    public func scrollSettled(
        from old: ScrollPhase, to new: ScrollPhase, top: ParagraphID?, linked: Bool, key: MediaKey
    ) async {
        guard linked, new == .idle, old == .interacting || old == .decelerating,
            let top, lastSought != top
        else { return }
        await seekParagraph(top, for: key)
    }

    /// Explicit paragraph taps always seek, including repeat taps to re-listen.
    /// Audio following, opening, restoring and layout never manufacture a tap.
    public func userRead(_ id: ParagraphID, for key: MediaKey) async {
        await seekParagraph(id, for: key)
    }

    private func seekParagraph(_ id: ParagraphID, for key: MediaKey) async {
        guard let slot = validSlot(key: key), id.generation == slot.generation,
            slot.transcript.cues.indices.contains(id.cueIndex)
        else { return }
        let target = slot.transcript.cues[id.cueIndex].start
        // Same MainActor turn as the await; call the CAPTURED control, never the forwarding facade.
        guard matches(slot.binding) else { return }
        lastSought = id
        _ = await slot.binding.control.seek(to: target)
        // Nil means superseded. No retry, playback-intent restoration or separate progress write.
    }

    private func validSlot(key: MediaKey) -> Slot? {
        guard let slot, slot.session == session, slot.generation == generation,
            slot.binding.key == key, matches(slot.binding)
        else { return nil }
        return slot
    }

    private func capture(key: MediaKey) -> Binding? {
        guard playback.phase == .loaded, playback.mediaKey == key,
            let control = playback.current, let timeline = playback.timeline
        else { return nil }
        return Binding(
            control: control, bindingGeneration: playback.bindingGeneration,
            startGeneration: playback.startGeneration, key: key, timeline: timeline)
    }

    private func matches(_ binding: Binding) -> Bool {
        playback.current === binding.control && playback.bindingGeneration == binding.bindingGeneration
            && playback.startGeneration == binding.startGeneration && playback.mediaKey == binding.key
            && playback.timeline == binding.timeline && playback.phase == .loaded
    }
}

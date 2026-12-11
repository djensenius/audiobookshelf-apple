import Foundation
import Synchronization
import Testing

@testable import ABSAppModel

@Suite(.timeLimit(.minutes(1)))
struct TranscriptChunkHandoffTests {
    private enum Failure: Error, Equatable {
        case producer, writer, later
    }

    @Test func inlineReceiverDeliveryDoesNotHoldLock() async throws {
        let handoff = try TranscriptChunkHandoff(maximumBytes: 1)
        let executor = HandoffInlineExecutor()
        let consumer = Task(executorPreference: executor) {
            let delivery = try await handoff.receive()
            return (delivery, handoff.isStateLockAvailable)
        }
        try await waitForReceiver(handoff)
        let producer = Task { try await handoff.send(Data([1])) }
        let (received, available) = try await consumer.value
        #expect(available)
        let delivery = try #require(received)
        try handoff.acknowledge(delivery)
        try await producer.value
    }

    @Test func inlineSenderAcknowledgementDoesNotHoldLock() async throws {
        let handoff = try TranscriptChunkHandoff(maximumBytes: 1)
        let executor = HandoffInlineExecutor()
        let producer = Task(executorPreference: executor) {
            try await handoff.send(Data([1]))
            return handoff.isStateLockAvailable
        }
        let delivery = try #require(try await handoff.receive())
        try handoff.acknowledge(delivery)
        #expect(try await producer.value)
    }

    @Test func inlineReceiverTerminalDoesNotHoldLock() async throws {
        let executor = HandoffInlineExecutor()
        let finished = try TranscriptChunkHandoff(maximumBytes: 1)
        let onFinish = Task(executorPreference: executor) {
            let delivery = try await finished.receive()
            return (delivery, finished.isStateLockAvailable)
        }
        try await waitForReceiver(finished)
        try finished.finish()
        let (delivery, finishAvailable) = try await onFinish.value
        #expect(delivery == nil)
        #expect(finishAvailable)

        let failed = try TranscriptChunkHandoff(maximumBytes: 1)
        let onFailure = Task(executorPreference: executor) {
            do {
                _ = try await failed.receive()
                return (false, failed.isStateLockAvailable)
            } catch {
                return (error as? Failure == .producer, failed.isStateLockAvailable)
            }
        }
        try await waitForReceiver(failed)
        #expect(failed.fail(Failure.producer))
        let (failureCorrect, failureAvailable) = await onFailure.value
        #expect(failureCorrect)
        #expect(failureAvailable)

        let cancelled = try TranscriptChunkHandoff(maximumBytes: 1)
        let onCancellation = Task(executorPreference: executor) {
            do {
                _ = try await cancelled.receive()
                return (false, cancelled.isStateLockAvailable)
            } catch {
                return (error is CancellationError, cancelled.isStateLockAvailable)
            }
        }
        try await waitForReceiver(cancelled)
        onCancellation.cancel()
        let (cancellationCorrect, cancellationAvailable) = await onCancellation.value
        #expect(cancellationCorrect)
        #expect(cancellationAvailable)
    }

    @Test func inlineSenderTerminalDoesNotHoldLock() async throws {
        let executor = HandoffInlineExecutor()
        let failed = try TranscriptChunkHandoff(maximumBytes: 1)
        let onFailure = Task(executorPreference: executor) {
            do {
                try await failed.send(Data([1]))
                return (false, failed.isStateLockAvailable)
            } catch {
                return (error as? Failure == .writer, failed.isStateLockAvailable)
            }
        }
        while !failed.hasBufferedChunk {
            try Task.checkCancellation()
            await Task.yield()
        }
        #expect(failed.fail(Failure.writer))
        let (failureCorrect, failureAvailable) = await onFailure.value
        #expect(failureCorrect)
        #expect(failureAvailable)

        let cancelled = try TranscriptChunkHandoff(maximumBytes: 1)
        let onCancellation = Task(executorPreference: executor) {
            do {
                try await cancelled.send(Data([1]))
                return (false, cancelled.isStateLockAvailable)
            } catch {
                return (error is CancellationError, cancelled.isStateLockAvailable)
            }
        }
        while !cancelled.hasBufferedChunk {
            try Task.checkCancellation()
            await Task.yield()
        }
        onCancellation.cancel()
        let (cancellationCorrect, cancellationAvailable) = await onCancellation.value
        #expect(cancellationCorrect)
        #expect(cancellationAvailable)
    }

    @Test func abandonedBufferDeallocatesOutsideLock() async throws {
        let handoff = try TranscriptChunkHandoff(maximumBytes: 128)
        let deallocatorAvailable = Mutex<Bool?>(nil)
        let executor = HandoffInlineExecutor()
        let producer = Task(executorPreference: executor) {
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: 128, alignment: 1)
            bytes.initializeMemory(as: UInt8.self, repeating: 1, count: 128)
            let data = Data(
                bytesNoCopy: bytes, count: 128,
                deallocator: .custom { pointer, _ in
                    let available = handoff.isStateLockAvailable
                    deallocatorAvailable.withLock { $0 = available }
                    pointer.deallocate()
                })
            do {
                try await handoff.send(data)
                return false
            } catch {
                return error as? Failure == .writer
            }
        }
        while !handoff.hasBufferedChunk {
            try Task.checkCancellation()
            await Task.yield()
        }
        #expect(handoff.fail(Failure.writer))
        #expect(await producer.value)
        #expect(deallocatorAvailable.withLock { $0 } == true)
    }

    @Test func rejectedErrorDeallocatesOutsideLock() throws {
        let handoff = try TranscriptChunkHandoff(maximumBytes: 1)
        #expect(handoff.fail(Failure.writer))
        let deallocatorAvailable = Mutex<Bool?>(nil)
        #expect(
            !handoff.fail(
                HandoffDeinitError {
                    let available = handoff.isStateLockAvailable
                    deallocatorAvailable.withLock { $0 = available }
                }))
        #expect(deallocatorAvailable.withLock { $0 } == true)
    }

    @Test func inlinePeersWakeOutsideLockOnPrecancelledRegistration() async throws {
        let executor = HandoffInlineExecutor()
        let receiving = try TranscriptChunkHandoff(maximumBytes: 1)
        let consumer = Task(executorPreference: executor) {
            do {
                _ = try await receiving.receive()
                return (false, receiving.isStateLockAvailable)
            } catch {
                return (error is CancellationError, receiving.isStateLockAvailable)
            }
        }
        try await waitForReceiver(receiving)
        let sendGate = HandoffTestGate()
        let cancelledSender = Task {
            await sendGate.wait()
            try await receiving.send(Data([1]))
        }
        try await sendGate.waitUntilEntered()
        cancelledSender.cancel()
        sendGate.open()
        await #expect(throws: CancellationError.self) { try await cancelledSender.value }
        let (receiverCancelled, receiverAvailable) = await consumer.value
        #expect(receiverCancelled)
        #expect(receiverAvailable)

        let sending = try TranscriptChunkHandoff(maximumBytes: 1)
        let sender = Task(executorPreference: executor) {
            do {
                try await sending.send(Data([1]))
                return (false, sending.isStateLockAvailable)
            } catch {
                return (error is CancellationError, sending.isStateLockAvailable)
            }
        }
        while !sending.hasBufferedChunk {
            try Task.checkCancellation()
            await Task.yield()
        }
        let receiveGate = HandoffTestGate()
        let cancelledReceiver = Task {
            await receiveGate.wait()
            return try await sending.receive()
        }
        try await receiveGate.waitUntilEntered()
        cancelledReceiver.cancel()
        receiveGate.open()
        await #expect(throws: CancellationError.self) { try await cancelledReceiver.value }
        let (senderCancelled, senderAvailable) = await sender.value
        #expect(senderCancelled)
        #expect(senderAvailable)
    }

    @Test func backpressureAndOrderedFinish() async throws {
        let handoff = try TranscriptChunkHandoff(maximumBytes: 4)
        let completed = Mutex(false)
        let producer = Task {
            try await handoff.send(Data([1]))
            completed.withLock { $0 = true }
            try await handoff.send(Data([2, 3]))
            try handoff.finish()
        }

        let first = try #require(try await handoff.receive())
        #expect(first.data == Data([1]))
        #expect(!completed.withLock { $0 })
        #expect(throws: TranscriptChunkHandoff.Misuse.invalidFinish) { try handoff.finish() }
        try handoff.acknowledge(first)
        let second = try #require(try await handoff.receive())
        #expect(second.data == Data([2, 3]))
        #expect(completed.withLock { $0 })
        #expect(throws: TranscriptChunkHandoff.Misuse.invalidAcknowledgement) {
            try handoff.acknowledge(first)
        }
        try handoff.acknowledge(second)
        try await producer.value
        #expect(try await handoff.receive() == nil)
        #expect(try await handoff.receive() == nil)
    }

    @Test func emptyFinishWakesReceiver() async throws {
        let handoff = try TranscriptChunkHandoff(maximumBytes: 1)
        let consumer = Task { try await handoff.receive() }
        try await waitForReceiver(handoff)
        try handoff.finish()
        #expect(try await consumer.value == nil)
        #expect(throws: TranscriptChunkHandoff.Misuse.invalidFinish) { try handoff.finish() }
    }

    @Test func writeFailureWithoutAnotherPull() async throws {
        let handoff = try TranscriptChunkHandoff(maximumBytes: 4)
        let producer = Task { try await handoff.send(Data([1, 2])) }
        let delivery = try #require(try await handoff.receive())
        // The fake store fails its write after returning from the pull, and never pulls again.
        func write(_ data: Data) throws {
            #expect(data == Data([1, 2]))
            throw Failure.writer
        }
        do {
            try write(delivery.data)
            try handoff.acknowledge(delivery)
            Issue.record("write should fail")
        } catch {
            #expect(handoff.fail(error))
        }
        await #expect(throws: Failure.writer) { try await producer.value }
        await #expect(throws: Failure.writer) { try await handoff.receive() }
        #expect(throws: Failure.writer) { try handoff.acknowledge(delivery) }
        #expect(!handoff.fail(Failure.later))
    }

    @Test func producerFailureWakesWaitingReceiver() async throws {
        let handoff = try TranscriptChunkHandoff(maximumBytes: 4)
        let consumer = Task { try await handoff.receive() }
        try await waitForReceiver(handoff)
        #expect(handoff.fail(Failure.producer))
        await #expect(throws: Failure.producer) { try await consumer.value }
        await #expect(throws: Failure.producer) { try await handoff.send(Data([1])) }
    }

    @Test func cancellationWakesBothRoles() async throws {
        let sendHandoff = try TranscriptChunkHandoff(maximumBytes: 1)
        let producer = Task { try await sendHandoff.send(Data([1])) }
        let delivery = try #require(try await sendHandoff.receive())
        producer.cancel()
        await #expect(throws: CancellationError.self) { try await producer.value }
        #expect(throws: CancellationError.self) { try sendHandoff.acknowledge(delivery) }
        await #expect(throws: CancellationError.self) { try await sendHandoff.receive() }

        let receiveHandoff = try TranscriptChunkHandoff(maximumBytes: 1)
        let consumer = Task { try await receiveHandoff.receive() }
        try await waitForReceiver(receiveHandoff)
        consumer.cancel()
        await #expect(throws: CancellationError.self) { try await consumer.value }
        await #expect(throws: CancellationError.self) { try await receiveHandoff.send(Data([1])) }
    }

    @Test func invalidAndOverlappingOperations() async throws {
        #expect(throws: TranscriptChunkHandoff.Misuse.invalidMaximum) {
            try TranscriptChunkHandoff(maximumBytes: 0)
        }
        #expect(throws: TranscriptChunkHandoff.Misuse.invalidMaximum) {
            try TranscriptChunkHandoff(maximumBytes: -1)
        }
        let handoff = try TranscriptChunkHandoff(maximumBytes: 1)
        await #expect(throws: TranscriptChunkHandoff.Misuse.invalidChunk) { try await handoff.send(Data()) }
        await #expect(throws: TranscriptChunkHandoff.Misuse.invalidChunk) { try await handoff.send(Data([1, 2])) }
        let producer = Task { try await handoff.send(Data([1])) }
        let delivery = try #require(try await handoff.receive())
        await #expect(throws: TranscriptChunkHandoff.Misuse.overlappingSend) { try await handoff.send(Data([2])) }
        await #expect(throws: TranscriptChunkHandoff.Misuse.overlappingReceive) { try await handoff.receive() }
        let other = try TranscriptChunkHandoff(maximumBytes: 1)
        #expect(throws: TranscriptChunkHandoff.Misuse.invalidAcknowledgement) { try other.acknowledge(delivery) }
        try handoff.acknowledge(delivery)
        try await producer.value
        #expect(throws: TranscriptChunkHandoff.Misuse.invalidAcknowledgement) { try handoff.acknowledge(delivery) }
        try handoff.finish()
        #expect(!handoff.fail(Failure.later))
        await #expect(throws: TranscriptChunkHandoff.Misuse.invalidFinish) { try await handoff.send(Data([1])) }

        let waiting = try TranscriptChunkHandoff(maximumBytes: 1)
        let consumer = Task { try await waiting.receive() }
        try await waitForReceiver(waiting)
        await #expect(throws: TranscriptChunkHandoff.Misuse.overlappingReceive) { try await waiting.receive() }
        try waiting.finish()
        #expect(try await consumer.value == nil)
    }

    @Test func acknowledgementCancellationRace() async throws {
        for _ in 0..<100 {
            let handoff = try TranscriptChunkHandoff(maximumBytes: 1)
            let producer = Task { try await handoff.send(Data([1])) }
            let delivery = try #require(try await handoff.receive())
            async let acknowledged: Result<Void, any Error> = Result { try handoff.acknowledge(delivery) }
            producer.cancel()
            let ack = await acknowledged
            let result = await producer.result
            switch (ack, result) {
            case (.success, .success):
                try handoff.finish()
                #expect(try await handoff.receive() == nil)
            case (.failure(let error), .failure(let producerError)):
                #expect(error is CancellationError)
                #expect(producerError is CancellationError)
            default:
                Issue.record("acknowledgement and send disagreed")
            }
        }
    }

    @Test func cancellationBeforeRegistrationAndFirstFailureWins() async throws {
        let handoff = try TranscriptChunkHandoff(maximumBytes: 1)
        let consumer = Task { try await handoff.receive() }
        try await waitForReceiver(handoff)
        let gate = HandoffTestGate()
        let producer = Task {
            await gate.wait()
            try await handoff.send(Data([1]))
        }
        try await gate.waitUntilEntered()
        producer.cancel()
        gate.open()
        await #expect(throws: CancellationError.self) { try await producer.value }
        await #expect(throws: CancellationError.self) { try await consumer.value }
        #expect(!handoff.fail(Failure.later))
        await #expect(throws: CancellationError.self) { try await handoff.receive() }

        let sendHandoff = try TranscriptChunkHandoff(maximumBytes: 1)
        let sender = Task { try await sendHandoff.send(Data([1])) }
        while !sendHandoff.hasBufferedChunk {
            try Task.checkCancellation()
            await Task.yield()
        }
        let receiveGate = HandoffTestGate()
        let cancelledConsumer = Task {
            await receiveGate.wait()
            return try await sendHandoff.receive()
        }
        try await receiveGate.waitUntilEntered()
        cancelledConsumer.cancel()
        receiveGate.open()
        await #expect(throws: CancellationError.self) { try await cancelledConsumer.value }
        await #expect(throws: CancellationError.self) { try await sender.value }

        let failed = try TranscriptChunkHandoff(maximumBytes: 1)
        #expect(failed.fail(Failure.producer))
        #expect(!failed.fail(Failure.writer))
        #expect(throws: Failure.producer) { try failed.finish() }
    }

    @Test func acknowledgementFailureRace() async throws {
        for _ in 0..<100 {
            let handoff = try TranscriptChunkHandoff(maximumBytes: 1)
            let producer = Task { try await handoff.send(Data([1])) }
            let delivery = try #require(try await handoff.receive())
            async let acknowledged: Result<Void, any Error> = Result { try handoff.acknowledge(delivery) }
            #expect(handoff.fail(Failure.writer))
            let ack = await acknowledged
            let result = await producer.result
            switch (ack, result) {
            case (.success, .success): break
            case (.failure(let error), .failure(let producerError)):
                #expect(error as? Failure == .writer)
                #expect(producerError as? Failure == .writer)
            default:
                Issue.record("acknowledgement and send disagreed")
            }
            await #expect(throws: Failure.writer) { try await handoff.receive() }
        }
    }

    private func waitForReceiver(_ handoff: TranscriptChunkHandoff) async throws {
        while !handoff.hasWaitingReceiver {
            try Task.checkCancellation()
            await Task.yield()
        }
    }
}

private final class HandoffInlineExecutor: TaskExecutor {
    func enqueue(_ job: consuming ExecutorJob) {
        UnownedJob(job).runSynchronously(on: asUnownedTaskExecutor())
    }
}

private final class HandoffDeinitError: Error {
    private let onDeinit: @Sendable () -> Void

    init(_ onDeinit: @escaping @Sendable () -> Void) {
        self.onDeinit = onDeinit
    }

    deinit { onDeinit() }
}

private final class HandoffTestGate: Sendable {
    private let continuation = Mutex<CheckedContinuation<Void, Never>?>(nil)

    func wait() async {
        await withCheckedContinuation { waiter in
            continuation.withLock { $0 = waiter }
        }
    }

    func waitUntilEntered() async throws {
        while !continuation.withLock({ $0 != nil }) {
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    func open() {
        let waiter = continuation.withLock { state in
            let waiter = state
            state = nil
            return waiter
        }
        waiter?.resume()
    }
}

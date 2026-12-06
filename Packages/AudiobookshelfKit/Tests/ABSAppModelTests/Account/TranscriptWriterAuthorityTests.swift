import Foundation
import Testing

@testable import ABSAppModel

@Suite(.timeLimit(.minutes(1))) struct TranscriptWriterAuthorityTests {
    @Test func boundedReservationsCancellationAndMultipleDrains() async throws {
        let authority = TranscriptWriterAuthority(limit: 2)
        let old = authority.capability()
        let first = try #require(old.reserve())
        let second = try #require(old.reserve())
        #expect(old.reserve() == nil)
        #expect(await !old.waitForRetiredDrain())
        first.cancel()
        first.cancel()
        #expect(!first.isAuthorized && second.isAuthorized)
        // Cancellation is not completion and does not free a slot.
        #expect(old.reserve() == nil)

        authority.retire()
        #expect(!second.isAuthorized && old.reserve() == nil)
        let current = authority.capability()
        #expect(current.reserve() == nil)
        let one = Task {
            let drained = await old.waitForRetiredDrain()
            let permit = current.reserve()
            return (drained, permit)
        }
        let two = Task { await old.waitForRetiredDrain() }
        let three = Task { await old.waitForRetiredDrain() }
        let deadline = ContinuousClock.now + .seconds(10)
        while old.pendingDrainWaiters != 3 && ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(old.pendingDrainWaiters == 3)
        two.cancel()
        #expect(await !two.value)
        #expect(old.pendingDrainWaiters == 2)
        first.complete()
        first.complete()
        #expect(old.pendingDrainWaiters == 2)
        let replacement = try #require(current.reserve())
        #expect(replacement.isAuthorized)
        second.complete()
        let (drained, reentered) = await one.value
        #expect(drained && reentered?.isAuthorized == true)
        #expect(await three.value)
        three.cancel()
        #expect(await old.waitForRetiredDrain())
        replacement.complete()
        reentered?.complete()
    }

    @Test func cancelledDrainWaitersReleaseBoundedCapacity() async throws {
        let authority = TranscriptWriterAuthority(limit: 1)
        let old = authority.capability()
        let writer = try #require(old.reserve())
        authority.retire()
        let gate = StubGate()
        defer { gate.open(); writer.complete() }
        let preCancelled = Task {
            await gate.pass()
            return await old.waitForRetiredDrain()
        }
        await gate.arrived()
        preCancelled.cancel()
        gate.open()
        #expect(await !preCancelled.value)
        #expect(old.pendingDrainWaiters == 0)
        let waiters = (0..<8).map { _ in Task { await old.waitForRetiredDrain() } }
        let deadline = ContinuousClock.now + .seconds(10)
        while old.pendingDrainWaiters != 8 && ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(old.pendingDrainWaiters == 8)
        #expect(await !old.waitForRetiredDrain())
        for waiter in waiters { waiter.cancel() }
        for waiter in waiters { #expect(await !waiter.value) }
        #expect(old.pendingDrainWaiters == 0)
        writer.complete()
        #expect(await old.waitForRetiredDrain())
    }
}

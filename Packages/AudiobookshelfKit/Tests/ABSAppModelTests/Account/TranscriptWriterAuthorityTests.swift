import Foundation
import Testing

@testable import ABSAppModel

@Suite(.timeLimit(.minutes(1))) struct TranscriptWriterAuthorityTests {
    @Test func boundedReservationsCancellationAndMultipleDrains() async throws {
        let authority = TranscriptWriterRegistry(reservationLimit: 2).register(UUID())
        let old = try #require(authority.capability())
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
        let current = try #require(authority.capability())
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
        let authority = TranscriptWriterRegistry(reservationLimit: 1).register(UUID())
        let old = try #require(authority.capability())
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

    @Test func overlappingOwnersStayQuarantinedUntilAllAreGone() async throws {
        let registry = TranscriptWriterRegistry()
        let id = UUID()
        var first: TranscriptWriterRegistry.Registration? = registry.register(id)
        let old = try #require(first?.capability())
        let writer = try #require(old.reserve())
        var second: TranscriptWriterRegistry.Registration? = registry.register(id)
        #expect(!writer.isAuthorized && first?.capability() == nil && second?.capability() == nil)
        second = nil
        #expect(first?.capability() == nil)
        var third: TranscriptWriterRegistry.Registration? = registry.register(id)
        #expect(third?.capability() == nil && first?.capability() == nil)
        third = nil
        first = nil
        var fresh: TranscriptWriterRegistry.Registration? = registry.register(id)
        let current = try #require(fresh?.capability())
        let newWriter = try #require(current.reserve())
        #expect(newWriter.isAuthorized && !writer.isAuthorized)
        fresh = nil
        #expect(!newWriter.isAuthorized)
        writer.complete()
        newWriter.complete()
        #expect(await old.waitForRetiredDrain())
        #expect(await current.waitForRetiredDrain())
    }

    @Test func registryOverflowStaysClosedAfterAllOwnersAreGone() throws {
        let registry = TranscriptWriterRegistry(ownerLimit: 1, reservationLimit: 1)
        var first: TranscriptWriterRegistry.Registration? = registry.register(UUID())
        let old = try #require(first?.capability())
        let writer = try #require(old.reserve())
        var overflow: TranscriptWriterRegistry.Registration? = registry.register(UUID())
        #expect(overflow?.capability() == nil && !writer.isAuthorized)
        overflow = nil
        #expect(first?.capability() == nil)
        first = nil
        let fresh = registry.register(UUID())
        #expect(fresh.capability() == nil)
        writer.complete()
        #expect(fresh.capability() == nil)
        fresh.didSignIn()
        #expect(fresh.capability() == nil)
    }

    @Test func reservationLimitIncludesWritersWhoseOwnerHasGoneAway() throws {
        let registry = TranscriptWriterRegistry(reservationLimit: 1)
        var first: TranscriptWriterRegistry.Registration? = registry.register(UUID())
        let old = try #require(first?.capability())
        let writer = try #require(old.reserve())
        first = nil
        let fresh = registry.register(UUID())
        let current = try #require(fresh.capability())
        #expect(current.reserve() == nil && !writer.isAuthorized)
        writer.complete()
        let newWriter = try #require(current.reserve())
        #expect(newWriter.isAuthorized)
        newWriter.complete()
    }

    @Test func uncertaintyIsConnectionScopedAndOverflowIsSticky() throws {
        let registry = TranscriptWriterRegistry(uncertaintyLimit: 1)
        let id = UUID()
        var first: TranscriptWriterRegistry.Registration? = registry.register(id)
        let old = try #require(first?.capability())
        let writer = try #require(old.reserve())
        first?.failedClear()
        #expect(!writer.isAuthorized && first?.capability() == nil)
        first = nil
        var restored: TranscriptWriterRegistry.Registration? = registry.register(id)
        #expect(restored?.capability() == nil)
        var unrelated: TranscriptWriterRegistry.Registration? = registry.register(UUID())
        let other = try #require(unrelated?.capability())
        let otherWriter = try #require(other.reserve())
        #expect(otherWriter.isAuthorized)
        unrelated?.failedClear()
        #expect(!otherWriter.isAuthorized)
        restored?.didSignIn()
        #expect(restored?.capability() == nil)
        restored = nil
        unrelated = nil
        let fresh = registry.register(UUID())
        #expect(fresh.capability() == nil)
        fresh.didSignIn()
        #expect(fresh.capability() == nil)
        writer.complete()
        otherWriter.complete()
    }

    @Test func soleFreshSignInFreesTombstoneCapacity() throws {
        let registry = TranscriptWriterRegistry(uncertaintyLimit: 1)
        let id = UUID()
        var first: TranscriptWriterRegistry.Registration? = registry.register(id)
        first?.failedClear()
        first = nil
        let restored = registry.register(id)
        restored.didSignIn()
        #expect(restored.capability() != nil)
        let other = registry.register(UUID())
        other.failedClear()
        let unaffected = registry.register(UUID())
        #expect(unaffected.capability() != nil)
    }

    @Test func soleFreshSignInClearsOnlyItsOwnUncertainty() throws {
        let registry = TranscriptWriterRegistry(uncertaintyLimit: 2)
        let id = UUID()
        var first: TranscriptWriterRegistry.Registration? = registry.register(id)
        first?.failedClear()
        first = nil
        let restored = registry.register(id)
        #expect(restored.capability() == nil)
        let unrelated = registry.register(UUID())
        let other = try #require(unrelated.capability())
        let otherWriter = try #require(other.reserve())
        restored.didSignIn()
        let fresh = try #require(restored.capability())
        let freshWriter = try #require(fresh.reserve())
        #expect(freshWriter.isAuthorized && otherWriter.isAuthorized)
        freshWriter.complete()
        otherWriter.complete()
    }

    @Test func waiterLimitIsSharedAcrossConnections() async throws {
        let registry = TranscriptWriterRegistry(reservationLimit: 2, waiterLimit: 2)
        let first = registry.register(UUID())
        let second = registry.register(UUID())
        let oldA = try #require(first.capability())
        let oldB = try #require(second.capability())
        let writerA = try #require(oldA.reserve())
        let writerB = try #require(oldB.reserve())
        defer { writerA.complete(); writerB.complete() }
        first.retire()
        second.retire()
        let waiterA = Task { await oldA.waitForRetiredDrain() }
        let waiterB = Task { await oldB.waitForRetiredDrain() }
        let deadline = ContinuousClock.now + .seconds(10)
        while oldA.pendingDrainWaiters + oldB.pendingDrainWaiters != 2 && ContinuousClock.now < deadline {
            await Task.yield()
        }
        #expect(oldA.pendingDrainWaiters == 1 && oldB.pendingDrainWaiters == 1)
        #expect(await !oldA.waitForRetiredDrain())
        writerA.complete()
        #expect(await waiterA.value)
        #expect(oldB.pendingDrainWaiters == 1)
        writerB.complete()
        #expect(await waiterB.value)
    }
}

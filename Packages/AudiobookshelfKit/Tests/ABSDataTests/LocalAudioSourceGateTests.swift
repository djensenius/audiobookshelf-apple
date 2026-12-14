import Foundation
import Synchronization
import Testing

@testable import ABSData

@Suite(.timeLimit(.minutes(1))) struct LocalAudioSourceGateTests {
    private let connection = UUID()

    private func key(_ item: String = "li_1", episode: String? = nil, connection: UUID? = nil) -> MediaKey {
        MediaKey(serverConnectionID: connection ?? self.connection, libraryItemId: item, episodeId: episode)
    }

    @Test func closingAnItemInvalidatesEarlierAdmissionsOfItAndItsEpisodesOnly() {
        let gate = LocalAudioSourceGate()
        let book = gate.admit(key("li_1"))
        let episode = gate.admit(key("li_1", episode: "ep_1"))
        let other = gate.admit(key("li_2"))
        let otherAccount = gate.admit(key("li_1", connection: UUID()))
        let closure = gate.beginClosing(key("li_1"))
        #expect(!gate.validate(book))
        #expect(!gate.validate(episode))
        #expect(gate.validate(other))
        #expect(gate.validate(otherAccount))
        closure.finish()
        // Reopening never revives what began before the closure.
        #expect(!gate.validate(book))
        #expect(!gate.validate(episode))
        #expect(gate.validate(gate.admit(key("li_1"))))
    }

    @Test func closingOneEpisodeLeavesItsSiblingsAndTheItemAdmitted() {
        let gate = LocalAudioSourceGate()
        let sibling = gate.admit(key("li_1", episode: "ep_2"))
        let episode = gate.admit(key("li_1", episode: "ep_1"))
        let item = gate.admit(key("li_1"))
        let closure = gate.beginClosing(key("li_1", episode: "ep_1"))
        #expect(!gate.validate(episode))
        #expect(gate.validate(sibling))
        #expect(gate.validate(item))
        #expect(!gate.validate(gate.admit(key("li_1", episode: "ep_1"))))  // still closing
        closure.finish()
        #expect(gate.validate(gate.admit(key("li_1", episode: "ep_1"))))
    }

    @Test func anAdmissionTakenWhileAClosureWasOpenStaysInvalidAfterFinish() {
        let gate = LocalAudioSourceGate()
        let closure = gate.beginClosing(key())
        let during = gate.admit(key())
        let unrelated = gate.admit(key("li_2"))
        #expect(!gate.validate(during))
        closure.finish()
        closure.finish()
        #expect(gate.openClosures == 0)
        #expect(!gate.validate(during))
        #expect(gate.validate(unrelated))
        #expect(gate.validate(gate.admit(key())))
    }

    @Test func aClosureOfSomeFilesOnlyCoversPlaybackOfThoseFiles() {
        let gate = LocalAudioSourceGate()
        let admitted = gate.admit(key())
        let closure = gate.beginClosing(key(), paths: ["Item/Old.mp3"])
        #expect(!gate.validate(admitted, files: ["item/old.MP3", "item/other.mp3"]))
        #expect(gate.validate(admitted, files: ["item/other.mp3"]))
        #expect(gate.validate(admitted, files: []))  // A set plays its own clones.
        #expect(!gate.validate(admitted))  // Unknown files: conservative.
        closure.finish()
        let during = gate.beginClosing(key(), paths: ["a.mp3"])
        let taken = gate.admit(key())
        during.finish()
        #expect(!gate.validate(taken, files: ["a.mp3"]))
        #expect(gate.validate(taken, files: ["b.mp3"]))
    }

    @Test func evictedClosuresFailOlderAdmissionsClosedNeverOpen() {
        let gate = LocalAudioSourceGate()
        let old = gate.admit(key("li_old"))
        for index in 0...LocalAudioSourceGate.recentLimit {
            gate.beginClosing(key("li_\(index)")).finish()
        }
        // Unrelated, but older than the bounded history: it fails closed instead of growing it.
        #expect(!gate.validate(old))
        #expect(gate.validate(gate.admit(key("li_old"))))
    }

    @Test func stoppersRunOnTheMainActorOutsideTheLockAndStopUsingTheirRegistration() async {
        let gate = LocalAudioSourceGate()
        let stopped = Mutex<[MediaKey]>([])
        var registration: LocalAudioSourceGate.PlayerRegistration? = gate.registerPlayer { closed in
            #expect(Thread.isMainThread)
            // Re-entering the gate from a stopper must not deadlock.
            _ = gate.admit(closed.key)
            stopped.withLock { $0.append(closed.key) }
        }
        let closure = gate.beginClosing(key())
        await gate.stopPlayback(for: closure)
        #expect(stopped.withLock { $0 } == [key()])
        registration = nil
        await gate.stopPlayback(for: closure)
        #expect(stopped.withLock { $0.count } == 1)
        _ = registration
    }
}

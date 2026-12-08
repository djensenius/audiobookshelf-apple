import Foundation
import Synchronization
import Testing

@testable import ABSDownloads

/// Real transfers through ``StubDownloadSession``: what the delegate does with each body. A
/// body that isn't the part's file never reaches the destination.
@Suite(.timeLimit(.minutes(1))) struct DownloadSessionTransferTests {
    struct Outcome {
        var result: DownloadTaskResult?
        /// The destination's contents, or `nil` if nothing was moved there.
        var moved: Data?
    }

    static let attempt = UUID()

    /// Runs one task answered with `reply` for a part of `expectedBytes`; the suite's time
    /// limit bounds the wait. The task's description carries `taskAttempt` (none for a legacy
    /// task) and the target `targetAttempt`.
    private func transfer(
        _ reply: StubReply, expectedBytes: Int64 = 11, taskAttempt: UUID? = Self.attempt,
        targetAttempt: UUID? = Self.attempt
    ) async -> Outcome {
        let host = "\(UUID().uuidString.lowercased()).stub.test"
        let root = FileManager.default.temporaryDirectory.appending(path: "session-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appending(path: "li_1/1.mp3")
        StubDownloadProtocol.register(host: host) { _ in reply }
        let delegate = DownloadSessionDelegate()
        let session = StubDownloadSession(delegate: delegate)
        defer { session.finishTasksAndInvalidate() }
        let partID = UUID()
        delegate.setTarget(
            .init(destination: destination, expectedBytes: expectedBytes, attemptID: targetAttempt), for: partID)
        let task = session.downloadTask(
            with: URLRequest(url: URL(string: "https://\(host)/abs/api/items/li_1/file/1/download")!))
        task.taskDescription = [partID, taskAttempt].compactMap { $0?.uuidString }.joined(separator: ":")
        task.resume()

        var result: DownloadTaskResult?
        for await event in delegate.events {
            if case .completed(_, let completed) = event {
                result = completed
                break
            }
        }
        return Outcome(result: result, moved: try? Data(contentsOf: destination))
    }

    /// A file of attempt A that passed its checks is moved before a launch can record attempt
    /// B: B's `setAttempt` waits for A's move, so A never replaces the destination once B is
    /// the delegate's attempt (#835).
    @Test func anAttemptChangeWaitsForTheCurrentAttemptsMove() async throws {
        let host = "\(UUID().uuidString.lowercased()).stub.test"
        let root = FileManager.default.temporaryDirectory.appending(path: "session-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appending(path: "li_1/1.mp3")
        StubDownloadProtocol.register(host: host) { _ in .status(200, body: Data("first-bytes".utf8)) }
        let (entered, signalEntered) = AsyncStream.makeStream(of: Void.self)
        let release = DispatchSemaphore(value: 0)
        let order = Mutex<[String]>([])
        let delegate = DownloadSessionDelegate(beforeMoving: { _ in
            signalEntered.yield()
            release.wait()
            order.withLock { $0.append("A moved") }
        })
        let session = StubDownloadSession(delegate: delegate)
        defer { session.finishTasksAndInvalidate() }
        let partID = UUID()
        let (attemptA, attemptB) = (UUID(), UUID())
        delegate.setTarget(.init(destination: destination, expectedBytes: 11, attemptID: attemptA), for: partID)
        let task = session.downloadTask(
            with: URLRequest(url: URL(string: "https://\(host)/abs/api/items/li_1/file/1/download")!))
        task.taskDescription = "\(partID.uuidString):\(attemptA.uuidString)"
        task.resume()
        _ = await entered.first { _ in true }

        let changed = Task.detached {
            delegate.setAttempt(attemptB, for: partID)
            order.withLock { $0.append("B recorded") }
        }
        // Without the per-part guard, B is recorded while A's move is held.
        try await Task.sleep(for: .milliseconds(200))
        release.signal()
        await changed.value
        var result: DownloadTaskResult?
        for await event in delegate.events {
            if case .completed(_, let completed) = event {
                result = completed
                break
            }
        }

        #expect(order.withLock { $0 } == ["A moved", "B recorded"])
        #expect(result == .moved(bytes: 11))
        #expect(delegate.target(for: partID)?.attemptID == attemptB)
    }

    /// A request held before the stub sees it, then cancelled, is neither recorded nor
    /// answered once its hold is released.
    @Test func aCancelledHeldRequestIsNotRecorded() async {
        let host = "\(UUID().uuidString.lowercased()).stub.test"
        let held = StubGate()
        defer { held.open() }
        let answered = Mutex(false)
        StubDownloadProtocol.register(host: host, before: { _ in held }) { _ in
            answered.withLock { $0 = true }
            return .status(200)
        }
        let (completed, signalCompleted) = AsyncStream<URLError.Code?>.makeStream()
        let session = StubDownloadSession(delegate: DownloadSessionDelegate()) {
            signalCompleted.yield(($0 as? URLError)?.code)
        }
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(
            with: URLRequest(url: URL(string: "https://\(host)/abs/api/items/li_1/file/1/download")!))
        task.taskDescription = UUID().uuidString
        task.resume()
        // The request's callback is held, so `open()` below runs it before returning.
        _ = await held.queued.first { _ in true }

        task.cancel()
        #expect(await completed.first { _ in true } == .cancelled)
        held.open()

        #expect(StubDownloadProtocol.requests(host: host).isEmpty)
        #expect(!answered.withLock { $0 })
    }

    @Test func movesTheFile() async {
        let outcome = await transfer(.status(200))

        #expect(outcome.result == .moved(bytes: 11))
        #expect(outcome.moved == Data("audio-bytes".utf8))
    }

    /// Only a task of the part's current attempt moves its file: a surviving task of another
    /// attempt or of an earlier build (no attempt) can't overwrite it, nor can any task before
    /// the part has an attempt (#835).
    @Test(
        arguments: [(UUID(), Self.attempt), (nil, Self.attempt), (Self.attempt, nil), (nil, nil)] as [(UUID?, UUID?)])
    func onlyTheCurrentAttemptMovesTheFile(taskAttempt: UUID?, targetAttempt: UUID?) async {
        let outcome = await transfer(.status(200), taskAttempt: taskAttempt, targetAttempt: targetAttempt)

        guard case .moveFailed(_, isOutOfSpace: false) = outcome.result else {
            Issue.record("Unexpected \(String(describing: outcome.result))")
            return
        }
        #expect(outcome.moved == nil)
    }

    /// The description the engine writes is `[foreground:]<part>[:<attempt>]`; anything else
    /// names no part, and a part alone is a legacy task, with no attempt (#835).
    @Test(arguments: [
        ("{P}", true, false),
        ("{P}:{A}", true, true),
        ("foreground:{P}:{A}", true, true),
        ("foreground:{P}", true, false),
        ("{p}:{a}", true, true),
        ("{P}:", false, false),
        ("{P}:bad", false, false),
        ("{P}:{A}:{A}", false, false),
        ("{P}::{A}", false, false),
        (":{A}", false, false),
        ("bad:{A}", false, false),
        ("", false, false),
    ])
    func parsesTheTaskDescription(template: String, namesPart: Bool, namesAttempt: Bool) {
        let part = UUID()
        let attempt = UUID()
        let task = URLSession.shared.downloadTask(with: URL(string: "https://example.invalid/")!)
        defer { task.cancel() }
        task.taskDescription = template.replacingOccurrences(of: "{P}", with: part.uuidString)
            .replacingOccurrences(of: "{A}", with: attempt.uuidString)
            .replacingOccurrences(of: "{p}", with: part.uuidString.lowercased())
            .replacingOccurrences(of: "{a}", with: attempt.uuidString.lowercased())

        #expect(task.partID == (namesPart ? part : nil))
        #expect(task.attemptID == (namesAttempt ? attempt : nil))
        #expect(task.isForeground == template.hasPrefix(URLSessionTask.foregroundPrefix))
    }

    /// An error body whose length happens to match the expected size.
    @Test(arguments: ["text/plain", "text/html", "application/json", "application/problem+json"])
    func rejectsErrorBodiesOfTheExpectedSize(contentType: String) async {
        let outcome = await transfer(.status(200, body: Data(#"{"error":1}"#.utf8), contentType: contentType))

        #expect(outcome.result == .unexpectedContent(contentType))
        #expect(outcome.moved == nil)
    }

    @Test func rejectsTheWrongSize() async {
        let outcome = await transfer(.status(200, headers: ["Content-Length": ""]), expectedBytes: 20)

        #expect(outcome.result == .sizeMismatch(expected: 20, actual: 11))
        #expect(outcome.moved == nil)
    }

    /// The file changed on the server since the download was planned.
    @Test func acceptsTheDeclaredLength() async {
        let outcome = await transfer(.status(200), expectedBytes: 20)

        #expect(outcome.result == .moved(bytes: 11))
        #expect(outcome.moved == Data("audio-bytes".utf8))
    }

    struct SizeCase: Sendable, CustomTestStringConvertible {
        var status = 200
        var planned: Int64 = 0
        var body = Data("audio-bytes".utf8)
        var headers: [String: String] = [:]
        var expected: DownloadTaskResult
        var testDescription: String { "\(status) \(headers) with \(body.count) bytes, planned \(planned)" }
    }

    /// A part is checked against the length the response declares: a part of unknown size
    /// always, and after a 206 even when the planned size matches.
    @Test(arguments: [
        SizeCase(headers: ["Content-Length": "18"], expected: .sizeMismatch(expected: 18, actual: 11)),
        SizeCase(
            status: 206, body: Data("audio-by".utf8), headers: ["Content-Range": "bytes 0-7/18"],
            expected: .sizeMismatch(expected: 18, actual: 8)),
        SizeCase(
            status: 206, headers: ["Content-Range": "bytes 0-10/*"], expected: .sizeMismatch(expected: 0, actual: 11)),
        SizeCase(
            status: 206, planned: 11, headers: ["Content-Range": "bytes 0-10/18"],
            expected: .sizeMismatch(expected: 18, actual: 11)),
        SizeCase(status: 206, headers: ["Content-Range": "bytes 0-10/11"], expected: .moved(bytes: 11)),
        SizeCase(headers: ["Content-Length": ""], expected: .moved(bytes: 11)),
        SizeCase(body: Data(), expected: .failed(DownloadTransferFailure(URLError(.zeroByteResource)))),
    ])
    func checksSizesAgainstTheResponse(_ test: SizeCase) async {
        let outcome = await transfer(
            .status(test.status, body: test.body, headers: test.headers), expectedBytes: test.planned)

        #expect(outcome.result == test.expected)
        #expect(outcome.moved == (test.expected == .moved(bytes: 11) ? test.body : nil))
    }

    @Test func rejectsABodyFromAnotherOrigin() async {
        let outcome = await transfer(.status(200, from: URL(string: "https://cdn.other.test/1.mp3")!))

        #expect(outcome.result == .offOrigin)
        #expect(outcome.moved == nil)
    }

    @Test func keepsResumeDataFromAFailure() async {
        let outcome = await transfer(.failure(resumeData: Data("resume".utf8), partialBody: Data("audio".utf8)))

        guard case .failed(let failure) = outcome.result else {
            Issue.record("Expected a failure, got \(String(describing: outcome.result))")
            return
        }
        #expect(failure.resumeData == Data("resume".utf8))
        #expect(!failure.isBackgroundCancellation)
        #expect(outcome.moved == nil)
    }

    /// At most three parts of one server transfer at once, as in the legacy app (#73, Q5).
    @Test func backgroundSessionCapsConnectionsPerHost() {
        let configuration = URLSessionConfiguration.absDownloads(identifier: "test-\(UUID().uuidString)")
        #expect(configuration.httpMaximumConnectionsPerHost == 3)
    }
}

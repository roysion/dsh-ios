import XCTest

@testable import DshIOS

// MARK: - Fakes

/// A fake `/api/remote.mux` socket: logical streams are real
/// `AsyncThrowingStream`s the test drives by hand.
final class FakeMux: MuxStreaming, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [String: AsyncThrowingStream<JSONValue, Error>.Continuation] = [:]
    private var endpoints: [String: String] = [:]

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return true
    }

    func connect() async throws {}

    func disconnect() {
        lock.lock()
        let pending = continuations
        continuations = [:]
        lock.unlock()
        for continuation in pending.values {
            continuation.finish(throwing: DshError.closed("fake socket closed"))
        }
    }

    func openStream(method: String, args: [String: JSONValue]) -> AsyncThrowingStream<JSONValue, Error> {
        let streamId = UUID().uuidString
        return AsyncThrowingStream<JSONValue, Error> { continuation in
            self.lock.lock()
            self.continuations[streamId] = continuation
            self.endpoints[streamId] = method
            self.lock.unlock()
        }
    }

    func sendItem(_ value: JSONValue, streamId: String) {}
    func endUplink(streamId: String) {}
    func cancel(streamId: String) {}

    /// Pushes one item to the first stream opened for `method`.
    func yield(_ value: JSONValue, to method: String) {
        lock.lock()
        let continuation = continuations.first { endpoints[$0.key] == method }?.value
        lock.unlock()
        continuation?.yield(value)
    }

    /// Ends the first stream opened for `method`.
    func finish(_ method: String, throwing error: Error? = nil) {
        lock.lock()
        let entry = continuations.first { endpoints[$0.key] == method }
        if let key = entry?.key {
            continuations.removeValue(forKey: key)
        }
        lock.unlock()
        guard let continuation = entry?.value else { return }
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }

    /// Every logical endpoint opened so far, in order.
    func openedMethods() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(endpoints.values)
    }
}

/// A fake unary carrier that records calls and replays queued outcomes.
final class FakeSender: RpcCalling, @unchecked Sendable {
    struct Call: Equatable, Sendable {
        let method: String
        let args: [String: JSONValue]
    }

    private let lock = NSLock()
    private var responses: [Result<JSONValue, Error>]
    private var calls: [Call] = []

    init(responses: [Result<JSONValue, Error>] = []) {
        self.responses = responses
    }

    var recordedCalls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func callJSON(_ method: String, _ args: [String: JSONValue], timeout: TimeInterval?) async throws -> JSONValue {
        lock.lock()
        calls.append(Call(method: method, args: args))
        let response: Result<JSONValue, Error>
        if responses.isEmpty {
            response = .success(.null)
        } else {
            response = responses.removeFirst()
        }
        lock.unlock()
        switch response {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        }
    }
}

/// Thread-safe collected `HostEvent`s (the broadcast is consumed off-actor).
final class EventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [HostEvent] = []

    func append(_ event: HostEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    var all: [HostEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func approvalEventIds() -> [String] {
        all.compactMap { event in
            if case .approval(let request) = event { return request.eventId }
            return nil
        }
    }

    var lostCount: Int {
        all.reduce(0) { count, event in
            if case .lost = event { return count + 1 }
            return count
        }
    }
}

// MARK: - Tests

/// CONTRACT §5.2/§5.3/§5.4 `$events` state machine, driven without a socket.
final class EventsStreamTests: XCTestCase {
    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testReadyTimeoutFailsTheGeneration() async throws {
        let mux = FakeMux()
        let stream = EventsStream(mux: mux, sender: FakeSender(), readyTimeout: 0.2, answerRetryDelay: 0.01)
        let box = EventBox()
        let collector = Task {
            for await event in stream.events { box.append(event) }
        }
        defer { collector.cancel() }

        do {
            _ = try await stream.open()
            XCTFail("expected a ready timeout")
        } catch {
            XCTAssertEqual((error as? DshError)?.code, DshError.Code.readyTimeout)
        }
        await waitUntil { box.lostCount == 1 }
        XCTAssertEqual(box.lostCount, 1)
        XCTAssertFalse(stream.isReady)
    }

    func testWaterfallIsRedeliveredWithTheSameEventIdAfterReconnect() async throws {
        let mux = FakeMux()
        let stream = EventsStream(mux: mux, sender: FakeSender(), readyTimeout: 1, answerRetryDelay: 0.01)
        let box = EventBox()
        let collector = Task {
            for await event in stream.events { box.append(event) }
        }
        defer { collector.cancel() }

        // Generation 1.
        let firstOpen = Task { try await stream.open() }
        await waitUntil { mux.openedMethods().contains(EventsStream.endpoint) }
        mux.yield(.object([
            "type": .string("ready"),
            "clientId": .string("c1"),
            "host": .object(["home": .string("/home/dsh")]),
        ]), to: EventsStream.endpoint)
        let firstClientId = try await firstOpen.value
        XCTAssertEqual(firstClientId, "c1")

        let waterfall = JSONValue.object([
            "type": .string("waterfall"),
            "event": .string("approval/request"),
            "eventId": .string("e1"),
            "agentId": .string("session-1"),
            "request": .object(["toolName": .string("bash")]),
        ])
        mux.yield(waterfall, to: EventsStream.endpoint)
        // A duplicate delivery inside one generation must not double the card.
        mux.yield(waterfall, to: EventsStream.endpoint)
        await waitUntil { !box.approvalEventIds().isEmpty }
        XCTAssertEqual(box.approvalEventIds(), ["e1"])

        // The socket dies: the generation is lost exactly once.
        mux.finish(EventsStream.endpoint, throwing: DshError.carrierLost("socket dropped"))
        await waitUntil { box.lostCount == 1 }
        XCTAssertEqual(box.lostCount, 1)
        XCTAssertFalse(stream.isReady)

        // Generation 2: ready must redeliver the still-pending waterfall.
        let secondOpen = Task { try await stream.open() }
        await waitUntil { mux.openedMethods().filter { $0 == EventsStream.endpoint }.count >= 2 }
        mux.yield(.object([
            "type": .string("ready"),
            "clientId": .string("c2"),
        ]), to: EventsStream.endpoint)
        let secondClientId = try await secondOpen.value
        XCTAssertEqual(secondClientId, "c2")

        await waitUntil { box.approvalEventIds().count == 2 }
        XCTAssertEqual(box.approvalEventIds(), ["e1", "e1"])
        XCTAssertEqual(stream.currentClientId, "c2")
    }

    func testAnswerRetriesAStaleGeneration() async throws {
        let mux = FakeMux()
        let stale = DshError(
            code: DshError.Code.eventStreamStale,
            message: "identifies no active event stream")
        let sender = FakeSender(responses: [
            .failure(stale),
            .success(.object(["ok": .bool(true)])),
        ])
        let stream = EventsStream(
            mux: mux,
            sender: sender,
            readyTimeout: 1,
            answerRetryDelay: 0.01,
            maxAnswerRetries: 2)

        let openTask = Task { try await stream.open() }
        await waitUntil { mux.openedMethods().contains(EventsStream.endpoint) }
        mux.yield(.object([
            "type": .string("ready"),
            "clientId": .string("c1"),
        ]), to: EventsStream.endpoint)
        _ = try await openTask.value

        try await stream.answer(eventId: "e1", outcome: .result(.string("allowed-once")))

        let calls = sender.recordedCalls
        XCTAssertEqual(calls.count, 2, "one stale failure is retried once")
        XCTAssertEqual(calls.first?.method, EventsStream.resultEndpoint)
        let firstArgs = calls.first?.args ?? [:]
        let lastArgs = calls.last?.args ?? [:]
        XCTAssertEqual(firstArgs["clientId"]?.stringValue, "c1")
        XCTAssertEqual(firstArgs["eventId"]?.stringValue, "e1")
        XCTAssertEqual(firstArgs["outcome"]?["kind"]?.stringValue, "result")
        XCTAssertEqual(lastArgs["clientId"]?.stringValue, "c1")
    }

    func testAnswerWithoutGenerationThrowsNotConnected() async {
        let stream = EventsStream(mux: FakeMux(), sender: FakeSender(), readyTimeout: 1)
        do {
            try await stream.answer(eventId: "e1", outcome: .next)
            XCTFail("expected a not-connected failure")
        } catch {
            XCTAssertEqual((error as? DshError)?.code, DshError.Code.notConnected)
        }
    }

    func testCancelRemovesThePendingWaterfall() async throws {
        let mux = FakeMux()
        let stream = EventsStream(mux: mux, sender: FakeSender(), readyTimeout: 1)
        let box = EventBox()
        let collector = Task {
            for await event in stream.events { box.append(event) }
        }
        defer { collector.cancel() }

        let openTask = Task { try await stream.open() }
        await waitUntil { mux.openedMethods().contains(EventsStream.endpoint) }
        mux.yield(.object(["type": .string("ready"), "clientId": .string("c1")]), to: EventsStream.endpoint)
        _ = try await openTask.value

        mux.yield(.object([
            "type": .string("waterfall"),
            "event": .string("user-questions/request"),
            "eventId": .string("q1"),
            "agentId": .string("session-1"),
            "request": .object(["questions": .array([])]),
        ]), to: EventsStream.endpoint)
        await waitUntil { !stream.pendingEventIds.isEmpty }
        XCTAssertEqual(stream.pendingEventIds, ["q1"])

        mux.yield(.object(["type": .string("cancel"), "eventId": .string("q1")]), to: EventsStream.endpoint)
        await waitUntil { stream.pendingEventIds.isEmpty }
        XCTAssertTrue(stream.pendingEventIds.isEmpty)

        let cancelled = box.all.contains { event in
            if case .cancelled(let eventId) = event { return eventId == "q1" }
            return false
        }
        XCTAssertTrue(cancelled)
    }
}

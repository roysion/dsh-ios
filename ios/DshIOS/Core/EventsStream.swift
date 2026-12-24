import Foundation

/// One forwarded Host event from the `$events` logical stream (CONTRACT §5.2).
///
/// Deliberately not `Sendable`: `.lost` carries an arbitrary `Error` exactly as
/// the frozen CONTRACT §6 declaration says, and the broadcast bus in
/// `EventBus` is the only thing that moves these across tasks.
public enum HostEvent {
    /// The opening item of a generation: later `$events/result` replies must
    /// carry this `clientId`.
    case ready(clientId: String)
    /// A one-way `api-session/*`, `plugin-manager/*`, … notification, verbatim
    /// (`{"type":"emit","event":"…","args":[…]}`).
    case emit(JSONValue)
    /// `approval/request` waterfall.
    case approval(ApprovalRequest)
    /// `user-questions/request` waterfall.
    case question(QuestionRequest)
    /// Any pending waterfall with this id was answered elsewhere or withdrawn.
    case cancelled(eventId: String)
    /// The generation is gone. The next `ready` starts a new one.
    case lost(Error)

    /// The failure behind `.lost`, normalized.
    public var dshError: DshError? {
        if case .lost(let error) = self { return DshError.normalize(error) }
        return nil
    }

    /// The event id of a waterfall or its cancellation.
    public var eventId: String? {
        switch self {
        case .approval(let request): return request.eventId
        case .question(let request): return request.eventId
        case .cancelled(let eventId): return eventId
        default: return nil
        }
    }
}

/// The frozen transport surface (CONTRACT §6).
///
/// `HostSession` is the production implementation. The UI depends on `call`
/// and `openStream` indirectly through `SessionApi`, and on `events` for
/// approvals/questions.
public protocol RpcTransport: AnyObject {
    func call<T: Decodable>(_ method: String, _ args: [String: JSONValue]) async throws -> T
    func openStream(method: String, args: [String: JSONValue]) -> AsyncThrowingStream<JSONValue, Error>
    func connect() async throws
    var events: AsyncStream<HostEvent> { get }
    func disconnect()
}

/// The answer to one pending waterfall (CONTRACT §5.3).
///
/// The Host's `$events/result` parser (`parseRemoteEventResult`) validates the
/// exact keys `clientId`, `eventId`, `outcome`; CONTRACT §5.3 spells the third
/// one `result`. The Host is authoritative, so this encodes `outcome`.
public enum EventOutcome: Equatable, Sendable {
    /// Delegate to another answerer; nothing is decided by this client.
    case next
    /// Claim the request with this value.
    ///
    /// * approval: `"allowed-once"` or `"rejected"` (a bare string);
    /// * questions: `{"answers":[…]}`.
    case result(JSONValue)
    /// Refuse with a structured error.
    case rejected(name: String, message: String, code: String?)

    public var jsonValue: JSONValue {
        switch self {
        case .next:
            return .object(["kind": .string("next")])
        case .result(let value):
            return .object(["kind": .string("result"), "value": value])
        case .rejected(let name, let message, let code):
            var error: [String: JSONValue] = [
                "name": .string(name),
                "message": .string(message),
            ]
            if let code { error["code"] = .string(code) }
            return .object(["kind": .string("rejected"), "error": .object(error)])
        }
    }
}

// MARK: - Approval

/// `approval/request`: a sensitive tool action waits for a human.
///
/// The same `eventId` is redelivered after every reconnect while the request
/// stays pending, and a `.cancelled(eventId:)` arrives once any client answers.
public struct ApprovalRequest: Identifiable, Equatable, Sendable {
    public let eventId: String
    /// Agent identity; equals the session id for ordinary sessions.
    public let sessionId: String
    public let toolName: String
    /// The exact `tool/call` being decided, when the asker had one.
    public let callId: String?
    /// Command/detail text when the asker supplied it (usually absent).
    public let command: String?
    /// Human-readable reason.
    public let reason: String?
    /// Free-form risk tag when the asker supplied one (usually absent).
    public let risk: String?
    /// Localized presentation text keyed by locale (`en` always present).
    public let displayReason: [String: String]
    /// The raw request payload, kept for diagnostics and forward compatibility.
    public let raw: JSONValue

    public var id: String { eventId }

    public init(
        eventId: String,
        sessionId: String,
        toolName: String,
        callId: String? = nil,
        command: String? = nil,
        reason: String? = nil,
        risk: String? = nil,
        displayReason: [String: String] = [:],
        raw: JSONValue = .object([:])
    ) {
        self.eventId = eventId
        self.sessionId = sessionId
        self.toolName = toolName
        self.callId = callId
        self.command = command
        self.reason = reason
        self.risk = risk
        self.displayReason = displayReason
        self.raw = raw
    }

    /// The best text to show: localized display reason, else `reason`.
    public func describe(_ locale: String = "en") -> String {
        displayReason[locale] ?? displayReason["en"] ?? reason ?? "Allow \(toolName)?"
    }
}

/// What the user answered on an approval card.
///
/// rc.2 has no "always allow" wire outcome: `allowSimilar` and `allowSession`
/// answer `allowed-once` and install a client-side policy in `ChatModel`, so the
/// Host never sees a permission it does not support.
public enum ApprovalDecision: String, Equatable, Sendable, CaseIterable {
    /// Allow this one call.
    case allowOnce
    /// Allow this tool for the rest of the session (client-side policy).
    case allowSimilar
    /// Allow every tool for the rest of the session (client-side policy).
    case allowSession
    /// Reject: the tool call fails for the model.
    case reject

    /// The `$events/result` outcome for this decision.
    public var outcome: EventOutcome {
        switch self {
        case .allowOnce, .allowSimilar, .allowSession:
            return .result(.string("allowed-once"))
        case .reject:
            return .result(.string("rejected"))
        }
    }

    /// Whether this decision installs a client-side auto-approval policy.
    public var installsPolicy: Bool {
        self == .allowSimilar || self == .allowSession
    }
}

// MARK: - Questions

/// `user-questions/request`: the `ask_user_question` tool waits for answers.
public struct QuestionRequest: Identifiable, Equatable, Sendable {
    public let eventId: String
    public let sessionId: String
    public let questions: [Question]
    /// Tool call the question card is keyed by.
    public let waitCallId: String?
    /// Foreground timed wait: unanswered it times out on the Host.
    public let timed: Bool
    public let raw: JSONValue

    public var id: String { eventId }

    public init(
        eventId: String,
        sessionId: String,
        questions: [Question],
        waitCallId: String? = nil,
        timed: Bool = false,
        raw: JSONValue = .object([:])
    ) {
        self.eventId = eventId
        self.sessionId = sessionId
        self.questions = questions
        self.waitCallId = waitCallId
        self.timed = timed
        self.raw = raw
    }

    /// One question and its options.
    public struct Question: Identifiable, Equatable, Sendable {
        public let id: String
        public let question: String
        /// Markdown detail (the plan text for `intent.kind == "plan-review"`).
        public let detail: String?
        public let header: String?
        public let options: [Option]
        public let multiSelect: Bool
        /// Whether a free-form answer is accepted. DSH always accepts `custom`.
        public let allowsCustom: Bool

        public init(
            id: String,
            question: String,
            detail: String? = nil,
            header: String? = nil,
            options: [Option] = [],
            multiSelect: Bool = false,
            allowsCustom: Bool = true
        ) {
            self.id = id
            self.question = question
            self.detail = detail
            self.header = header
            self.options = options
            self.multiSelect = multiSelect
            self.allowsCustom = allowsCustom
        }
    }

    /// One selectable option.
    public struct Option: Identifiable, Equatable, Sendable {
        public let label: String
        public let description: String?

        public var id: String { label }

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }
}

/// The user's answer to one question.
public struct QuestionAnswer: Equatable, Sendable {
    public let questionId: String
    /// Selected option labels (empty when `custom` replaces a single choice).
    public let selected: [String]
    public let custom: String?

    public init(questionId: String, selected: [String], custom: String? = nil) {
        self.questionId = questionId
        self.selected = selected
        self.custom = custom
    }

    /// Wire form accepted by the Host's question waterfall.
    public var jsonValue: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(questionId),
            "selected": .array(selected.map { .string($0) }),
        ]
        if let custom, !custom.isEmpty { object["custom"] = .string(custom) }
        return .object(object)
    }

    /// The `$events/result` outcome that answers a question request.
    public static func outcome(_ answers: [QuestionAnswer]) -> EventOutcome {
        .result(.object(["answers": .array(answers.map { $0.jsonValue })]))
    }
}

// MARK: - Broadcast

/// A tiny multi-subscriber stream bus.
///
/// `$events` has several consumers (the transcript model, the session list, the
/// approval UI) and a single `AsyncStream` instance would split values between
/// them, so every `events` access subscribes afresh.
final class EventBus: @unchecked Sendable {
    private let lock = NSLock()
    private var sinks: [UInt64: AsyncStream<HostEvent>.Continuation] = [:]
    private var nextId: UInt64 = 0
    private var closed = false

    func subscribe() -> AsyncStream<HostEvent> {
        lock.lock()
        if closed {
            lock.unlock()
            return AsyncStream<HostEvent> { continuation in continuation.finish() }
        }
        nextId += 1
        let identifier = nextId
        lock.unlock()

        return AsyncStream<HostEvent> { continuation in
            self.lock.lock()
            if self.closed {
                self.lock.unlock()
                continuation.finish()
                return
            }
            self.sinks[identifier] = continuation
            self.lock.unlock()
            continuation.onTermination = { @Sendable _ in
                self.lock.lock()
                self.sinks.removeValue(forKey: identifier)
                self.lock.unlock()
            }
        }
    }

    func send(_ event: HostEvent) {
        lock.lock()
        let destinations = Array(sinks.values)
        lock.unlock()
        for continuation in destinations { continuation.yield(event) }
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    func finish() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let destinations = Array(sinks.values)
        sinks = [:]
        lock.unlock()
        for continuation in destinations { continuation.finish() }
    }
}

/// One pending `open()` ready wait.
private actor ReadyWaiter {
    private var outcome: Result<String, DshError>?
    private var continuations: [CheckedContinuation<Result<String, DshError>, Never>] = []

    func wait() async -> Result<String, DshError> {
        if let outcome { return outcome }
        return await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    /// Resolves once; later calls are ignored.
    func resolve(_ result: Result<String, DshError>) {
        guard outcome == nil else { return }
        outcome = result
        let pending = continuations
        continuations = []
        for continuation in pending { continuation.resume(returning: result) }
    }
}

// MARK: - Events stream

/// The `$events` state machine of one Host connection generation.
///
/// Lifecycle (CONTRACT §5.2, §5.4):
/// 1. `open()` opens the `$events` logical stream and waits for its first item,
///    which must be `{"type":"ready","clientId":…,"host":{"home":…}}`.
/// 2. While ready, `emit`/`waterfall`/`cancel` items are published on `events`.
/// 3. Pending waterfalls are remembered by `eventId` and **re-delivered with the
///    same id** when the next generation becomes ready (the Host also replays
///    them; both paths are deduplicated per generation).
/// 4. Any terminal condition — `$events` ended, a malformed item, the ready
///    deadline, the socket dropping — clears the generation, fails all waiters
///    and reports `.lost` exactly once.
///
/// Answers go through `$events/result` with the **current** generation's
/// `clientId`; a stale answer (message `identifies no active event stream`) is
/// retried up to `maxAnswerRetries` times.
public final class EventsStream: @unchecked Sendable {
    /// The Gateway-internal logical endpoint.
    public static let endpoint = "$events"
    /// The unary endpoint that settles a pending waterfall.
    public static let resultEndpoint = "$events/result"

    public let readyTimeout: TimeInterval
    public let answerRetryDelay: TimeInterval
    public let maxAnswerRetries: Int

    private let mux: any MuxStreaming
    private let sender: any RpcCalling
    /// Replaceable: `close()` finishes the bus permanently, and a reconnect that
    /// reused the finished one left every subscriber with an already-ended stream
    /// (so the model never saw `.ready` again).
    private var bus = EventBus()
    private let logger: (@Sendable (String) -> Void)?

    private let lock = NSLock()
    private var pump: Task<Void, Never>?
    private var clientId: String?
    private var home: String?
    private var generation = 0
    private var lostGeneration = -1
    private var pending: [String: HostEvent] = [:]
    private var handledThisGeneration: Set<String> = []
    private var readyWaiter: ReadyWaiter?
    private var _onLoss: (@Sendable (DshError) -> Void)?

    public init(
        mux: any MuxStreaming,
        sender: any RpcCalling,
        readyTimeout: TimeInterval = 15,
        answerRetryDelay: TimeInterval = 0.3,
        maxAnswerRetries: Int = 2,
        logger: (@Sendable (String) -> Void)? = nil
    ) {
        self.mux = mux
        self.sender = sender
        self.readyTimeout = readyTimeout
        self.answerRetryDelay = answerRetryDelay
        self.maxAnswerRetries = max(0, maxAnswerRetries)
        self.logger = logger
    }

    /// Every `$events` item, broadcast: each access is a new subscription.
    public var events: AsyncStream<HostEvent> { bus.subscribe() }

    /// Installs the generation-loss callback (one per loss).
    public func setLossHandler(_ handler: (@Sendable (DshError) -> Void)?) {
        lock.lock()
        _onLoss = handler
        lock.unlock()
    }

    /// The current generation's `clientId`, or `nil` while not ready.
    public var currentClientId: String? {
        lock.lock()
        defer { lock.unlock() }
        return clientId
    }

    /// The Host home announced with `ready` (used to abbreviate paths).
    public var currentHome: String? {
        lock.lock()
        defer { lock.unlock() }
        return home
    }

    /// Monotonic generation counter; increments on every `open()` attempt.
    public var currentGeneration: Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    /// Whether a generation is ready right now.
    public var isReady: Bool { currentClientId != nil }

    /// Pending waterfall ids in arrival order (diagnostics/UI restoration).
    public var pendingEventIds: [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(pending.keys)
    }

    /// Opens `$events` for the current socket and resolves after `ready`.
    ///
    /// - Returns: the generation's `clientId`.
    /// - Throws: `DshError` when the stream fails first, the 15 s ready deadline
    ///   expires, or the socket is not connected. In every case the generation
    ///   is invalidated and `.lost` is published.
    @discardableResult
    public func open() async throws -> String {
        let waiter = ReadyWaiter()
        lock.lock()
        if bus.isClosed {
            // `finish()` cannot be undone, so a generation after a `close()`
            // (host remove/revoke/re-pair, then reconnect) needs a fresh bus or
            // every subscriber gets an immediately finished stream.
            bus = EventBus()
        }
        pump?.cancel()
        pump = nil
        // A caller still waiting on the previous generation would otherwise wait
        // forever: nothing else ever resolves its waiter.
        let supersededWaiter = readyWaiter
        readyWaiter = waiter
        handledThisGeneration = []
        clientId = nil
        home = nil
        generation += 1
        let openedGeneration = generation
        lock.unlock()
        Task { await supersededWaiter?.resolve(.failure(DshError.closed("superseded by a newer $events generation"))) }

        let stream = mux.openStream(method: EventsStream.endpoint, args: [:])
        let task = Task { [weak self] in
            do {
                for try await item in stream {
                    self?.handle(item, generation: openedGeneration)
                }
                // The pump reports against the generation it was opened for: after
                // a reconnect its tail must not kill the fresh generation.
                self?.handleLoss(DshError.carrierLost("$events stream ended"), generation: openedGeneration)
            } catch {
                self?.handleLoss(DshError.normalize(error), generation: openedGeneration)
            }
        }
        lock.lock()
        // Only the newest generation owns the pump. Two overlapping `open()` calls —
        // a pull-to-refresh landing while a reconnect is already establishing —
        // otherwise left the loser's task unreferenced and running, feeding old
        // generation emits into the new bus (duplicate approvals, duplicate emits).
        if openedGeneration == generation {
            pump = task
        } else {
            task.cancel()
        }
        lock.unlock()

        let deadline = Task { [weak self] in
            let seconds = max(0.05, self?.readyTimeout ?? 15)
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.expireReady(seconds: seconds)
        }
        defer { deadline.cancel() }

        switch await waiter.wait() {
        case .success(let clientId):
            return clientId
        case .failure(let error):
            throw error
        }
    }

    /// Drops the generation without waiting for the socket to notice.
    public func close() {
        lock.lock()
        pump?.cancel()
        pump = nil
        let waiter = readyWaiter
        readyWaiter = nil
        clientId = nil
        home = nil
        let handler = _onLoss
        _onLoss = nil
        lock.unlock()
        Task { await waiter?.resolve(.failure(.closed())) }
        bus.finish()
        _ = handler
    }

    // MARK: Answering

    /// Settles one pending waterfall with the current generation's `clientId`.
    ///
    /// A stale-generation answer is retried (default: twice, 300 ms apart) so a
    /// reconnect that happened between rendering the card and tapping it still
    /// lands. The Host answers `ok` even when the request was already settled.
    public func answer(eventId: String, outcome: EventOutcome) async throws {
        var lastError: DshError?
        let attempts = maxAnswerRetries + 1
        for attempt in 0..<attempts {
            guard let activeClientId = currentClientId else {
                throw DshError.notConnected("no active $events generation to answer on")
            }
            let args: [String: JSONValue] = [
                "clientId": .string(activeClientId),
                "eventId": .string(eventId),
                "outcome": outcome.jsonValue,
            ]
            do {
                _ = try await sender.callJSON(EventsStream.resultEndpoint, args, timeout: nil)
                resolvePending(eventId: eventId)
                return
            } catch {
                let failure = DshError.normalize(error)
                lastError = failure
                let isLast = attempt == attempts - 1
                if isLast || !EventsStream.isStaleStreamFailure(failure) {
                    throw failure
                }
                logger?("$events/result: stale generation for \(eventId), retrying")
                let delay = max(0.05, answerRetryDelay) * Double(attempt + 1)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        throw lastError ?? DshError(
            code: DshError.Code.eventStreamStale,
            message: "could not answer \(eventId)")
    }

    /// Forgets a pending waterfall locally (after this client answered it).
    public func resolvePending(eventId: String) {
        lock.lock()
        let known = pending.removeValue(forKey: eventId) != nil
        handledThisGeneration.insert(eventId)
        lock.unlock()
        if known {
            bus.send(.cancelled(eventId: eventId))
        }
    }

    /// Whether an `$events/result` failure means "that clientId generation is
    /// gone", which is safe to retry on the current generation.
    public static func isStaleStreamFailure(_ error: DshError) -> Bool {
        if error.code == DshError.Code.eventStreamStale { return true }
        if error.message.contains("identifies no active event stream") { return true }
        return false
    }

    // MARK: Frame handling

    private func handle(_ item: JSONValue, generation openedGeneration: Int) {
        lock.lock()
        let current = generation
        lock.unlock()
        // A superseded pump keeps yielding until it observes its cancellation; its
        // items belong to an older generation and must not reach the current bus.
        guard openedGeneration == current else { return }
        guard let object = item.objectValue, let type = object["type"]?.stringValue else {
            handleLoss(.protocolFailure("$events item is not an object"), generation: openedGeneration)
            return
        }
        switch type {
        case "ready":
            handleReady(object)
        case "emit":
            bus.send(.emit(item))
        case "waterfall":
            handleWaterfall(object)
        case "cancel":
            handleCancel(object)
        default:
            // A newer Host may add item kinds; forward them untouched rather
            // than killing the generation.
            bus.send(.emit(item))
        }
    }

    private func handleReady(_ object: [String: JSONValue]) {
        guard let readyClientId = object["clientId"]?.stringValue, !readyClientId.isEmpty else {
            handleLoss(.protocolFailure("$events ready item has no clientId"))
            return
        }
        let readyHome = object["host"]?.objectValue?["home"]?.stringValue

        lock.lock()
        if clientId != nil {
            // A duplicate ready for the same generation is ignored.
            lock.unlock()
            return
        }
        clientId = readyClientId
        home = readyHome
        let waiter = readyWaiter
        readyWaiter = nil
        let pendingEvents = pending.values.sorted { ($0.eventId ?? "") < ($1.eventId ?? "") }
        lock.unlock()

        logger?("$events: ready (generation \(currentGeneration))")
        bus.send(.ready(clientId: readyClientId))
        Task { await waiter?.resolve(.success(readyClientId)) }

        // Re-deliver pending waterfalls under the same eventId. The Host also
        // replays them; `deliver` dedupes per generation.
        for event in pendingEvents { deliver(event, eventId: event.eventId) }
    }

    private func handleWaterfall(_ object: [String: JSONValue]) {
        guard let eventId = object["eventId"]?.stringValue, !eventId.isEmpty else {
            handleLoss(.protocolFailure("$events waterfall has no eventId"))
            return
        }
        // Host shape: {"type":"waterfall","event":"approval/request",
        //              "eventId":…,"agentId":…,"request":{…}}
        // CONTRACT §5.2 shape: `event` is the object itself.
        let eventName: String
        let request: JSONValue
        var agentId = object["agentId"]?.stringValue ?? ""
        if let name = object["event"]?.stringValue {
            eventName = name
            request = object["request"] ?? .null
        } else if let nested = object["event"]?.objectValue {
            eventName = nested["type"]?.stringValue ?? ""
            request = object["event"] ?? .null
            if agentId.isEmpty { agentId = nested["agentId"]?.stringValue ?? "" }
        } else {
            handleLoss(.protocolFailure("$events waterfall has no event"))
            return
        }

        switch eventName {
        case "approval/request":
            let display = request.object("displayReason") ?? [:]
            var localized: [String: String] = [:]
            for (locale, value) in display {
                if let text = value.stringValue { localized[locale] = text }
            }
            let approval = ApprovalRequest(
                eventId: eventId,
                sessionId: agentId,
                toolName: request.string("toolName") ?? "tool",
                callId: request.string("callId"),
                command: request.string("command"),
                reason: request.string("reason"),
                risk: request.string("risk"),
                displayReason: localized,
                raw: request)
            deliver(.approval(approval), eventId: eventId)
        case "user-questions/request":
            let questions = (request.array("questions") ?? []).enumerated().map { index, value in
                EventsStream.parseQuestion(value, index: index)
            }
            let wait = request.object("wait") ?? [:]
            let questionRequest = QuestionRequest(
                eventId: eventId,
                sessionId: agentId,
                questions: questions,
                waitCallId: wait["callId"]?.stringValue,
                timed: wait["timed"]?.boolValue == true,
                raw: request)
            deliver(.question(questionRequest), eventId: eventId)
        default:
            // An unknown waterfall must stay visible; it is not auto-answered.
            var frame: [String: JSONValue] = [
                "type": .string("waterfall"),
                "event": .string(eventName),
                "eventId": .string(eventId),
                "request": request,
            ]
            if !agentId.isEmpty { frame["agentId"] = .string(agentId) }
            bus.send(.emit(.object(frame)))
        }
    }

    private func handleCancel(_ object: [String: JSONValue]) {
        guard let eventId = object["eventId"]?.stringValue, !eventId.isEmpty else { return }
        lock.lock()
        pending.removeValue(forKey: eventId)
        handledThisGeneration.remove(eventId)
        lock.unlock()
        bus.send(.cancelled(eventId: eventId))
    }

    /// Publishes a waterfall event at most once per generation.
    private func deliver(_ event: HostEvent, eventId: String?) {
        if let eventId {
            lock.lock()
            if handledThisGeneration.contains(eventId) {
                lock.unlock()
                return
            }
            handledThisGeneration.insert(eventId)
            switch event {
            case .approval, .question:
                pending[eventId] = event
            default:
                break
            }
            lock.unlock()
        }
        bus.send(event)
    }

    // MARK: Loss

    private func expireReady(seconds: TimeInterval) {
        lock.lock()
        let alreadyReady = clientId != nil
        let waiter = readyWaiter
        readyWaiter = nil
        lock.unlock()
        guard !alreadyReady else { return }
        let error = DshError.readyTimedOut(seconds)
        Task { await waiter?.resolve(.failure(error)) }
        handleLoss(error)
    }

    /// Invalidates the generation and reports `.lost` once.
    private func handleLoss(_ error: DshError, generation reportedGeneration: Int? = nil) {
        lock.lock()
        let thisGeneration = reportedGeneration ?? generation
        // A superseded pump belongs to an older generation; its loss is already
        // history and must not tear down the current one.
        if reportedGeneration != nil && thisGeneration != generation {
            lock.unlock()
            return
        }
        if lostGeneration == thisGeneration {
            lock.unlock()
            return
        }
        lostGeneration = thisGeneration
        pump?.cancel()
        pump = nil
        let waiter = readyWaiter
        readyWaiter = nil
        clientId = nil
        home = nil
        let handler = _onLoss
        lock.unlock()

        logger?("$events: generation lost: \(error)")
        Task { await waiter?.resolve(.failure(error)) }
        bus.send(.lost(error))
        handler?(error)
    }

    // MARK: Parsing helpers

    /// `index` only names a question the Host left without an `id`: two id-less
    /// questions shared one selection state in the card, and the answer could not
    /// be routed back at all.
    private static func parseQuestion(_ value: JSONValue, index: Int) -> QuestionRequest.Question {
        let options = (value.array("options") ?? []).map { option in
            QuestionRequest.Option(
                label: option.string("label") ?? "",
                description: option.string("description"))
        }
        let intent = value.object("intent") ?? [:]
        let isPlanReview = intent["kind"]?.stringValue == "plan-review"
        let identifier = value.string("id") ?? ""
        return QuestionRequest.Question(
            id: identifier.isEmpty ? "q\(index)" : identifier,
            question: value.string("question") ?? "",
            detail: value.string("detail"),
            header: value.string("header"),
            options: options,
            multiSelect: value.bool("multiSelect") == true,
            // The Host accepts `custom` on every question; the plan-review
            // intent also accepts a free-form comment.
            allowsCustom: value.bool("allowsCustom") ?? (value.bool("multiSelect") != true || isPlanReview))
    }
}

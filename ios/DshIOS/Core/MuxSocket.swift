import Foundation

/// A Host-side logical-stream failure: `{"type":"error","streamId":…,"error":{…}}`.
public struct MuxFailure: Equatable, Sendable {
    public let code: String
    public let message: String
    public let details: JSONValue

    public init(code: String, message: String, details: JSONValue = .object([:])) {
        self.code = code
        self.message = message
        self.details = details
    }

    /// Decodes `{"code","message","details"}`; `nil` when malformed.
    public init?(json: JSONValue) {
        guard let object = json.objectValue,
              let code = object["code"]?.stringValue,
              let message = object["message"]?.stringValue else { return nil }
        self.init(code: code, message: message, details: object["details"] ?? .object([:]))
    }

    /// The `DshError` a consumer sees for this stream failure.
    public func asDshError() -> DshError {
        .remote(code: code, message: message, details: details.objectValue ?? [:])
    }
}

/// A frame this client sends on `/api/remote.mux` (CONTRACT §5.1).
///
/// The Host's own parser (`parseRemoteStreamClientMessage`) requires the exact
/// keys `open/streamId/endpoint/payload`, `item/streamId/value?`,
/// `end/streamId`, `cancel/streamId`. CONTRACT §5.1 spells the open target
/// `method`; the Host only accepts `endpoint`, so that is what is encoded here.
public enum MuxClientFrame: Equatable, Sendable {
    case open(streamId: String, endpoint: String, args: [String: JSONValue])
    case item(streamId: String, value: JSONValue?)
    case end(streamId: String)
    case cancel(streamId: String)

    public var streamId: String {
        switch self {
        case .open(let streamId, _, _): return streamId
        case .item(let streamId, _): return streamId
        case .end(let streamId): return streamId
        case .cancel(let streamId): return streamId
        }
    }

    public var jsonValue: JSONValue {
        switch self {
        case .open(let streamId, let endpoint, let args):
            return .object([
                "type": .string("open"),
                "streamId": .string(streamId),
                "endpoint": .string(endpoint),
                "payload": .object(["args": .object(args)]),
            ])
        case .item(let streamId, let value):
            if let value {
                return .object([
                    "type": .string("item"),
                    "streamId": .string(streamId),
                    "value": value,
                ])
            }
            return .object([
                "type": .string("item"),
                "streamId": .string(streamId),
            ])
        case .end(let streamId):
            return .object([
                "type": .string("end"),
                "streamId": .string(streamId),
            ])
        case .cancel(let streamId):
            return .object([
                "type": .string("cancel"),
                "streamId": .string(streamId),
            ])
        }
    }

    public func encodedString() throws -> String {
        try jsonValue.encodedString()
    }
}

/// A frame the Host sends on `/api/remote.mux` (CONTRACT §5.1).
///
/// Tolerances, all one-way:
/// * the Host spells the downlink payload `value`; CONTRACT spells it `item` —
///   both decode;
/// * an `item` frame without `value` is a valid `undefined` uplink echo.
public enum MuxServerFrame: Equatable, Sendable {
    case item(streamId: String, value: JSONValue?)
    case error(streamId: String, failure: MuxFailure)
    case end(streamId: String)

    public var streamId: String {
        switch self {
        case .item(let streamId, _): return streamId
        case .error(let streamId, _): return streamId
        case .end(let streamId): return streamId
        }
    }

    /// Decodes one frame; `nil` when it is not a stream frame this client knows.
    public init?(json: JSONValue) {
        guard let object = json.objectValue,
              let type = object["type"]?.stringValue,
              let streamId = object["streamId"]?.stringValue,
              !streamId.isEmpty else { return nil }
        switch type {
        case "item":
            self = .item(streamId: streamId, value: object["value"] ?? object["item"])
        case "end":
            self = .end(streamId: streamId)
        case "error":
            guard let failure = MuxFailure(json: object["error"] ?? .null) else { return nil }
            self = .error(streamId: streamId, failure: failure)
        default:
            return nil
        }
    }
}

/// Direction label for the raw-frame logger hook.
public enum MuxFrameDirection: String, Sendable {
    case inbound
    case outbound
}

/// The logical-stream surface `EventsStream` and the tests need.
///
/// `MuxSocket` is the production implementation; a fake in the test bundle
/// drives the `$events` state machine without any network.
public protocol MuxStreaming: AnyObject, Sendable {
    var isConnected: Bool { get }
    func connect() async throws
    func disconnect()
    func openStream(method: String, args: [String: JSONValue]) -> AsyncThrowingStream<JSONValue, Error>
    func sendItem(_ value: JSONValue, streamId: String)
    func endUplink(streamId: String)
    func cancel(streamId: String)
}

/// `URLSessionWebSocketTask` wrapper for `WS /api/remote.mux`.
///
/// One socket carries every logical stream (CONTRACT §5.1). Frames are JSON
/// text; the downlink vocabulary is `item`/`end`/`error`, and uplink items and
/// half-close are supported because `session/follow` methods in later Host
/// versions read an uplink.
///
/// Responsibilities kept here, below the generation machinery:
/// * open the upgrade with the same bearer identity as unary calls;
/// * decode frames and route them to per-stream `AsyncThrowingStream`s;
/// * fail every live stream exactly once when the socket dies;
/// * propagate stream cancellation into a `cancel` frame;
/// * publish raw frames to an optional logger hook.
public final class MuxSocket: MuxStreaming, @unchecked Sendable {
    /// The only WebSocket route the plugin proxies (CONTRACT §2).
    public static let muxPath = "/api/remote.mux"
    /// Seconds of inbound silence before a keepalive ping is sent.
    static let pingInterval: Double = 15
    /// How long a ping may go unanswered before the socket is declared dead.
    static let pongDeadline: Double = 10

    public let origin: URL
    public let auth: any DeviceAuth
    public let urlSession: URLSession

    private let logger: (@Sendable (String) -> Void)?
    private let frameLogger: (@Sendable (MuxFrameDirection, JSONValue) -> Void)?

    private let lock = NSLock()
    private var webSocket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var sendChain: Task<Void, Never>?
    /// The socket ``sendChain`` belongs to.
    ///
    /// The write chain used to be process-wide. `Task.value` cannot be cancelled
    /// and `URLSessionWebSocketTask.send` on a dead socket does not fail fast, so
    /// after a reconnect the new socket's `open` frame queued behind a send that
    /// would never return: `$events` never became ready, the 15 s ready deadline
    /// fired, the supervisor reconnected, and the transcript stopped updating for
    /// good. A chain from an older socket is dropped instead of awaited.
    private var sendChainSocket: URLSessionWebSocketTask?
    /// Keepalive ping loop for the current socket.
    ///
    /// A half-open socket never reports an error: the Wi-Fi changed, the NAT entry
    /// expired, or the Host went away without a close frame, and `receive()` simply
    /// never returns. Without a ping the app stayed "connected" forever with a
    /// transcript that could not update again — only killing it helped.
    private var livenessTask: Task<Void, Never>?
    /// Epoch seconds of the last inbound frame or answered ping.
    private var lastHeardAt: Double = 0
    private var sinks: [String: AsyncThrowingStream<JSONValue, Error>.Continuation] = [:]
    private var closed = false

    /// Called once per socket loss, after every stream has failed.
    private var _onLoss: (@Sendable (DshError) -> Void)?

    public init(
        origin: URL,
        auth: any DeviceAuth,
        urlSession: URLSession? = nil,
        logger: (@Sendable (String) -> Void)? = nil,
        frameLogger: (@Sendable (MuxFrameDirection, JSONValue) -> Void)? = nil
    ) {
        self.origin = origin
        self.auth = auth
        self.urlSession = urlSession ?? HttpCarrier.makeSession()
        self.logger = logger
        self.frameLogger = frameLogger
    }

    /// Installs the loss callback; replaces a previous one.
    public func setLossHandler(_ handler: (@Sendable (DshError) -> Void)?) {
        lock.lock()
        _onLoss = handler
        lock.unlock()
    }

    // MARK: MuxStreaming

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return webSocket != nil && !closed
    }

    /// Builds the `ws://` or `wss://` upgrade URL for an HTTP(S) origin.
    public static func websocketURL(origin: URL) -> URL? {
        guard var components = URLComponents(string: OriginKey.normalized(origin)) else { return nil }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        case "ws", "wss": break
        default: return nil
        }
        let prefix = components.path
        components.path = (prefix.isEmpty || prefix == "/" ? "" : prefix) + muxPath
        return components.url
    }

    public func connect() async throws {
        let session: AuthSession
        if let current = await auth.currentSession(), current.isValid() {
            session = current
        } else {
            do {
                session = try await auth.renewSession()
            } catch {
                throw DshError.normalize(error)
            }
        }
        let deviceId = await auth.deviceId()
        guard let url = MuxSocket.websocketURL(origin: origin) else {
            throw DshError(code: RpcEnvelopeError.invalidEndpoint, message: "invalid origin \(origin)")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(session.sessionToken)", forHTTPHeaderField: "Authorization")
        request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")

        lock.lock()
        let stale = webSocket
        webSocket = nil
        closed = false
        receiveTask?.cancel()
        receiveTask = nil
        livenessTask?.cancel()
        livenessTask = nil
        lock.unlock()
        stale?.cancel(with: .goingAway, reason: nil)

        let task = urlSession.webSocketTask(with: request)
        lock.lock()
        if closed {
            lock.unlock()
            task.cancel(with: .goingAway, reason: nil)
            throw DshError.closed("mux socket was closed while connecting")
        }
        webSocket = task
        lock.unlock()
        task.resume()
        startReceiveLoop(task)
        startLiveness(task)
        logger?("mux: connecting \(url.absoluteString)")
    }

    public func disconnect() {
        lock.lock()
        closed = true
        let task = webSocket
        webSocket = nil
        let pending = sinks
        sinks = [:]
        receiveTask?.cancel()
        receiveTask = nil
        livenessTask?.cancel()
        livenessTask = nil
        sendChain?.cancel()
        sendChain = nil
        lock.unlock()
        task?.cancel(with: .goingAway, reason: nil)
        for (_, sink) in pending {
            sink.finish(throwing: DshError.closed("mux socket closed"))
        }
    }

    public func openStream(method: String, args: [String: JSONValue]) -> AsyncThrowingStream<JSONValue, Error> {
        let streamId = UUID().uuidString
        return AsyncThrowingStream<JSONValue, Error> { continuation in
            lock.lock()
            let usable = webSocket != nil && !closed
            if usable {
                sinks[streamId] = continuation
            }
            lock.unlock()
            guard usable else {
                continuation.finish(throwing: DshError.notConnected("mux socket is not connected"))
                return
            }
            continuation.onTermination = { @Sendable [weak self] termination in
                self?.handleTermination(streamId: streamId, termination: termination)
            }
            enqueue(.open(streamId: streamId, endpoint: method, args: args))
        }
    }

    public func sendItem(_ value: JSONValue, streamId: String) {
        enqueue(.item(streamId: streamId, value: value))
    }

    public func endUplink(streamId: String) {
        enqueue(.end(streamId: streamId))
    }

    public func cancel(streamId: String) {
        enqueue(.cancel(streamId: streamId))
    }

    /// Sends one prebuilt frame (diagnostics/tests).
    public func send(frame: MuxClientFrame) {
        enqueue(frame)
    }

    // MARK: Receive

    private func startReceiveLoop(_ task: URLSessionWebSocketTask) {
        let worker = Task { [weak self] in
            while true {
                if Task.isCancelled { return }
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await task.receive()
                } catch {
                    self?.handleSocketFailure(task, error: error)
                    return
                }
                self?.handle(message)
            }
        }
        lock.lock()
        receiveTask = worker
        lock.unlock()
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case .string(let text):
            handleText(text)
        case .data(let data):
            handleText(String(decoding: data, as: UTF8.self))
        @unknown default:
            // Not fatal: the receive loop keeps going and the streams stay up.
            logger?("mux: ignored an unsupported WebSocket message kind")
        }
    }

    // MARK: Liveness

    /// Pings an idle socket and fails it when the peer stops answering.
    /// @param task - the socket this loop belongs to.
    private func startLiveness(_ task: URLSessionWebSocketTask) {
        livenessTask?.cancel()
        lastHeardAt = Date().timeIntervalSince1970
        livenessTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(MuxSocket.pingInterval * 1_000_000_000))
                if Task.isCancelled { return }
                guard let self else { return }
                // Only an idle socket is probed: a busy one already proves itself
                // with every frame, and a ping on top of that is wasted traffic.
                let idle = Date().timeIntervalSince1970 - self.lastHeardAt
                if idle < MuxSocket.pingInterval { continue }
                if let failure = await self.ping(task) {
                    self.handleSocketFailure(task, error: failure)
                    return
                }
                self.lastHeardAt = Date().timeIntervalSince1970
            }
        }
    }

    /// Sends one ping and waits for its pong, bounded by ``pongDeadline``.
    /// @param task - the socket to ping.
    /// @returns the failure when the peer did not answer, else `nil`.
    private func ping(_ task: URLSessionWebSocketTask) async -> DshError? {
        await withCheckedContinuation { continuation in
            let once = MuxOnce()
            task.sendPing { error in
                once.run {
                    continuation.resume(returning: error.map { DshError.normalize($0) })
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + MuxSocket.pongDeadline) {
                once.run {
                    continuation.resume(returning: DshError(
                        code: DshError.Code.offline,
                        message: "mux keepalive: no pong within \(Int(MuxSocket.pongDeadline)) s"))
                }
            }
        }
    }

    private func handleText(_ text: String) {
        // Anything inbound — a frame, a stream end, even one this build cannot
        // parse — proves the peer is still there.
        lastHeardAt = Date().timeIntervalSince1970
        guard let json = try? JSONValue.decode(from: text) else {
            // One unrecognised frame used to tear the whole socket down. A proxy
            // in front of the Host can inject a plain-text notice, and a newer
            // Host can add a frame kind this build does not know: that turned one
            // unexpected message into an endless reconnect loop, during which the
            // transcript never updated. A frame this client cannot use is dropped.
            logger?("mux: dropped a non-JSON frame (\(text.count) chars)")
            return
        }
        frameLogger?(.inbound, json)
        guard let frame = MuxServerFrame(json: json) else {
            let streamId = json.objectValue?["streamId"]?.stringValue ?? "?"
            logger?("mux: dropped an unrecognised frame for stream \(streamId)")
            return
        }
        deliver(frame)
    }

    private func deliver(_ frame: MuxServerFrame) {
        lock.lock()
        let sink = sinks[frame.streamId]
        if isTerminal(frame) {
            sinks.removeValue(forKey: frame.streamId)
        }
        lock.unlock()

        guard let sink else {
            // A frame for a stream this client already finished is dropped
            // (the Host does the same for late uplink frames).
            logger?("mux: dropped a frame for unknown stream \(frame.streamId)")
            return
        }
        switch frame {
        case .item(_, let value):
            sink.yield(value ?? .null)
        case .end:
            sink.finish()
        case .error(_, let failure):
            sink.finish(throwing: failure.asDshError())
        }
    }

    private func isTerminal(_ frame: MuxServerFrame) -> Bool {
        switch frame {
        case .item: return false
        case .end, .error: return true
        }
    }

    // MARK: Loss

    private func handleSocketFailure(_ task: URLSessionWebSocketTask, error: Error) {
        lock.lock()
        let isCurrent = (webSocket === task)
        if isCurrent {
            webSocket = nil
            receiveTask = nil
            livenessTask?.cancel()
            livenessTask = nil
        }
        let pending = isCurrent ? sinks : [:]
        if isCurrent { sinks = [:] }
        let handler = _onLoss
        lock.unlock()
        guard isCurrent else { return }

        var failure = DshError.transport(error, context: "remote.mux")
        if let http = task.response as? HTTPURLResponse, http.statusCode == 502 || http.statusCode == 503 {
            // The plugin answered a status instead of resetting, which only happens
            // when *it* could not reach its own DSH: name that, or the app looks like
            // it is failing at the network layer and retries blind.
            failure = DshError(
                code: "UPSTREAM_UNAVAILABLE",
                retryable: true,
                message: "the access plugin could not reach DSH (HTTP \(http.statusCode))")
        }
        if let http = task.response as? HTTPURLResponse,
           http.statusCode == 401 || http.statusCode == 403 {
            // A refused upgrade is almost always a session the plugin no longer
            // knows (its session table is in memory, so a plugin or DSH restart
            // empties it) — not a revoked device. `connect()` renews before every
            // attempt, so the supervisor's next generation mints a fresh session.
            // Treating this as "needs pairing" pinned the host to 配对 forever
            // after one lost race, which is exactly what the Windows report said.
            failure = DshError(
                code: DshError.Code.sessionExpired,
                retryable: true,
                message: "WebSocket upgrade refused (HTTP \(http.statusCode))")
        }
        logger?("mux: socket lost: \(failure)")
        for (_, sink) in pending {
            sink.finish(throwing: failure)
        }
        handler?(failure)
    }

    // MARK: Send

    private func enqueue(_ frame: MuxClientFrame) {
        let text: String
        do {
            text = try frame.encodedString()
        } catch {
            logger?("mux: could not encode \(frame)")
            return
        }
        frameLogger?(.outbound, frame.jsonValue)
        lock.lock()
        guard let socket = webSocket, !closed else {
            lock.unlock()
            return
        }
        // Ordering is per socket: a frame's `open` must precede its `item`, but a
        // frame for the previous generation has nothing to say to this one.
        let previous = sendChainSocket === socket ? sendChain : nil
        sendChainSocket = socket
        // Ordered writes: a logical stream's `open` must precede its `item`.
        let chain = Task { [logger] in
            _ = await previous?.value
            do {
                try await socket.send(.string(text))
            } catch {
                logger?("mux: send failed: \(error.localizedDescription)")
            }
        }
        sendChain = chain
        lock.unlock()
    }

    private func handleTermination(
        streamId: String,
        termination: AsyncThrowingStream<JSONValue, Error>.Continuation.Termination
    ) {
        var cancelled = false
        switch termination {
        case .cancelled: cancelled = true
        case .finished: cancelled = false
        }
        lock.lock()
        let sink = sinks.removeValue(forKey: streamId)
        let usable = webSocket != nil && !closed
        lock.unlock()
        _ = sink
        guard cancelled, usable else { return }
        enqueue(.cancel(streamId: streamId))
    }
}

/// Runs a continuation body at most once.
///
/// A keepalive ping races two callbacks — the pong and the deadline — and
/// resuming a `CheckedContinuation` twice is a crash, so the winner is elected
/// behind a lock.
private final class MuxOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    /// Runs `body` only for the first caller.
    /// @param body - the work, typically a continuation resume.
    func run(_ body: () -> Void) {
        lock.lock()
        let first = !finished
        finished = true
        lock.unlock()
        if first { body() }
    }
}

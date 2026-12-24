import Combine
import Foundation

/// One Host connection: the owner of the socket, the `$events` generation and
/// the per-host session list.
///
/// Lifecycle (CONTRACT §5.4):
/// * ``connect()`` opens the WebSocket, opens `$events` and returns **after**
///   its `ready` item (the 15 s ready deadline lives in ``EventsStream``).
/// * Every loss starts a supervised reconnect: 0.5/1/2/4/8/10 s caps with
///   50–100 % jitter. Each attempt opens a fresh socket **and a fresh `$events`
///   generation**; every logical stream is reopened per generation by its
///   consumer (``openStream(method:args:)`` always targets the current socket).
/// * Calls are never replayed across sockets: a call made while not ready
///   throws, it does not queue behind the reconnect. The `clientId` of a
///   generation is the only thing `$events/result` may use, and a stale one is
///   retried by ``EventsStream`` at most twice.
///
/// The class is `@MainActor` because the UI observes ``sessions``/``state``;
/// the frozen `RpcTransport` surface is available through ``transport``, a
/// `Sendable` adapter over the same socket and `$events` objects.
@MainActor
public final class HostSession: ObservableObject, Identifiable {
    // MARK: Identity

    public let id: String
    public let host: HostRef
    /// Canonical origin; the same string as ``HostRef/id``.
    public let origin: URL

    /// Durable credential, `nil` for a host added by address but not paired yet.
    ///
    /// Mutable because the first read can fail for reasons that go away: the
    /// Keychain answers nothing while the device is still locked right after launch.
    public private(set) var credential: HostCredential?

    // MARK: Transport

    public let auth: DeviceAuthClient
    public let carrier: HttpCarrier
    public let mux: MuxSocket
    public let eventsStream: EventsStream
    public let api: SessionApi

    /// The frozen `RpcTransport` view of this connection (Sendable adapter).
    public var transport: HostTransport { transportAdapter }

    // MARK: Observable state

    @Published public private(set) var state: HostConnectionState
    @Published public private(set) var sessions: [SessionSummary]
    /// The workspace registry of the current generation: the grouping the
    /// session list shows, plus its pin and archive sets.
    @Published public private(set) var workspace = WorkspaceSnapshot()
    @Published public private(set) var lastError: DshError?
    /// Monotonic connection generation counter; `0` before the first ready.
    @Published public private(set) var generation: Int
    /// Last moment this host answered (health check or ready).
    @Published public private(set) var lastSeen: Date?

    /// Reconnect backoff caps (CONTRACT §5.4).
    public static let backoffCaps: [TimeInterval] = [0.5, 1, 2, 4, 8, 10]
    /// Jitter range applied on top of a cap: 50–100 % of the cap.
    public static let jitterRange: ClosedRange<Double> = 0.5...1.0

    // MARK: Internals

    private var supervisor: Task<Void, Never>?
    /// The single in-flight connection attempt, shared by every caller.
    private var connectTask: Task<Void, Error>?
    private var lossWaiters: [CheckedContinuation<Void, Never>] = []
    /// Counts losses the supervisor has not consumed yet.
    ///
    /// The supervisor used to be edge-triggered: it parked on a continuation and
    /// `handleLoss` resumed whoever was parked. A loss that arrived while
    /// `reconnectUntilReady()` was already running resumed nobody (nothing was
    /// parked), so the wake-up was lost and the supervisor could park for good
    /// with a dead socket — the transcript then never updated again, which is the
    /// second half of the reported freeze. A level (counter) keeps the loss.
    private var pendingLosses = 0
    /// The generation whose refused upgrade has already been examined, so the two
    /// loss reports of one socket failure ask the renew endpoint once.
    private var lastLossGeneration = -1
    private var eventObservation: Task<Void, Never>?
    private var workspacePump: Task<Void, Never>?
    private let transportAdapter: HostTransport
    /// Re-reads the stored credential when this session came up without one.
    private let credentialProvider: (@MainActor () -> HostCredential?)?

    /// Whether this host holds a device token that can open a connection.
    public var hasCredential: Bool {
        guard let credential else { return false }
        return !credential.deviceToken.isEmpty && !credential.deviceId.isEmpty
    }

    /// The current generation's `clientId`, or `nil` while not ready.
    public var clientId: String? { eventsStream.currentClientId }

    /// Whether a generation is ready right now.
    public var isConnected: Bool { state == .connected && eventsStream.isReady }

    /// Whether the device token is gone/refused and pairing is required.
    public var needsPairing: Bool { state == .unauthorized }

    public init(
        host: HostRef,
        credential: HostCredential?,
        credentialProvider: (@MainActor () -> HostCredential?)? = nil
    ) {
        let origin = URL(string: host.id) ?? URL(fileURLWithPath: "/")
        // A host added by address has no device token yet. The auth client still
        // exists (so nothing downstream is optional) but every request fails
        // with `needsPairing` until the user pairs.
        let authCredential = credential ?? HostCredential(
            origin: origin,
            instanceId: "",
            deviceId: "",
            deviceToken: "",
            label: host.name ?? "iOS")

        let authClient = DeviceAuthClient(credential: authCredential)
        let muxSocket = MuxSocket(origin: origin, auth: authClient)
        let httpCarrier = HttpCarrier(origin: origin, auth: authClient)
        let events = EventsStream(mux: muxSocket, sender: httpCarrier)

        self.id = host.id
        self.host = host
        self.origin = origin
        self.credential = credential
        self.auth = authClient
        self.mux = muxSocket
        self.carrier = httpCarrier
        self.eventsStream = events
        self.api = SessionApi(transport: httpCarrier, uploader: httpCarrier)
        self.transportAdapter = HostTransport(carrier: httpCarrier, mux: muxSocket, eventsStream: events)
        self.credentialProvider = credentialProvider
        self.state = credential == nil ? .unauthorized : .idle
        self.sessions = []
        self.lastError = nil
        self.generation = 0
        self.lastSeen = nil

        installHandlers()
        startObservingEvents()
    }

    // MARK: Transport surface

    /// One unary call. Never replayed across sockets: it throws while the
    /// connection is not ready.
    public func call<T: Decodable>(_ method: String, _ args: [String: JSONValue]) async throws -> T {
        let value = try await carrier.callJSON(method, args, timeout: nil)
        return try value.decode(as: T.self)
    }

    /// Opens a logical stream on the current socket. Consumers reopen it after
    /// every `ready` (a stream never survives a generation).
    public func openStream(method: String, args: [String: JSONValue]) -> AsyncThrowingStream<JSONValue, Error> {
        mux.openStream(method: method, args: args)
    }

    /// The broadcast of every `$events` item; each access is a subscription.
    public var events: AsyncStream<HostEvent> { eventsStream.events }

    /// Releases the socket and finishes the event bus (permanent; use
    /// ``connect()`` again only for a store that keeps the host).
    public func disconnect() {
        mux.disconnect()
        eventsStream.close()
        supervisor?.cancel()
        supervisor = nil
        eventObservation?.cancel()
        eventObservation = nil
        workspacePump?.cancel()
        workspacePump = nil
        resumeLossWaiters()
        pendingLosses = 0
        state = .idle
    }

    // MARK: Connecting

    /// Opens the socket and `$events`, returning after `ready`.
    ///
    /// Single-flight: two screens asking at once (list + chat, or a pull-to-refresh
    /// during the first connect) used to open two generations, and the loser's
    /// `ready` waiter was never resolved — its caller waited forever.
    public func connect() async throws {
        if state == .connected, eventsStream.isReady { return }
        if let inFlight = connectTask {
            try await inFlight.value
            return
        }
        let task = Task { [weak self] () throws -> Void in
            guard let self else { return }
            try await self.performConnect()
        }
        connectTask = task
        defer { connectTask = nil }
        try await task.value
    }

    /// The body of one connection attempt; only ``connect()`` calls it.
    private func performConnect() async throws {
        // The first Keychain read can be refused (the device is still locked right
        // after launch). Ask once more before telling the user to pair a host that
        // is already paired — that is what "reopen the app and it wants pairing
        // again" turned out to be.
        if !hasCredential, let refreshed = credentialProvider?() {
            await adopt(refreshed)
        }
        guard hasCredential else {
            state = .unauthorized
            let failure = DshError.needsPairing(
                message: "this host is not paired yet; pair it from the host list")
            lastError = failure
            throw failure
        }
        supervisor?.cancel()
        supervisor = nil
        resumeLossWaiters()
        // A manual connect owns the next attempt; a loss counted against the old
        // supervisor would make the fresh one reconnect immediately.
        pendingLosses = 0
        state = .connecting
        lastError = nil
        do {
            try await establishGeneration()
            state = .connected
            lastSeen = Date()
            startSupervisor()
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            state = failure.needsPairing ? .unauthorized : .offline
            // The supervisor is the only retry path. It was cancelled before this
            // attempt and never restarted, so one failed manual connect (a
            // pull-to-refresh during a reconnect, `load()` racing the supervisor)
            // left the app sitting at "主机离线" until the screen was reopened.
            startSupervisor()
            throw failure
        }
    }

    /// Adopts a credential that arrived after this session was created.
    /// @param credential - the freshly loaded credential.
    private func adopt(_ credential: HostCredential) async {
        self.credential = credential
        // `DeviceAuthClient` is an actor: the credential it signs with has to be
        // replaced there too, or renewals keep using the empty one.
        await auth.adopt(credential)
    }

    /// Connects if needed; failures are recorded in ``lastError``, not thrown.
    public func connectIfNeeded() async {
        if state == .connected, eventsStream.isReady { return }
        do {
            try await connect()
        } catch {
            // `connect()` already published the failure.
        }
    }

    /// One full generation: socket, then `$events` ready.
    private func establishGeneration() async throws {
        guard hasCredential else {
            throw DshError.needsPairing(message: "this host is not paired yet")
        }
        try await mux.connect()
        _ = try await eventsStream.open()
        generation += 1
        // A reconnect may face a different Host composition (upgrade/restart),
        // so capability knowledge is re-learned per generation.
        api.resetCapabilities()
    }

    // MARK: Reconnect supervision

    private func startSupervisor() {
        guard supervisor == nil else { return }
        supervisor = Task { [weak self] in
            while true {
                guard let self else { return }
                if Task.isCancelled { return }
                // Level-triggered: only park while there is nothing to do.
                while self.pendingLosses == 0 {
                    if Task.isCancelled { return }
                    await self.waitForLoss()
                }
                self.pendingLosses = 0
                if Task.isCancelled { return }
                await self.reconnectUntilReady()
                if Task.isCancelled { return }
            }
        }
    }

    private func waitForLoss() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lossWaiters.append(continuation)
        }
    }

    private func resumeLossWaiters() {
        let waiters = lossWaiters
        lossWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Backoff delay for `attempt` (0-based): cap × random(0.5…1.0).
    public static func backoffDelay(
        attempt: Int,
        jitter: ClosedRange<Double> = HostSession.jitterRange
    ) -> TimeInterval {
        let index = min(max(attempt, 0), backoffCaps.count - 1)
        return backoffCaps[index] * Double.random(in: jitter)
    }

    private func reconnectUntilReady() async {
        if state == .unauthorized { return }
        var attempt = 0
        while !Task.isCancelled {
            state = .reconnecting
            let delay = HostSession.backoffDelay(attempt: attempt)
            do {
                try await Task.sleep(nanoseconds: UInt64(max(delay, 0.01) * 1_000_000_000))
            } catch {
                return
            }
            if Task.isCancelled { return }
            do {
                try await establishGeneration()
                state = .connected
                lastError = nil
                lastSeen = Date()
                return
            } catch {
                let failure = DshError.normalize(error)
                lastError = failure
                if failure.needsPairing {
                    state = .unauthorized
                    supervisor?.cancel()
                    supervisor = nil
                    return
                }
                attempt = min(attempt + 1, HostSession.backoffCaps.count - 1)
            }
        }
    }

    // MARK: Loss handling

    private func installHandlers() {
        // The loss handler is `@Sendable` and runs off the main actor, so the
        // weak reference is resolved *before* hopping back: capturing a `weak
        // var self` inside the `Task` closure would be a capture of a mutable
        // binding in concurrently-executing code.
        mux.setLossHandler { [weak self] error in
            guard let self else { return }
            Task { @MainActor in
                self.handleLoss(error)
            }
        }
        eventsStream.setLossHandler { [weak self] error in
            guard let self else { return }
            Task { @MainActor in
                self.handleLoss(error)
            }
        }
    }

    private func handleLoss(_ error: DshError) {
        guard state != .idle else { return }
        lastError = error
        // One socket loss arrives twice: the mux fails its sinks (which includes
        // `$events`) and then reports the loss itself. The second report used to bump
        // `pendingLosses` again, and when it landed just after the supervisor had
        // reset the counter the freshly ready generation was torn down and reconnected
        // for nothing (a second full resync of every stream).
        if error.code == DshError.Code.sessionExpired, lastLossGeneration != generation {
            lastLossGeneration = generation
            // A refused upgrade may be a revoked device rather than a restarted Host.
            // Asking the renew endpoint is the only way to tell, and the supervisor
            // would otherwise reconnect forever.
            Task { [weak self] in
                guard let self else { return }
                guard let pairingError = await self.auth.refreshAfterRefusal() else { return }
                self.state = .unauthorized
                self.lastError = pairingError
                self.supervisor?.cancel()
                self.supervisor = nil
            }
        }
        if error.needsPairing {
            state = .unauthorized
            supervisor?.cancel()
            supervisor = nil
            resumeLossWaiters()
            return
        }
        if state == .connected || state == .connecting {
            state = .reconnecting
        }
        // Deduplicate the mux+`$events` pair per generation; a later, genuine loss in
        // the same generation still counts because the supervisor zeroes the counter.
        if !(error.code == DshError.Code.sessionExpired && pendingLosses > 0) {
            pendingLosses += 1
        }
        resumeLossWaiters()
    }

    // MARK: `$events` forwarding

    /// Opens `workspace/follow` for the current generation.
    ///
    /// The Host answers with one `baseline` and then increments; the snapshot is
    /// rebuilt from scratch on every generation, so a stale grouping can never
    /// outlive its connection.
    private func startWorkspaceStream() {
        workspacePump?.cancel()
        workspacePump = nil
        workspace = WorkspaceSnapshot()
        let stream = mux.openStream(method: SessionApi.workspaceFollow, args: [:])
        workspacePump = Task { [weak self] in
            var snapshot = WorkspaceSnapshot()
            var applied = 0
            do {
                for try await item in stream {
                    guard let self else { return }
                    if snapshot.apply(item) {
                        self.workspace = snapshot
                    }
                    if Task.isCancelled { return }
                    // A reconnect delivers the whole registry as a burst; without
                    // a suspension point the main actor cannot draw until it ends.
                    applied += 1
                    if applied % 16 == 0 { await Task.yield() }
                }
            } catch {
                // A lost socket is the supervisor's business; the next `ready`
                // reopens the stream with a fresh baseline.
            }
        }
    }

    /// Reopens the workspace stream on the current socket.
    ///
    /// Only needed when the incremental stream was missed (for example after an
    /// archive performed while the stream was down); the normal path is the
    /// increment the Host pushes.
    public func refreshWorkspace() async {
        guard state == .connected else { return }
        startWorkspaceStream()
        // Give the baseline a moment to arrive so a caller's `await` is not a
        // no-op that renders an empty grouping.
        for _ in 0..<20 where workspace.isEmpty {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func startObservingEvents() {
        guard eventObservation == nil else { return }
        let stream = eventsStream.events
        eventObservation = Task { [weak self] in
            var applied = 0
            for await event in stream {
                guard let self else { return }
                self.apply(event)
                if Task.isCancelled { return }
                // A reconnect replays a buffered burst on `$events`. Consuming it
                // without a suspension point starved the main actor, so the app
                // could not draw until the burst ended.
                applied += 1
                if applied % 16 == 0 { await Task.yield() }
            }
            // Parked forever otherwise: a session whose bus has finished would
            // come back up with nobody listening.
            self?.eventObservation = nil
            if applied > 0, self?.state != .idle {
                self?.startObservingEvents()
            }
        }
    }

    private func apply(_ event: HostEvent) {
        switch event {
        case .ready:
            state = .connected
            lastSeen = Date()
            // A stream never survives a generation: the workspace registry is
            // reopened here so the list can group from the new baseline.
            startWorkspaceStream()
        case .emit(let value):
            applyEmit(value)
        case .lost(let error):
            // The socket/`$events` loss handlers own the state machine; keep the
            // first reason for diagnostics without fighting the reconnect.
            if lastError == nil { lastError = DshError.normalize(error) }
        case .approval, .question, .cancelled:
            break
        }
    }

    private func applyEmit(_ value: JSONValue) {
        guard let name = HostEmit.name(value) else { return }
        let args = HostEmit.arguments(value)
        switch name {
        case "api-session/added":
            guard let first = args.first,
                  let summary = try? first.decode(as: SessionSummary.self),
                  !summary.id.isEmpty else { return }
            upsert(summary)
        case "api-session/removed":
            guard let sessionId = args.first?.stringValue else { return }
            sessions.removeAll { $0.id == sessionId }
        case "api-session/status":
            guard let sessionId = args.first?.stringValue, args.count > 1,
                  let running = args[1].boolValue else { return }
            if let index = sessions.firstIndex(where: { $0.id == sessionId }) {
                sessions[index].running = running
            }
        case "api-session/activity":
            guard let sessionId = args.first?.stringValue else { return }
            let updated = args.count > 1 ? args[1].doubleValue : nil
            if let index = sessions.firstIndex(where: { $0.id == sessionId }) {
                if let updated {
                    sessions[index].updatedAt = Date(timeIntervalSince1970: updated / 1000)
                }
                sessions[index].running = true
            }
        case "api-session/error":
            guard let sessionId = args.first?.stringValue else { return }
            let message = args.count > 1 ? (args[1].stringValue ?? "") : ""
            if !message.isEmpty {
                lastError = DshError(code: DshError.Code.serverInternal, message: message)
            }
            if let index = sessions.firstIndex(where: { $0.id == sessionId }) {
                sessions[index].running = false
            }
        default:
            break
        }
    }

    private func upsert(_ summary: SessionSummary) {
        if let index = sessions.firstIndex(where: { $0.id == summary.id }) {
            sessions[index] = summary
        } else {
            sessions.insert(summary, at: 0)
        }
    }

    // MARK: Sessions

    /// Reloads the session list, connecting first when needed.
    public func refresh() async {
        await connectIfNeeded()
        guard hasCredential else {
            state = .unauthorized
            return
        }
        guard state == .connected else { return }
        do {
            sessions = try await api.listSessions()
            lastError = nil
            lastSeen = Date()
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            if failure.needsPairing { state = .unauthorized }
        }
    }

    /// Like ``refresh()`` but throws the failure to the caller.
    public func loadSessions() async throws {
        await connectIfNeeded()
        do {
            sessions = try await api.listSessions()
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            throw failure
        }
    }

    /// `session/create`; the new session is inserted into ``sessions``.
    /// @param workspaceId - workspace the session joins, or nil for the Host default.
    /// @returns the created session.
    public func createSession(in workspaceId: String? = nil) async throws -> SessionSummary {
        await connectIfNeeded()
        do {
            let created = try await api.createSession(workspaceId: workspaceId)
            upsert(created)
            return created
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            throw failure
        }
    }

    /// `session/rename`.
    public func renameSession(_ sessionId: String, to title: String) async throws {
        do {
            let applied = try await api.renameSession(sessionId, to: title)
            if let index = sessions.firstIndex(where: { $0.id == sessionId }) {
                sessions[index].title = applied
            }
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            throw failure
        }
    }

    /// Archives the session on the Host (rc.2 has no delete endpoint).
    /// @param sessionId - session to archive.
    /// @param stopActivity - stop a running turn/subagents first, instead of
    ///   letting the Host refuse the archive with `workspace/session-active`.
    public func archiveSession(_ sessionId: String, stopActivity: Bool = false) async throws {
        do {
            let archived = try await api.archiveSession(sessionId, stopActivity: stopActivity)
            workspace.applyArchived(archived)
            workspace.setArchived(sessionId, true)
            markArchived(sessionId)
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            throw failure
        }
    }

    /// `workspace/unarchiveSession`: restore a session to its section.
    /// @param sessionId - session to restore.
    public func unarchiveSession(_ sessionId: String) async throws {
        do {
            let archived = try await api.unarchiveSession(sessionId)
            workspace.applyArchived(archived)
            workspace.setArchived(sessionId, false)
            if let index = sessions.firstIndex(where: { $0.id == sessionId }) {
                sessions[index].archived = false
            }
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            throw failure
        }
    }

    /// Pin or unpin a session; a pinned session leads its section.
    /// @param sessionId - session identity.
    /// @param pinned - the wanted state.
    public func setPinned(_ sessionId: String, pinned: Bool) async throws {
        do {
            let ids = pinned
                ? try await api.pinSession(sessionId)
                : try await api.unpinSession(sessionId)
            workspace.applyPinned(ids)
            workspace.setPinned(sessionId, pinned)
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            throw failure
        }
    }

    /// The UI's "delete": archive on the Host, then drop the row locally.
    ///
    /// A Host without `workspace/archiveSession` still loses the row here, so
    /// the swipe action never leaves a row that cannot be removed.
    public func deleteSession(_ sessionId: String) async throws {
        do {
            _ = try await api.archiveSession(sessionId, stopActivity: true)
            workspace.setArchived(sessionId, true)
        } catch {
            let failure = DshError.normalize(error)
            if !failure.isEndpointAbsent(SessionApi.sessionArchive) {
                lastError = failure
                throw failure
            }
        }
        sessions.removeAll { $0.id == sessionId }
    }

    private func markArchived(_ sessionId: String) {
        if let index = sessions.firstIndex(where: { $0.id == sessionId }) {
            sessions[index].archived = true
        }
    }

    // MARK: Answers

    /// Settles a pending approval/question waterfall on the current generation.
    public func answer(eventId: String, result: EventOutcome) async throws {
        do {
            try await eventsStream.answer(eventId: eventId, outcome: result)
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            throw failure
        }
    }
}

// MARK: - RpcTransport adapter

/// The `Sendable` view of one Host connection's socket (CONTRACT §6
/// `RpcTransport`).
///
/// ``HostSession`` owns generations and reconnects on the main actor; this
/// adapter hands the same socket and `$events` objects to callers that only
/// need the frozen protocol. `connect()` is deliberately refused here: opening
/// a generation stays with ``HostSession/connect()``.
public final class HostTransport: RpcTransport, @unchecked Sendable {
    public let carrier: HttpCarrier
    public let mux: MuxSocket
    public let eventsStream: EventsStream

    public init(carrier: HttpCarrier, mux: MuxSocket, eventsStream: EventsStream) {
        self.carrier = carrier
        self.mux = mux
        self.eventsStream = eventsStream
    }

    public func call<T: Decodable>(_ method: String, _ args: [String: JSONValue]) async throws -> T {
        let value = try await carrier.callJSON(method, args, timeout: nil)
        return try value.decode(as: T.self)
    }

    public func openStream(method: String, args: [String: JSONValue]) -> AsyncThrowingStream<JSONValue, Error> {
        mux.openStream(method: method, args: args)
    }

    /// Refused: generations are opened by ``HostSession/connect()``.
    public func connect() async throws {
        throw DshError(
            code: DshError.Code.notConnected,
            message: "connect() is owned by HostSession")
    }

    public var events: AsyncStream<HostEvent> { eventsStream.events }

    public func disconnect() {
        mux.disconnect()
        eventsStream.close()
    }
}

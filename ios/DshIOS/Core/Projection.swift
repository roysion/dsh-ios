import Combine
import Foundation

// MARK: - Host identity

/// One host the user added (CONTRACT §6).
///
/// `id` is the canonical origin string, so the Keychain service, the persisted
/// host list and every navigation value agree on one identity.
public struct HostRef: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        /// Added by address; pairing may still be pending.
        case manual
        /// Paired through a QR/deep link (a device token exists).
        case paired
    }

    public let kind: Kind
    /// Canonical origin, e.g. `http://192.168.1.20:3445`.
    public let id: String
    /// User label; `nil` until renamed or learned from `/ios/health`.
    public let name: String?

    public init(kind: Kind, id: String, name: String?) {
        self.kind = kind
        self.id = id
        self.name = name
    }
}

/// The connection state shared by a host row and its session screen.
public enum HostConnectionState: String, Equatable, Sendable {
    case idle
    case connecting
    /// A `$events` generation is ready ("ready" in CONTRACT §5.4).
    case connected
    case reconnecting
    /// The last attempt failed and no generation is open ("failed").
    case offline
    /// The device token is gone or refused: pairing is the only way back.
    case unauthorized
}

/// Live presentation state of one host row.
public struct HostStatus: Equatable, Sendable {
    public var state: HostConnectionState
    public var online: Bool
    public var lastSeen: Date?
    public var version: String?
    /// The host answered with a different instance id than the paired one.
    public var keyChanged: Bool
    public var error: DshError?

    public init(
        state: HostConnectionState = .idle,
        online: Bool = false,
        lastSeen: Date? = nil,
        version: String? = nil,
        keyChanged: Bool = false,
        error: DshError? = nil
    ) {
        self.state = state
        self.online = online
        self.lastSeen = lastSeen
        self.version = version
        self.keyChanged = keyChanged
        self.error = error
    }
}

// MARK: - Chat model values

/// One attachment the composer queued for the next prompt.
///
/// Images carry in-memory `data`; files carry a staged temp `url` (the security
/// scoped URL is copied by the picker). The core decides whether an image goes
/// inline or through `fileUploads/upload`; the UI never uploads anything.
public struct ChatAttachment: Identifiable, Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case image
        case file
    }

    public let id: String
    public let kind: Kind
    public let name: String
    public let mediaType: String?
    public let byteCount: Int
    public let data: Data?
    public let url: URL?

    public init(
        id: String = UUID().uuidString,
        kind: Kind,
        name: String,
        mediaType: String? = nil,
        byteCount: Int,
        data: Data? = nil,
        url: URL? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.mediaType = mediaType
        self.byteCount = byteCount
        self.data = data
        self.url = url
    }
}

/// One renderable row of the transcript.
///
/// A struct with a `role` discriminator (not an enum with associated values) so
/// the SwiftUI row can read any field without destructuring.
public struct ChatItem: Identifiable, Equatable, Sendable {
    public enum Role: String, Equatable, Sendable {
        case user
        case assistant
        case tool
        case notice
    }

    public enum Status: String, Equatable, Sendable {
        case streaming
        case running
        case awaitingApproval
        case succeeded
        case failed
        case denied
        case cancelled
    }

    public let id: String
    public let role: Role
    /// Durable log `seq`; `nil` for live drafts and local notices.
    public let seq: Int?
    /// Which turn this row belongs to, when the event says.
    ///
    /// A turn is one user prompt and everything it caused; DSH folds the work of a
    /// turn into one process run, so the fold needs the boundary.
    public var turn: Int?
    /// Which model step of the turn, when the event says.
    public var step: Int?
    public let time: Date?
    public var text: String
    public var reasoning: String
    public var streaming: Bool
    public var interrupted: Bool
    public var isFinalAnswer: Bool
    public var toolName: String?
    public var toolArguments: String?
    public var toolResult: String?
    public var toolStatus: Status?
    /// `error`/`aborted`/`max-tokens`/`blocked`/`interrupted`/`retry`.
    public var noticeKind: String?
    public var failureMessage: String?
    public var attachments: [ChatAttachment]

    public init(
        id: String,
        role: Role,
        seq: Int? = nil,
        turn: Int? = nil,
        step: Int? = nil,
        time: Date? = nil,
        text: String = "",
        reasoning: String = "",
        streaming: Bool = false,
        interrupted: Bool = false,
        isFinalAnswer: Bool = false,
        toolName: String? = nil,
        toolArguments: String? = nil,
        toolResult: String? = nil,
        toolStatus: Status? = nil,
        noticeKind: String? = nil,
        failureMessage: String? = nil,
        attachments: [ChatAttachment] = []
    ) {
        self.id = id
        self.role = role
        self.seq = seq
        self.turn = turn
        self.step = step
        self.time = time
        self.text = text
        self.reasoning = reasoning
        self.streaming = streaming
        self.interrupted = interrupted
        self.isFinalAnswer = isFinalAnswer
        self.toolName = toolName
        self.toolArguments = toolArguments
        self.toolResult = toolResult
        self.toolStatus = toolStatus
        self.noticeKind = noticeKind
        self.failureMessage = failureMessage
        self.attachments = attachments
    }

    /// The best text for this row, whatever its role.
    public var displayText: String {
        if !text.isEmpty { return text }
        if let toolResult, !toolResult.isEmpty { return toolResult }
        if let toolArguments, !toolArguments.isEmpty { return toolArguments }
        if let failureMessage, !failureMessage.isEmpty { return failureMessage }
        return ""
    }
}

/// One line of the transcript: a single item, or a run of tool calls folded
/// together.
///
/// The grouping lives here rather than in the view because it is a pass over the
/// whole transcript: doing it on every `ChatView.body` evaluation made typing in
/// the composer cost O(transcript) per keystroke. `HostChatModel` computes it
/// once per `items` rebuild and the view just iterates the result.
public enum ChatRow: Identifiable, Equatable {
    case item(ChatItem)
    /// A turn's process run: its tool calls plus the settled steps that carry no
    /// answer text. DSH draws both inside one folded process group.
    case process([ChatItem])

    public var id: String {
        switch self {
        case .item(let item):
            // A lone tool call draws as a plain row but keeps the process group's
            // identity: the next call of the same run turns it into a group, and an id
            // change would delete and re-insert the row — losing the expanded state
            // and jumping the reader's scroll position.
            return item.role == .tool ? "process:" + item.id : item.id
        // Keyed by the first call so the row (and its expanded state) survives the
        // group growing while the turn streams.
        case .process(let items):
            return "process:" + (items.first?.id ?? "-")
        }
    }

    /// Whether one item belongs to the turn's process run instead of the
    /// conversation itself.
    ///
    /// A tool call never is a row of its own. Neither is a settled step that
    /// carries only reasoning: its text is the `"\n\n"` separator DSH writes
    /// around a tool batch, so drawing it as a bubble painted a blank row, and —
    /// because it sat *between* the tool calls — it also split one turn's run into
    /// a fold per step. That is why the phone showed a column of nearly empty
    /// rows and several "1 个工具调用" folds where the desktop shows one process
    /// line per turn.
    static func isProcess(_ item: ChatItem) -> Bool {
        if item.role == .tool { return true }
        return item.role == .assistant
            && item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Folds runs of consecutive process items into one row.
    ///
    /// A run belongs to one turn: DSH folds the work of a turn into one process
    /// group (its agent loop runs one model step per tool batch, so the tool rows of
    /// one turn arrive separated only by assistant rows that carry no visible text —
    /// and those are process items too).
    /// @param items - the transcript in order.
    /// @returns the rows to render.
    public static func group(_ items: [ChatItem]) -> [ChatRow] {
        var rows: [ChatRow] = []
        var pending: [ChatItem] = []
        var pendingTurn: Int?
        func flush() {
            guard !pending.isEmpty else { return }
            // One lone tool call stays a plain row; a lone reasoning-only step
            // still needs the group, or it would render as an empty bubble.
            if pending.count == 1, pending[0].role == .tool {
                rows.append(.item(pending[0]))
            } else {
                rows.append(.process(pending))
            }
            pending.removeAll(keepingCapacity: true)
            pendingTurn = nil
        }
        for item in items {
            if Self.isProcess(item) {
                if let turn = item.turn, let open = pendingTurn, turn != open {
                    flush()
                }
                if pending.isEmpty { pendingTurn = item.turn }
                pending.append(item)
            } else {
                flush()
                rows.append(.item(item))
            }
        }
        flush()
        return rows
    }
}

/// One todo entry carried by the transcript.
public struct TodoItem: Identifiable, Equatable, Sendable {
    public let id: String
    public var text: String
    /// `pending`, `in_progress`, `completed`, … as the Host spells it.
    public var status: String

    public init(id: String, text: String, status: String) {
        self.id = id
        self.text = text
        self.status = status
    }
}

/// One durable `session/follow` log record (`seq`, `time`, `type`, `data`).
struct SessionLogEvent: Identifiable, Equatable, Sendable {
    let seq: Int
    let time: Date?
    let type: String
    let data: JSONValue
    /// Where this event sits on the conversation surface.
    ///
    /// `"append"` adds a row at the tail; `{op: "replace" | "clear"}` rewrites
    /// earlier rows instead of adding one. DSH only renders append events (its
    /// `isAppendSurfaceEvent`), and the Host sends every event to the phone
    /// unfiltered, so this is the phone's job.
    let surfaceOp: JSONValue?

    var id: Int { seq }

    /// Whether this event contributes a new row (DSH's `isAppendSurfaceEvent`).
    ///
    /// A missing `surfaceOp` counts as append: log-only event types and older Hosts
    /// do not carry one, and dropping those would empty the transcript.
    var isAppendSurface: Bool {
        guard let surfaceOp else { return true }
        if let text = surfaceOp.stringValue { return text == "append" }
        return false
    }

    init(seq: Int, time: Date?, type: String, data: JSONValue, surfaceOp: JSONValue? = nil) {
        self.seq = seq
        self.time = time
        self.type = type
        self.data = data
        self.surfaceOp = surfaceOp
    }

    /// Decodes `{"seq":…, "time":…, "type":…, "data":{…}}`; `nil` without a seq.
    init?(json: JSONValue) {
        guard let seq = json.int("seq"), seq >= 0 else { return nil }
        self.seq = seq
        self.time = json.date("time")
        self.type = json.string("type") ?? ""
        self.data = json["data"] ?? .object([:])
        self.surfaceOp = json["surfaceOp"]
    }
}

/// Tolerant decoding of an `$events` `emit` item.
///
/// The Dart reference sends `{"type":"emit","event":"<name>","args":[…]}` while
/// CONTRACT §5.2 sketches `event` as an object. Both shapes are accepted: the
/// name is the string `event` or `event.type`, and the arguments are `args`,
/// else the object's remaining members in sorted key order.
enum HostEmit {
    static func name(_ value: JSONValue) -> String? {
        if let name = value.string("event"), !name.isEmpty { return name }
        if let nested = value["event"]?.objectValue, let name = nested["type"]?.stringValue, !name.isEmpty {
            return name
        }
        return nil
    }

    static func arguments(_ value: JSONValue) -> [JSONValue] {
        if let args = value.array("args") { return args }
        if let nested = value["event"]?.objectValue {
            return nested.sortedMembers.filter { $0.key != "type" }.map { $0.value }
        }
        return []
    }
}

// MARK: - ChatModel protocol (CONTRACT §6)

/// The frozen chat interface: the UI renders these arrays and calls these
/// methods, and never touches `URLSession`.
@MainActor
public protocol ChatModel: ObservableObject {
    var sessions: [SessionSummary] { get }
    var items: [ChatItem] { get }
    var pendingApprovals: [ApprovalRequest] { get }
    var pendingQuestions: [QuestionRequest] { get }
    func load(sessionId: String) async throws
    func send(text: String) async throws
    func stop() async
    func answer(_ a: ApprovalDecision) async
}

// MARK: - HostChatModel

/// The live assistant attempt, published **separately** from the transcript.
///
/// This type exists for one reason. A streamed reply changes many times a second,
/// and anything a SwiftUI view reads through an `@ObservedObject` invalidates that
/// view's whole `body`. While the draft row lived inside `items`, every chunk
/// re-evaluated the entire chat screen — the transcript's grouping pass, every
/// realised row, the header and the composer — which is the reported "after
/// tapping send, taps do nothing". Chunks now land here: only the one row that
/// observes this object re-renders, and the transcript is untouched until a
/// *durable* event arrives.
@MainActor
public final class StreamingDraftStore: ObservableObject {
    /// The partial reply text of the live attempt ("" when idle).
    @Published public private(set) var text: String = ""
    /// The partial reasoning of the live attempt ("" when idle).
    @Published public private(set) var reasoning: String = ""
    /// Streamed tool calls that have no durable `tool/call` row yet.
    @Published public private(set) var toolCalls: [ChatItem] = []
    /// Whether an attempt is on screen right now.
    @Published public private(set) var active: Bool = false
    /// Whether the attempt is still receiving deltas (drives the tail cursor).
    @Published public private(set) var streaming: Bool = false
    /// Attempt identity, so the row can key its pacer per attempt.
    @Published public private(set) var attemptId: String = ""

    public init() {}

    /// Applies one snapshot of the draft, publishing only the fields that changed.
    ///
    /// `@Published` fires on every assignment, so these `if` guards are load
    /// bearing: a chunk that only appends text must not also invalidate on
    /// `reasoning`, `toolCalls` or `streaming`.
    func update(
        text: String,
        reasoning: String,
        toolCalls: [ChatItem],
        active: Bool,
        streaming: Bool,
        attemptId: String
    ) {
        if self.text != text { self.text = text }
        if self.reasoning != reasoning { self.reasoning = reasoning }
        if self.toolCalls != toolCalls { self.toolCalls = toolCalls }
        if self.active != active { self.active = active }
        if self.streaming != streaming { self.streaming = streaming }
        if self.attemptId != attemptId { self.attemptId = attemptId }
    }

    /// Clears the live row (turn ended, stream lost, screen rebuilt).
    func clear() {
        update(text: "", reasoning: "", toolCalls: [], active: false, streaming: false, attemptId: "")
    }
}

/// Transcript assembly and prompt control for one session of one host.
///
/// The merge is the whole point of this type:
/// * `session/follow` opens with a `snapshot` and then streams `event` frames;
///   durable records are stored **by `seq`**, so a resync snapshot and a
///   re-delivered event are idempotent (later `seq` wins, never duplicates);
/// * `assistant-stream` `start`/`chunk`/`end` frames accumulate into one draft
///   row that is replaced by the durable `assistant/message` when it lands;
/// * approvals/questions are deduplicated by `eventId` and removed by
///   `.cancelled(eventId:)`, so any client answering clears the card.
@MainActor
public final class HostChatModel: ObservableObject, ChatModel {
    public let host: HostRef
    public let sessionId: String
    /// The owning connection (reconnects, approvals, unary calls).
    public let session: HostSession
    /// The live draft row's own observable; see ``StreamingDraftStore``.
    ///
    /// It is deliberately *not* folded into this object's `@Published` surface: a
    /// streamed chunk must invalidate one row, not the whole screen.
    public let stream = StreamingDraftStore()

    @Published public private(set) var sessions: [SessionSummary]
    @Published public private(set) var items: [ChatItem]
    /// ``items`` folded into renderable rows (see ``ChatRow/group(_:)``).
    @Published public private(set) var rows: [ChatRow]
    /// Bumped whenever the transcript is rebuilt, including an in-place change.
    ///
    /// `rows` is too heavy to compare for change detection (it holds the whole
    /// conversation), and `items.count` misses the common in-place update — a
    /// `tool/result` rewriting a row's height without adding one — so the tail
    /// follower never ran for it.
    @Published public private(set) var transcriptRevision = 0
    /// Whether the Host holds messages older than the window this client has.
    ///
    /// `session/follow` pages its opening snapshot and says so with `hasMore`;
    /// ignoring that flag made every conversation longer than one page look like
    /// it simply started there.
    @Published public private(set) var hasMoreHistory = false
    @Published public private(set) var isLoadingHistory = false
    @Published public private(set) var pendingApprovals: [ApprovalRequest]
    @Published public private(set) var pendingQuestions: [QuestionRequest]
    @Published public private(set) var isStreaming: Bool
    @Published public private(set) var isSending: Bool
    @Published public private(set) var isConnecting: Bool
    /// Queued attachments; the composer binds directly to this array.
    @Published public var attachments: [ChatAttachment]
    @Published public private(set) var lastError: DshError?
    @Published public private(set) var connectionState: HostConnectionState
    @Published public private(set) var selectedModel: ModelSelection?
    @Published public private(set) var catalog: ModelCatalog?
    @Published public private(set) var todos: [TodoItem]
    @Published public private(set) var title: String?

    /// Images at or below this size travel inline (base64) in the prompt; a
    /// larger image is staged with `fileUploads/upload` and sent as a receipt.
    /// Explicit and adjustable: it is a protocol framing choice, not a cap.
    public var maxInlineImageBytes: Int = 20 * 1024 * 1024

    // MARK: Transcript state

    private var log: [Int: SessionLogEvent] = [:]
    private var cursor: Int = -1
    /// The lowest `seq` this client has *seen*, rendered or not.
    ///
    /// Paging back asks for the events before this, not before `log.keys.min()`:
    /// the opening window can contain no renderable row at all (a run of tool and
    /// step events), and keying the cursor off the rows made 「载入更早的消息」 vanish
    /// with the history it was meant to fetch.
    private var historyFloor: Int = .max
    private var draft: Draft?
    private var assistantRevision: Int?
    private var approvalsByEvent: [String: ApprovalRequest] = [:]
    /// `callId` → the tool call's `arguments` text, so an approval prompt can show
    /// what it is asking about (the Host's approval event carries no command).
    private var toolArgumentsByCallId: [String: String] = [:]
    /// Tool calls the transcript already holds a durable row for.
    ///
    /// The live draft keeps streaming a tool call until the attempt commits, so
    /// once `tool/call` lands the same call would be drawn twice — once from the
    /// draft, once from the log. Draft calls whose `callId` is in here are dropped.
    private var durableCallIds: Set<String> = []
    private var questionsByEvent: [String: QuestionRequest] = [:]
    private var policyTools: Set<String> = []
    private var allowSessionAll = false
    private var followTask: Task<Void, Never>?
    /// Messages the next `session/follow` opening asks for.
    ///
    /// Starts at the DSH-sized page and halves — down to ``historyMinPageMessages`` —
    /// while an opening dies before its snapshot arrived, so a Host that cannot
    /// deliver a multi-megabyte opening still yields a working session with a shorter
    /// first page.
    private var followMessageLimit = HostChatModel.historyPageSize
    private var eventTask: Task<Void, Never>?
    private var observedGeneration: Int = -1
    private var hasLoaded = false
    private var pendingPromptRequestId: String?

    /// Live model attempt: text/reasoning deltas and streamed tool calls.
    private struct Draft: Equatable {
        var attemptId: String
        var turn: Int
        var step: Int
        var startedAfterSeq: Int
        var nextIndex: Int
        var text: String
        var reasoning: String
        var streaming: Bool
        var toolCalls: [ToolDraft]

        mutating func apply(chunk: [String: JSONValue]) {
            switch chunk["type"]?.stringValue ?? "" {
            case "text-delta":
                text += chunk["text"]?.stringValue ?? ""
            case "reasoning-delta":
                reasoning += chunk["text"]?.stringValue ?? ""
            case "tool-call-delta":
                let index = chunk["index"]?.intValue ?? 0
                let identifier = chunk["id"]?.stringValue ?? ""
                let name = chunk["name"]?.stringValue ?? ""
                let delta = chunk["argumentsDelta"]?.stringValue ?? ""
                if let existing = toolCalls.firstIndex(where: { $0.index == index }) {
                    if !identifier.isEmpty { toolCalls[existing].id = identifier }
                    if !name.isEmpty { toolCalls[existing].name = name }
                    toolCalls[existing].arguments += delta
                } else {
                    toolCalls.append(ToolDraft(index: index, id: identifier, name: name, arguments: delta))
                }
            case "block-end":
                guard let block = chunk["block"]?.objectValue,
                      block["type"]?.stringValue == "tool-call" else { return }
                let index = chunk["index"]?.intValue ?? 0
                let identifier = block["id"]?.stringValue ?? ""
                let name = block["name"]?.stringValue ?? ""
                let arguments = block["arguments"]?.stringValue ?? ""
                if let existing = toolCalls.firstIndex(where: { $0.index == index }) {
                    toolCalls[existing].id = identifier
                    toolCalls[existing].name = name
                    toolCalls[existing].arguments = arguments
                } else {
                    toolCalls.append(ToolDraft(index: index, id: identifier, name: name, arguments: arguments))
                }
            default:
                break
            }
        }
    }

    private struct ToolDraft: Equatable {
        var index: Int
        var id: String
        var name: String
        var arguments: String
    }

    init(host: HostRef, sessionId: String, session: HostSession) {
        self.host = host
        self.sessionId = sessionId
        self.session = session
        self.sessions = session.sessions
        self.items = []
        self.rows = []
        self.pendingApprovals = []
        self.pendingQuestions = []
        self.isStreaming = false
        self.isSending = false
        self.isConnecting = false
        self.attachments = []
        self.lastError = nil
        self.connectionState = session.state
        self.selectedModel = nil
        self.catalog = nil
        self.todos = []
        self.title = nil
    }

    // MARK: Derived

    /// The partial assistant text of the live attempt ("" when idle).
    ///
    /// Deliberately *not* `@Published`: it is the fastest-changing value in the
    /// app, and republishing it here invalidated the whole chat screen on every
    /// streamed chunk. The one row that displays it observes ``stream``.
    public var streamingText: String { stream.text }

    /// The partial reasoning of the live attempt ("" when idle).
    public var streamingReasoning: String { stream.reasoning }

    public var canSend: Bool { connectionState == .connected && !isSending }

    public var isEmpty: Bool { items.isEmpty && !isStreaming }

    public var isReady: Bool { connectionState == .connected && session.isConnected }

    /// The id returned by the last `session/prompt` (idempotency key).
    public var lastPromptRequestId: String? { pendingPromptRequestId }

    // MARK: Loading

    public func load() async throws {
        try await load(sessionId: sessionId)
    }

    /// Connects the host and opens `session/follow` (idempotent).
    public func load(sessionId: String) async throws {
        guard sessionId == self.sessionId else { return }
        isConnecting = true
        defer { isConnecting = false }
        // The chat path is where a device freeze was reported, and a frozen screen
        // cannot export anything: these records are the trail left for the report
        // exported after the next launch (see `DiagnosticsLog`).
        DiagnosticsLog.shared.record("chat", "load start")
        await session.connectIfNeeded()
        connectionState = session.state
        DiagnosticsLog.shared.record("chat", "load connect=\(session.state.rawValue) gen=\(session.generation)")
        if session.state != .connected {
            let failure = session.lastError ?? DshError.notConnected()
            lastError = failure
            throw failure
        }
        hasLoaded = true
        observedGeneration = session.generation
        startObservingEvents()
        await refreshSessions()
        if title == nil, let summary = sessions.first(where: { $0.id == sessionId }) {
            title = summary.title
        }
        DiagnosticsLog.shared.record("chat", "load sessions=\(sessions.count) follow=opening")
        restartFollow()
    }

    /// Retry entry point for the UI: never throws, records ``lastError``.
    public func reload() async {
        do {
            try await load()
        } catch {
            lastError = DshError.normalize(error)
        }
    }

    public func dismissError() {
        lastError = nil
    }

    private func refreshSessions() async {
        do {
            sessions = try await session.api.listSessions()
        } catch {
            lastError = DshError.normalize(error)
        }
    }

    // MARK: Older history

    /// How many messages one `session/follow` opening or `session/page` asks for.
    ///
    /// The same window DSH's own web client uses (`HISTORY_PAGE_OPTIONS` in
    /// `session-controller`): up to 500 messages, but never fewer than two whole
    /// turns. A bare 50-message tail is not a conversation — one tool-heavy turn
    /// settles about fifty `assistant/message` records on its own (every model step
    /// of a tool batch is one), so the page held nothing but the *current* turn's
    /// tool calls: the phone opened on a wall of bash with no prompt and no answer
    /// above it. The turn window makes the cut land on a turn boundary, so the
    /// newest human prompt is always inside the page.
    static let historyPageSize = 500
    /// Messages a page must hold before a turn boundary may end it.
    static let historyMinMessages = 50
    /// Turns a page must span before a turn boundary may end it.
    static let historyMinTurns = 2

    /// Loads one page of messages older than the oldest one held.
    ///
    /// `session/follow` opens on the *tail* of the conversation and reports
    /// `hasMore`; the rest comes from `session/page` and is merged by `seq` into the
    /// same log, which keeps it idempotent against a resync.
    public func loadOlderMessages() async throws {
        guard hasMoreHistory, !isLoadingHistory else { return }
        guard historyFloor != .max else {
            // Nothing to page from: a window with no events at all means the Host
            // has nothing either (an empty session), so stop offering the button.
            hasMoreHistory = false
            return
        }
        let oldest = historyFloor
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do {
            let page = try await session.api.page(
                sessionId: sessionId,
                throughSeq: oldest - 1,
                maxMessages: HostChatModel.historyPageSize,
                turnWindow: (minMessages: HostChatModel.historyMinMessages,
                             minTurns: HostChatModel.historyMinTurns))
            mergeHistory(page.events, hasMore: page.hasMore)
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            throw failure
        }
    }

    /// Merges a page of older wire events into the transcript (internal for tests).
    /// @param events - the `event` payloads from `session/page`.
    /// @param hasMore - whether the Host holds even older messages.
    func mergeHistory(_ events: [JSONValue], hasMore: Bool) {
        var added = 0
        for raw in events {
            guard let event = SessionLogEvent(json: raw) else { continue }
            historyFloor = min(historyFloor, event.seq)
            // Same rule as `applyDurable`: paging must not refill the log with the
            // step/todo/attempt events the transcript never draws.
            guard Self.affectsTranscript(event.type) else { continue }
            if log[event.seq] == nil { added += 1 }
            log[event.seq] = event
        }
        hasMoreHistory = hasMore
        guard added > 0 else { return }
        rebuildItems()
    }

    // MARK: `$events` observation

    private func startObservingEvents() {
        guard eventTask == nil else { return }
        let stream = session.events
        eventTask = Task { [weak self] in
            var applied = 0
            for await event in stream {
                guard let self else { return }
                self.apply(event)
                if Task.isCancelled { return }
                // A buffered burst — a reconnect replays `$events` — would
                // otherwise be consumed without a single suspension point, so the
                // main actor never got the chance to draw and the app looked
                // frozen until the burst ended.
                applied += 1
                if applied % 16 == 0 { await Task.yield() }
            }
            // The loop also ends when the bus finishes (a `disconnect()`): leaving
            // `eventTask` set made the model permanently deaf, because nothing ever
            // resubscribed.
            self?.eventTask = nil
        }
    }

    /// Applies one `$events` item (internal for tests; not part of the UI API).
    func apply(_ event: HostEvent) {
        switch event {
        case .ready:
            connectionState = .connected
            if observedGeneration != session.generation {
                observedGeneration = session.generation
                restartFollow()
            }
        case .emit(let value):
            applyEmit(value)
        case .approval(let incoming):
            guard incoming.sessionId.isEmpty || incoming.sessionId == sessionId else { return }
            // A safety prompt that cannot show the command it is asking about is
            // worse than useless: fill it in from the tool call it decides.
            let request = enrich(incoming)
            if allowSessionAll || policyTools.contains(request.toolName) {
                autoAnswer(request)
            } else {
                approvalsByEvent[request.eventId] = request
                pendingApprovals = sortedApprovals()
                rebuildItems()
            }
        case .question(let request):
            guard request.sessionId.isEmpty || request.sessionId == sessionId else { return }
            questionsByEvent[request.eventId] = request
            pendingQuestions = sortedQuestions()
        case .cancelled(let eventId):
            let removedApproval = approvalsByEvent.removeValue(forKey: eventId) != nil
            let removedQuestion = questionsByEvent.removeValue(forKey: eventId) != nil
            if removedApproval {
                pendingApprovals = sortedApprovals()
                rebuildItems()
            }
            if removedQuestion {
                pendingQuestions = sortedQuestions()
            }
        case .lost(let error):
            connectionState = .reconnecting
            lastError = DshError.normalize(error)
            if var current = draft {
                current.streaming = false
                draft = current
            }
            rebuildItems()
        }
    }

    private func applyEmit(_ value: JSONValue) {
        guard let name = HostEmit.name(value) else { return }
        let args = HostEmit.arguments(value)
        switch name {
        case "api-session/status":
            guard let identifier = args.first?.stringValue, identifier == sessionId,
                  args.count > 1, let running = args[1].boolValue else { return }
            if !running {
                setStreaming(false)
                if var current = draft {
                    current.streaming = false
                    draft = current
                }
                rebuildItems()
            }
        case "api-session/error":
            guard let identifier = args.first?.stringValue, identifier == sessionId else { return }
            let message = args.count > 1 ? (args[1].stringValue ?? "") : ""
            if !message.isEmpty {
                lastError = DshError(code: DshError.Code.serverInternal, message: message)
            }
        case "api-session/removed":
            guard let identifier = args.first?.stringValue, identifier == sessionId else { return }
            followTask?.cancel()
        case "api-session/added", "api-session/activity":
            if let first = args.first, let summary = try? first.decode(as: SessionSummary.self) {
                if let index = sessions.firstIndex(where: { $0.id == summary.id }) {
                    sessions[index] = summary
                } else {
                    sessions.insert(summary, at: 0)
                }
            }
        default:
            break
        }
    }

    private func autoAnswer(_ request: ApprovalRequest) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.session.answer(eventId: request.eventId, result: .result(.string("allowed-once")))
            } catch {
                self.lastError = DshError.normalize(error)
            }
        }
    }

    private func sortedApprovals() -> [ApprovalRequest] {
        approvalsByEvent.values.sorted { $0.eventId < $1.eventId }
    }

    private func sortedQuestions() -> [QuestionRequest] {
        questionsByEvent.values.sorted { $0.eventId < $1.eventId }
    }

    // MARK: `session/follow`

    /// The `session/follow` request body.
    ///
    /// The page window travels with the opening: without it the Host answers with
    /// its default tail (50 messages), which on a tool-heavy turn is the current
    /// turn alone.
    /// @param target - the session to follow.
    /// @param maxMessages - how many messages this opening may carry.
    /// @returns the `request` members.
    static func followRequest(_ target: String, maxMessages: Int = historyPageSize) -> [String: JSONValue] {
        [
            "address": SessionApi.sessionAddress(target),
            "assistantStream": .bool(true),
            "maxMessages": .number(Double(maxMessages)),
            "turnWindow": .object([
                "minMessages": .number(Double(historyMinMessages)),
                "minTurns": .number(Double(historyMinTurns)),
            ]),
        ]
    }

    /// The smallest opening this client falls back to when a full one never lands.
    static let historyMinPageMessages = 50

    /// Retry delay for the `session/follow` loop.
    ///
    /// The loop used to retry every half second for ever: a host whose stream kept
    /// failing (the phone's log shows one `follow open` / `transport/failed` pair
    /// every ~1.5 s for twenty minutes) burned battery, filled the diagnostics log,
    /// and left the screen saying 「重连中」 with no way out. Doubling to a 15 s cap
    /// keeps a genuinely broken stream cheap while a transient one still recovers
    /// quickly.
    /// @param failures - consecutive failures so far.
    /// @returns the delay in seconds.
    static func followRetryDelay(failures: Int) -> TimeInterval {
        let step = min(max(failures, 1), 6)
        let base = 0.5 * pow(2, Double(step - 1))
        return min(base, 15)
    }

    private func restartFollow() {
        followTask?.cancel()
        followTask = nil
        startFollow()
    }

    /// Short session identity for diagnostics lines.
    ///
    /// Several chats are cached at once and each logs its own `follow open` / `follow
    /// error` pairs, so an exported report without it is a wall of identical lines
    /// that cannot be attributed to a conversation.
    private var logTag: String { "#\(sessionId.suffix(6))" }

    private func startFollow() {
        guard hasLoaded else { return }
        let session = self.session
        let target = self.sessionId
        followTask = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                if session.state != .connected {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    continue
                }
                let args: [String: JSONValue] = ["request": .object(Self.followRequest(target, maxMessages: self.followMessageLimit))]
                let stream = session.openStream(method: SessionApi.sessionFollow, args: args)
                var receivedSnapshot = false
                var applied = 0
                DiagnosticsLog.shared.record("chat", "follow open \(self.logTag) window=\(self.followMessageLimit)")
                do {
                    for try await frame in stream {
                        if Task.isCancelled { return }
                        if !receivedSnapshot {
                            guard frame.string("type") == "snapshot" else {
                                throw DshError.protocolFailure("session/follow opened without a snapshot")
                            }
                            receivedSnapshot = true
                            failures = 0
                            self.followMessageLimit = HostChatModel.historyPageSize
                            DiagnosticsLog.shared.record("chat", "follow snapshot \(self.logTag)")
                        }
                        self.apply(followFrame: frame)
                        // Same reason as `$events`: keep the main actor schedulable
                        // while a snapshot or a burst of frames is drained.
                        applied += 1
                        if applied % 16 == 0 { await Task.yield() }
                    }
                    // A clean end of `session/follow`: reopen shortly.
                    try? await Task.sleep(nanoseconds: 500_000_000)
                } catch {
                    if Task.isCancelled { return }
                    let failure = DshError.normalize(error)
                    DiagnosticsLog.shared.record("chat", "follow error \(failure.code) \(self.logTag)")
                    if failure.code == DshError.Code.cancelled { return }
                    if failure.needsPairing {
                        // Nothing this client can do; pairing is the only way back.
                        self.lastError = failure
                        return
                    }
                    if failure.code == DshError.Code.closed {
                        // A plain disconnect: the outer loop waits for the next
                        // generation, and this is not a strike against the session.
                        // Returning here ended the follow for good on every host
                        // disconnect, leaving a transcript that never updated again.
                        failures = 0
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        continue
                    }
                    failures += 1
                    self.lastError = failure
                    if !receivedSnapshot, self.followMessageLimit > Self.historyMinPageMessages {
                        // The opening never arrived: ask for less history next time
                        // instead of repeating the same failing request.
                        self.followMessageLimit = max(Self.historyMinPageMessages, self.followMessageLimit / 2)
                        DiagnosticsLog.shared.record("chat", "follow shrink \(self.logTag) window=\(self.followMessageLimit)")
                    }
                    let delay = Self.followRetryDelay(failures: failures)
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
        }
    }

    /// Applies one `session/follow` item: `snapshot`, `event` or
    /// `assistant-stream` (internal for tests; not part of the UI surface).
    func apply(followFrame frame: JSONValue) {
        guard let object = frame.objectValue, let type = object["type"]?.stringValue else { return }
        switch type {
        case "snapshot":
            applySnapshot(object)
        case "event":
            guard let raw = object["event"] else { return }
            applyDurable(raw)
        case "assistant-stream":
            guard let raw = object["frame"] else { return }
            applyStreamFrame(raw)
        default:
            break
        }
    }

    private func applySnapshot(_ object: [String: JSONValue]) {
        // Timed because a snapshot is the one place a phone can spend a full second
        // on the main actor: applying ~4000 records and rebuilding ~1500 rows. The
        // millisecond count in the diagnostics log is what turns a reported freeze
        // into a number.
        let started = Date()
        let snapshotCursor = object["cursor"]?.intValue ?? -1
        // A resync snapshot (we already hold history) merges by `seq`; the
        // first snapshot of a generation replaces the local window.
        let isResync = cursor >= 0
        if !isResync {
            log.removeAll()
            historyFloor = .max
            draft = nil
        }
        for record in object["records"]?.arrayValue ?? [] {
            guard let raw = record["event"], let event = SessionLogEvent(json: raw) else { continue }
            historyFloor = min(historyFloor, event.seq)
            // Same rule as `applyDurable`: only the types that become rows are kept.
            guard Self.affectsTranscript(event.type) else { continue }
            log[event.seq] = event
        }
        // The Host pages this snapshot and says whether anything is older. Without
        // this the client cannot tell "the conversation started here" from "there are
        // 300 more messages above".
        if let more = object["hasMore"]?.boolValue {
            hasMoreHistory = more
        }
        if snapshotCursor > cursor {
            cursor = snapshotCursor
        }
        // `SessionProjectionBaseline` nests the map: `{asOfSeq, values:{title}}`.
        if let projectionTitle = object["projections"]?.objectValue?["values"]?.objectValue?["title"]?.stringValue
            ?? object["projections"]?.objectValue?["title"]?.stringValue,
           !projectionTitle.isEmpty {
            title = projectionTitle
        }
        let stream = object["assistantStream"]?.objectValue ?? [:]
        if let revision = stream["revision"]?.intValue {
            assistantRevision = revision
        }
        if let active = stream["activeAttempt"]?.objectValue {
            var activeDraft = Draft(
                attemptId: active["attemptId"]?.stringValue ?? "",
                turn: active["turn"]?.intValue ?? 0,
                step: active["step"]?.intValue ?? 0,
                startedAfterSeq: active["startedAfterSeq"]?.intValue ?? -1,
                nextIndex: active["nextIndex"]?.intValue ?? 0,
                text: "",
                reasoning: "",
                streaming: true,
                toolCalls: [])
            // `stream` is a *compact* detached stream (the Host's
            // `AssistantStreamAccumulator.snapshot()`): plain `{type:"chunk",…}`
            // records plus run-length ones (`text-chunks` / `reasoning-chunks` /
            // `tool-call-chunks`) that carry `texts`/`args` arrays. Feeding those
            // straight to `apply(chunk:)` matched no case and threw the whole
            // in-flight reply away, so a reconnect showed an empty streaming row until
            // the attempt committed — DSH expands them first.
            for record in active["stream"]?.arrayValue ?? [] {
                for chunk in Self.expandedChunks(record) {
                    activeDraft.apply(chunk: chunk)
                }
            }
            draft = activeDraft
        } else {
            // The snapshot is authoritative: no active attempt means the attempt
            // committed (or was abandoned) while this client was away. Keeping the
            // old draft left a reply on screen with a spinner that nothing would ever
            // finish, because the durable event that ends it has already been replayed.
            draft = nil
        }
        setStreaming(draft?.streaming ?? false)
        DiagnosticsLog.shared.record(
            "chat",
            "snapshot \(logTag) records=\(object["records"]?.arrayValue?.count ?? 0) log=\(log.count) seq=\(cursor) apply=\(Int(Date().timeIntervalSince(started) * 1000))ms")
        rebuildItems()
    }

    /// Expands one compact assistant-stream record into the chunks
    /// ``Draft/apply(chunk:)`` understands.
    ///
    /// Mirrors the Host's `expandAssistantStream`: a `chunk` record passes through,
    /// a run-length record becomes one delta per member with the same block index.
    /// Timestamps are dropped on purpose — the draft only needs the text.
    /// @param record - one element of `assistantStream.activeAttempt.stream`.
    /// @returns the chunk dictionaries, in order.
    static func expandedChunks(_ record: JSONValue) -> [[String: JSONValue]] {
        guard let object = record.objectValue, let type = object["type"]?.stringValue else { return [] }
        var chunks: [[String: JSONValue]] = []
        switch type {
        case "chunk":
            if let chunk = object["chunk"]?.objectValue { chunks.append(chunk) }
        case "text-chunks", "reasoning-chunks":
            let delta = type == "text-chunks" ? "text-delta" : "reasoning-delta"
            let index = object["index"]?.intValue ?? 0
            for text in object["texts"]?.arrayValue ?? [] {
                guard let text = text.stringValue, !text.isEmpty else { continue }
                chunks.append([
                    "type": .string(delta),
                    "index": .number(Double(index)),
                    "text": .string(text),
                ])
            }
        case "tool-call-chunks":
            let index = object["index"]?.intValue ?? 0
            let identifier = object["id"]?.stringValue ?? ""
            let name = object["name"]?.stringValue ?? ""
            for args in object["args"]?.arrayValue ?? [] {
                guard let args = args.stringValue else { continue }
                var chunk: [String: JSONValue] = [
                    "type": .string("tool-call-delta"),
                    "index": .number(Double(index)),
                    "id": .string(identifier),
                    "argumentsDelta": .string(args),
                ]
                if !name.isEmpty { chunk["name"] = .string(name) }
                chunks.append(chunk)
            }
        default:
            break
        }
        return chunks
    }

    private func applyDurable(_ raw: JSONValue) {
        guard let event = SessionLogEvent(json: raw) else { return }
        historyFloor = min(historyFloor, event.seq)
        // Only events that become rows are kept. The Host sends every session event
        // (`step/start`, `step/end`, `todo/*`, `assistant/attempt`, `system/*` …);
        // storing them all grew the log without ever changing what is drawn, and each
        // one also cost a full transcript rebuild.
        let rendered = Self.affectsTranscript(event.type)
        if rendered { log[event.seq] = event }
        if event.seq > cursor {
            cursor = event.seq
        }
        switch event.type {
        case "session/title":
            if let newTitle = event.data.string("title"), !newTitle.isEmpty {
                title = newTitle
            }
        case "model/selection":
            if let selection = try? event.data.decode(as: ModelSelection.self) {
                selectedModel = selection
            }
        case "assistant/message", "assistant/attempt":
            if let current = draft, current.startedAfterSeq < event.seq {
                draft = nil
            }
        case "turn/end":
            setStreaming(false)
            if var current = draft {
                current.streaming = false
                draft = current
            }
        default:
            break
        }
        if rendered { rebuildItems() }
    }

    private func applyStreamFrame(_ raw: JSONValue) {
        guard let object = raw.objectValue else { return }
        let attemptId = object["attemptId"]?.stringValue ?? ""
        let revision = object["revision"]?.intValue ?? 0
        switch object["type"]?.stringValue ?? "" {
        case "start":
            assistantRevision = revision
            DiagnosticsLog.shared.record("chat", "stream start")
            draft = Draft(
                attemptId: attemptId,
                turn: object["turn"]?.intValue ?? 0,
                step: object["step"]?.intValue ?? 0,
                startedAfterSeq: object["startedAfterSeq"]?.intValue ?? -1,
                nextIndex: 0,
                text: "",
                reasoning: "",
                streaming: true,
                toolCalls: [])
            setStreaming(true)
            rebuildItems()
        case "chunk":
            // Replay guard. `$events` re-delivers a burst after a reconnect, and by
            // then the durable `assistant/message` may already own the row: accepting
            // an older chunk revived the draft on top of a committed message, which
            // drew the same text and the same tool call twice.
            guard revision >= (assistantRevision ?? -1) else { return }
            var current = draft ?? Draft(
                attemptId: attemptId,
                turn: 0,
                step: 0,
                startedAfterSeq: -1,
                nextIndex: 0,
                text: "",
                reasoning: "",
                streaming: true,
                toolCalls: [])
            // A chunk for a different attempt than the one on screen is a late frame
            // from the previous attempt; inventing a draft for it drew a second copy
            // of an already-committed reply.
            guard current.attemptId == attemptId else { return }
            let index = object["index"]?.intValue ?? 0
            guard index >= current.nextIndex else { return }
            current.nextIndex = index + 1
            if let chunk = object["chunk"]?.objectValue {
                current.apply(chunk: chunk)
            }
            assistantRevision = revision
            draft = current
            setStreaming(true)
            // Only this one push; the transcript is untouched until it is durable.
            publishDraft()
        case "end":
            assistantRevision = revision
            let outcome = object["outcome"]?.objectValue ?? [:]
            let committed = outcome["kind"]?.stringValue == "committed"
            if var current = draft, current.attemptId == attemptId {
                current.streaming = false
                draft = current
            }
            if committed, let committedSeq = outcome["seq"]?.intValue, log[committedSeq] != nil {
                // The durable `assistant/message` already took the row over.
                draft = nil
            }
            setStreaming(false)
            rebuildItems()
        default:
            break
        }
    }

    /// Fill in the command/arguments an approval request does not carry.
    ///
    /// The Host's `user-approval` event has `{agent, toolName, callId?, reason?,
    /// displayReason?}` — no command. The transcript's `tool/call` for the same
    /// `callId` has the arguments, which is what the desktop shows.
    /// @param request - the request as delivered.
    /// @returns the request, with `command` set when the transcript knows it.
    private func enrich(_ request: ApprovalRequest) -> ApprovalRequest {
        guard request.command == nil, let callId = request.callId, !callId.isEmpty else { return request }
        guard let arguments = toolArgumentsByCallId[callId] else { return request }
        return ApprovalRequest(
            eventId: request.eventId,
            sessionId: request.sessionId,
            toolName: request.toolName,
            callId: request.callId,
            command: arguments,
            reason: request.reason,
            risk: request.risk,
            displayReason: request.displayReason,
            raw: request.raw)
    }

    // MARK: Transcript rendering

    /// Publishes the live attempt to ``stream`` — and nowhere else.
    ///
    /// A chunk used to republish `items` (plus `streamingText`), which re-derived
    /// the whole transcript and re-laid out every realised row once per token. On
    /// a long session the main actor queue grew faster than it drained, so taps
    /// stopped being delivered while Core Animation (the caret) kept running —
    /// exactly the reported "tap send, then the screen is frozen".
    ///
    /// The draft is deliberately *not* part of `items` any more: it has its own
    /// observable, so a chunk invalidates the one row that renders it.
    private func publishDraft() {
        guard let draft else {
            stream.clear()
            return
        }
        var toolRows: [ChatItem] = []
        toolRows.reserveCapacity(draft.toolCalls.count)
        for tool in draft.toolCalls where tool.id.isEmpty || !durableCallIds.contains(tool.id) {
            toolRows.append(ChatItem(
                id: "draft-tool:\(draft.attemptId):\(tool.index)",
                role: .tool,
                streaming: true,
                toolName: tool.name,
                toolArguments: tool.arguments,
                toolStatus: .streaming))
        }
        stream.update(
            text: draft.text,
            reasoning: draft.reasoning,
            toolCalls: toolRows,
            active: true,
            streaming: draft.streaming,
            attemptId: draft.attemptId)
    }

    /// Sets ``isStreaming`` only when it actually changes.
    ///
    /// `@Published` sends `objectWillChange` on *every* assignment — an unguarded
    /// `isStreaming = true` on the chunk path republished this object once per
    /// token and dragged the entire chat screen back into the per-chunk
    /// invalidation that ``StreamingDraftStore`` exists to avoid.
    private func setStreaming(_ value: Bool) {
        if isStreaming != value { isStreaming = value }
    }

    private func rebuildItems() {
        var built: [ChatItem] = []
        var toolRowByCallId: [String: Int] = [:]
        /// `turn:step` → the index of the assistant row for that step.
        ///
        /// DSH keys an assistant step by `${turn}:${step}`, and a retried attempt
        /// replaces the earlier one instead of adding a second row. Keying the same
        /// way is also what keeps a step's tool calls consecutive, which is what
        /// makes them fold into one row.
        var assistantRowByStep: [String: Int] = [:]
        toolArgumentsByCallId.removeAll(keepingCapacity: true)
        durableCallIds.removeAll(keepingCapacity: true)
        for seq in log.keys.sorted() {
            guard let event = log[seq] else { continue }
            switch event.type {
            case "user/message":
                // DSH draws a bubble only for human input; instructions, skill
                // bodies, file-change notices, retry triggers and compaction
                // checkpoints are process context (they live in its folded process
                // area). A replacement-surface message rewrote history instead of
                // appending, so it is not a new row either.
                guard event.isAppendSurface else { continue }
                let source = event.data.object("source")?["kind"]?.stringValue ?? "user"
                guard source == "user" else { continue }
                let userRow = Self.userItem(event)
                guard !userRow.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || !userRow.attachments.isEmpty else { continue }
                built.append(userRow)
            case "assistant/message":
                guard event.isAppendSurface else { continue }
                let assistantRow = Self.assistantItem(event)
                // DSH hides a settled message with nothing to show (every block was
                // an empty text/reasoning or a tool call). An interrupted message
                // stays visible, because that is what explains the turn ending.
                guard Self.hasVisibleContent(assistantRow, data: event.data) else { continue }
                // `${turn}:${step}` is DSH's assistant-step identity; a Host that
                // omits them keeps one row per message.
                let key: String
                if let turn = event.data.int("turn"), let step = event.data.int("step") {
                    key = "\(turn):\(step)"
                } else {
                    key = "seq:\(event.seq)"
                }
                if let index = assistantRowByStep[key], index < built.count {
                    // A retried attempt: the last settlement for a step wins, exactly
                    // like DSH's `${turn}:${step}` node.
                    built[index] = assistantRow
                } else {
                    assistantRowByStep[key] = built.count
                    built.append(assistantRow)
                }
            case "tool/call":
                let callId = event.data.string("callId") ?? ""
                if !callId.isEmpty { durableCallIds.insert(callId) }
                let status = toolStatus(for: event)
                built.append(Self.toolCallItem(event, status: status))
                toolRowByCallId[callId] = built.count - 1
                if !callId.isEmpty, let arguments = event.data.string("arguments"), !arguments.isEmpty {
                    toolArgumentsByCallId[callId] = arguments
                }
            case "tool/result":
                guard event.isAppendSurface else { continue }
                let message = event.data.object("message") ?? [:]
                let callId = message["toolCallId"]?.stringValue ?? ""
                guard let index = toolRowByCallId[callId], index < built.count else { continue }
                var item = built[index]
                item.toolResult = Self.text(from: message["content"]?.arrayValue ?? [])
                item.streaming = false
                if message["isError"]?.boolValue == true {
                    item.toolStatus = .failed
                    item.failureMessage = item.toolResult
                } else {
                    item.toolStatus = .succeeded
                }
                built[index] = item
            case "turn/end":
                if let notice = Self.turnNotice(event) {
                    built.append(notice)
                }
            default:
                break
            }
        }
        items = built
        // Grouped once here, not in `body`: the fold is O(transcript) and the view
        // re-evaluates for reasons that have nothing to do with the transcript
        // (keystrokes, focus, scroll state).
        rows = ChatRow.group(built)
        transcriptRevision &+= 1
        // The live attempt never lives in `items`; it goes to its own observable.
        publishDraft()
    }

    /// Whether this event type can change what the transcript draws.
    ///
    /// The other types are still consumed live (`session/title`, `model/selection`,
    /// `assistant/attempt` clearing the draft), but they never become a row, so they
    /// are not kept and do not trigger a rebuild.
    /// @param type - the event type.
    /// @returns true for the five types ``rebuildItems()`` renders.
    private static func affectsTranscript(_ type: String) -> Bool {
        switch type {
        case "user/message", "assistant/message", "tool/call", "tool/result", "turn/end":
            return true
        default:
            return false
        }
    }

    /// How many events the transcript is holding (internal, for tests).
    var storedEventCount: Int { log.count }

    private func toolStatus(for event: SessionLogEvent) -> ChatItem.Status {
        let callId = event.data.string("callId") ?? ""
        if !callId.isEmpty, pendingApprovals.contains(where: { $0.callId == callId }) {
            return .awaitingApproval
        }
        return .running
    }

    private static func text(from parts: [JSONValue]) -> String {
        parts.compactMap { part in
            part.string("type") == "text" ? (part.string("text") ?? "") : nil
        }.joined()
    }

    private static func userItem(_ event: SessionLogEvent) -> ChatItem {
        let content = event.data["content"]?.arrayValue ?? []
        var attachments: [ChatAttachment] = []
        for part in content {
            let type = part.string("type") ?? ""
            guard type == "image" || type == "file" else { continue }
            let attachment = part["attachment"]?.objectValue ?? [:]
            let name = attachment["name"]?.stringValue
                ?? attachment["fileName"]?.stringValue
                ?? (type == "image" ? "image" : "file")
            attachments.append(ChatAttachment(
                id: attachment["attachmentId"]?.stringValue ?? name,
                kind: type == "image" ? .image : .file,
                name: name,
                mediaType: attachment["mediaType"]?.stringValue,
                byteCount: attachment["size"]?.intValue ?? attachment["byteCount"]?.intValue ?? 0,
                data: nil,
                url: nil))
        }
        return ChatItem(
            id: "u\(event.seq)",
            role: .user,
            seq: event.seq,
            time: event.time,
            text: text(from: content),
            attachments: attachments)
    }

    private static func assistantItem(_ event: SessionLogEvent) -> ChatItem {
        let message = event.data.object("message") ?? [:]
        let content = message["content"]?.arrayValue ?? []
        let reasoning = content.compactMap { part in
            part.string("type") == "reasoning" ? (part.string("text") ?? "") : nil
        }.joined()
        let source = message["source"]?.objectValue ?? [:]
        let text = Self.text(from: content)
        return ChatItem(
            // Keyed by DSH's `${turn}:${step}` identity when the Host sends one. A
            // retried attempt *replaces* the row of its step, so an id derived from
            // the event seq changed identity on every retry — which dropped the row's
            // scroll identity and, when that row led a process group, rebuilt the
            // whole group.
            id: Self.assistantId(event),
            role: .assistant,
            seq: event.seq,
            turn: event.data.int("turn"),
            step: event.data.int("step"),
            time: event.time,
            text: text,
            reasoning: reasoning,
            streaming: false,
            interrupted: event.data.bool("interrupted") ?? false,
            isFinalAnswer: source["kind"]?.stringValue == "model" && !text.isEmpty)
    }

    /// The stable id of one settled assistant step.
    /// @param event - the `assistant/message` event.
    /// @returns `${turn}:${step}` when the Host sent both, else the event seq.
    private static func assistantId(_ event: SessionLogEvent) -> String {
        if let turn = event.data.int("turn"), let step = event.data.int("step") {
            return "a\(turn):\(step)"
        }
        return "a\(event.seq)"
    }

    /// Whether a settled assistant message has anything to draw.
    ///
    /// Mirrors DSH's `hasVisibleContent`: a text or reasoning block counts only when
    /// it is not blank, a tool-call block never counts (the tool row shows that),
    /// and any other block (an image, a file receipt) does. An interrupted message is
    /// kept even when empty, because it is the only thing that explains the turn
    /// stopping.
    /// @param item - the row built from the event.
    /// @param data - the event's `data`.
    /// @returns true when the row should be rendered.
    private static func hasVisibleContent(_ item: ChatItem, data: JSONValue) -> Bool {
        if item.interrupted { return true }
        if !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if !item.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        let content = (data.object("message") ?? [:])["content"]?.arrayValue ?? []
        return content.contains { part in
            let type = part.string("type") ?? ""
            return type != "text" && type != "reasoning" && type != "tool-call"
        }
    }

    private static func toolCallItem(_ event: SessionLogEvent, status: ChatItem.Status) -> ChatItem {
        let callId = event.data.string("callId") ?? ""
        return ChatItem(
            id: "tool-call:\(event.seq):\(callId)",
            role: .tool,
            seq: event.seq,
            turn: event.data.int("turn"),
            step: event.data.int("step"),
            time: event.time,
            streaming: status == .streaming,
            toolName: event.data.string("name") ?? "tool",
            toolArguments: event.data.string("arguments"),
            toolStatus: status)
    }

    private static func turnNotice(_ event: SessionLogEvent) -> ChatItem? {
        let reason = event.data.object("reason") ?? [:]
        let kind = reason["kind"]?.stringValue ?? ""
        let text: String
        switch kind {
        // DSH draws no row for a completed, blocked or forked turn: the ends worth
        // a line are the failures and the interruptions. Rendering them anyway put
        // an extra notice under every turn that hit the safety policy.
        case "completed", "blocked", "forked":
            return nil
        case "aborted":
            // A plain stop is the user's own doing, and DSH shows nothing for it.
            // The one aborted ending it does show is a sign-out, which the user
            // cannot infer from anything else on screen.
            let hook = reason["reason"]?.objectValue ?? [:]
            guard hook["kind"]?.stringValue == "hook",
                  hook["reason"]?.stringValue == "deepseek-account/signed-out" else { return nil }
            text = "已退出 DeepSeek 账号，这一轮停止。"
        case "error":
            text = reason["error"]?.objectValue?["message"]?.stringValue ?? "这一轮出错了。"
        case "max-tokens":
            text = "回复达到长度上限，可以继续让它说下去。"
        case "interrupted":
            text = "DSH 进程在这一轮结束前退出了。"
        default:
            return nil
        }
        return ChatItem(
            id: "n\(event.seq)",
            role: .notice,
            seq: event.seq,
            time: event.time,
            text: text,
            noticeKind: kind,
            failureMessage: kind == "error" ? text : nil)
    }

    // MARK: Prompting

    public func send(text: String) async throws {
        try await send(text: text, attachments: attachments)
    }

    /// Sends text and/or attachments. Empty text with attachments is valid
    /// (attachment-only prompt).
    public func send(text: String, attachments: [ChatAttachment]) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else {
            throw DshError(code: DshError.Code.badRequest, message: "a prompt needs text or an attachment")
        }
        guard !isSending else {
            // Returning silently here looked like success to the caller, which had
            // already cleared the composer: the message was simply lost.
            throw DshError(code: "send/busy", message: "上一条消息还在发送中，请稍后重试。")
        }
        isSending = true
        defer { isSending = false }
        DiagnosticsLog.shared.record("chat", "send start chars=\(trimmed.count) attachments=\(attachments.count)")
        do {
            await session.connectIfNeeded()
            connectionState = session.state
            guard session.state == .connected else {
                throw session.lastError ?? DshError.notConnected()
            }
            var blocks = try await promptContent(for: attachments)
            if !trimmed.isEmpty {
                blocks.insert(.text(trimmed), at: 0)
            }
            let result = try await session.api.prompt(sessionId: sessionId, content: blocks, mode: .queue)
            pendingPromptRequestId = result.requestId
            lastError = nil
            DiagnosticsLog.shared.record("chat", "send ok request=\(result.requestId.prefix(8))")
            if !attachments.isEmpty, attachments == self.attachments {
                self.attachments = []
            }
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            DiagnosticsLog.shared.record("chat", "send failed \(failure.code)")
            throw failure
        }
    }

    /// Sends the currently queued text (empty) and attachments.
    public func send() async throws {
        try await send(text: "", attachments: attachments)
    }

    /// Unlocks the composer after a send that never came back.
    ///
    /// `isSending` is normally cleared by `defer` inside `send(text:attachments:)`,
    /// but that only runs when the await returns. A dead mux — a socket that looks
    /// open but never answers `session/prompt` — left `isSending` true with no way
    /// out short of force-quitting the app; the field report read "after sending,
    /// the screen is frozen, taps do nothing". The composer watchdog calls this so
    /// the failure becomes an ordinary error the banner can retry.
    public func abortStuckSend() {
        guard isSending else { return }
        isSending = false
        pendingPromptRequestId = nil
        lastError = DshError(
            code: "send/timeout",
            message: "发送没有回应，已解锁输入框。可以重试；若反复出现，请检查主机上的 DSH 是否还在运行。")
    }

    private func promptContent(for attachments: [ChatAttachment]) async throws -> [PromptContent] {
        var blocks: [PromptContent] = []
        for attachment in attachments {
            switch attachment.kind {
            case .image:
                guard let data = try await Self.readBytes(for: attachment) else { continue }
                let mediaType = attachment.mediaType ?? "image/jpeg"
                if data.count <= maxInlineImageBytes {
                    // Base64 of a 20 MB image is a ~27 MB string; encoding it on the
                    // main actor stalled the UI at exactly the moment the user tapped
                    // send.
                    let encoded = await Task.detached(priority: .userInitiated) {
                        data.base64EncodedString()
                    }.value
                    blocks.append(.image(mediaType: mediaType, base64: encoded))
                } else {
                    let receipt = try await session.api.uploadFile(
                        sessionId: sessionId,
                        name: attachment.name,
                        mediaType: mediaType,
                        data: data)
                    blocks.append(.file(receiptId: receipt.receiptId))
                }
            case .file:
                guard let data = try await Self.readBytes(for: attachment) else { continue }
                let receipt = try await session.api.uploadFile(
                    sessionId: sessionId,
                    name: attachment.name,
                    mediaType: attachment.mediaType,
                    data: data)
                blocks.append(.file(receiptId: receipt.receiptId))
            }
        }
        return blocks
    }

    /// Reads an attachment's bytes off the main actor.
    ///
    /// `Data(contentsOf:)` on the main thread is a multi-second freeze for a photo
    /// taken moments earlier, and it ran exactly when the user tapped send.
    private static func readBytes(for attachment: ChatAttachment) async throws -> Data? {
        if let data = attachment.data { return data }
        guard let url = attachment.url else { return nil }
        do {
            return try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: url)
            }.value
        } catch {
            throw DshError(
                code: "attachment/unreadable",
                message: "could not read \(attachment.name): \(error.localizedDescription)")
        }
    }

    /// `session/cancel`: interrupts the running turn.
    public func stop() async {
        do {
            try await session.api.cancel(sessionId)
            setStreaming(false)
            if var current = draft {
                current.streaming = false
                draft = current
            }
            rebuildItems()
        } catch {
            lastError = DshError.normalize(error)
        }
    }

    /// Stops all work owned by this model.
    ///
    /// Called when the model is evicted from the chat cache or its host goes
    /// away. Without it an evicted model kept its `session/follow` loop and its
    /// `$events` subscription alive for the life of the process: every open
    /// conversation ever visited stayed on the main actor, re-applying every
    /// frame and rebuilding its transcript — work that can only add latency to
    /// the screen the user is actually looking at.
    public func shutdown() {
        followTask?.cancel()
        followTask = nil
        eventTask?.cancel()
        eventTask = nil
        stream.clear()
    }

    // MARK: Approvals and questions

    public func answer(_ decision: ApprovalDecision) async {
        guard let request = pendingApprovals.first else { return }
        await answer(decision, for: request)
    }

    /// Answers one specific card (several approvals can be pending at once).
    public func answer(_ decision: ApprovalDecision, for request: ApprovalRequest) async {
        do {
            try await session.answer(eventId: request.eventId, result: decision.outcome)
            if decision.installsPolicy {
                if decision == .allowSession {
                    allowSessionAll = true
                } else {
                    policyTools.insert(request.toolName)
                }
            }
            approvalsByEvent.removeValue(forKey: request.eventId)
            pendingApprovals = sortedApprovals()
            lastError = nil
            rebuildItems()
        } catch {
            lastError = DshError.normalize(error)
        }
    }

    public func answerQuestions(_ answers: [QuestionAnswer]) async {
        guard let request = pendingQuestions.first else { return }
        await answerQuestions(answers, for: request)
    }

    /// Answers one specific question card (several can be pending at once).
    public func answerQuestions(_ answers: [QuestionAnswer], for request: QuestionRequest) async {
        do {
            try await session.answer(eventId: request.eventId, result: QuestionAnswer.outcome(answers))
            questionsByEvent.removeValue(forKey: request.eventId)
            pendingQuestions = sortedQuestions()
            lastError = nil
        } catch {
            lastError = DshError.normalize(error)
        }
    }

    public func rejectQuestions() async {
        guard let request = pendingQuestions.first else { return }
        await rejectQuestions(for: request)
    }

    /// Declines one specific question card.
    public func rejectQuestions(for request: QuestionRequest) async {
        do {
            try await session.answer(
                eventId: request.eventId,
                result: .rejected(name: "UserQuestionError", message: "declined", code: nil))
            questionsByEvent.removeValue(forKey: request.eventId)
            pendingQuestions = sortedQuestions()
            lastError = nil
        } catch {
            lastError = DshError.normalize(error)
        }
    }

    // MARK: Attachments

    public func attach(_ attachment: ChatAttachment) {
        guard !attachments.contains(where: { $0.id == attachment.id }) else { return }
        attachments.append(attachment)
    }

    public func attach(_ attachments: [ChatAttachment]) {
        for attachment in attachments {
            attach(attachment)
        }
    }

    public func removeAttachment(id: String) {
        attachments.removeAll { $0.id == id }
    }

    public func clearAttachments() {
        attachments.removeAll()
    }

    // MARK: Models

    public func selectModel(_ selection: ModelSelection) async throws {
        do {
            let selected = try await session.api.selectModel(
                sessionId: sessionId,
                provider: selection.provider,
                model: selection.model,
                reasoningEffort: selection.reasoningEffort)
            selectedModel = selected
            lastError = nil
        } catch {
            let failure = DshError.normalize(error)
            lastError = failure
            throw failure
        }
    }

    public func loadModelCatalog() async {
        do {
            catalog = try await session.api.modelCatalog()
        } catch {
            let failure = DshError.normalize(error)
            if !failure.isEndpointAbsent(SessionApi.modelsCatalog) {
                lastError = failure
            }
        }
    }
}

// MARK: - HostStore

/// The multi-host store: the persisted host list, per-host credentials and the
/// live `HostSession`/`HostChatModel` objects.
///
/// There is no cap anywhere: hosts, sessions and chat items are all full
/// arrays, and the UI renders them with `LazyVStack`. The host list is the only
/// persisted state (JSON in `UserDefaults`); credentials live in the Keychain
/// through ``CredentialStoring``.
@MainActor
public final class HostStore: ObservableObject {
    public static let hostsDefaultsKey = "dev.dshios.hosts"
    /// How many chat models are kept warm. A working set, not a product limit:
    /// each one holds a transcript, and nothing else here caps conversations.
    public static let maxCachedChats = 6
    public static let activeHostDefaultsKey = "dev.dshios.activeHost"
    private static let chatKeySeparator = "\u{1}"

    /// Probe used to learn `/ios/health`; injectable so tests never touch the
    /// network.
    public typealias HostProbe = @Sendable (URL) async throws -> HostHealth

    @Published public private(set) var hosts: [HostRef]
    @Published public var lastError: DshError?
    @Published public private(set) var isBusy: Bool
    @Published public private(set) var activeHost: HostRef?

    private let credentials: any CredentialStoring
    private let defaults: UserDefaults
    /// Set when the persisted host list failed to decode (see `loadPersistedHosts`).
    private var hostsUnreadable = false
    /// Per-origin credential cache; see `credential(for:)`.
    private var credentialCache: [String: HostCredential] = [:]
    private var credentialCacheMisses: Set<String> = []
    private let probe: HostProbe
    private var sessionsByHost: [String: HostSession] = [:]
    private var chatModels: [String: HostChatModel] = [:]
    /// Eviction order for `chatModels`: oldest first, touched on use.
    private var chatModelOrder: [String] = []
    private var healthByHost: [String: HostHealth] = [:]
    private var lastSeenByHost: [String: Date] = [:]
    private var sessionSubscriptions: [String: AnyCancellable] = [:]

    public init(
        credentials: any CredentialStoring = KeychainStore(),
        defaults: UserDefaults = .standard,
        probe: @escaping HostProbe = { origin in
            try await DeviceAuthClient.fetchHealth(origin: origin)
        }
    ) {
        self.credentials = credentials
        self.defaults = defaults
        self.probe = probe
        self.hosts = []
        self.lastError = nil
        self.isBusy = false
        self.activeHost = nil
        loadPersistedHosts()
        mergeCredentials()
    }

    // MARK: Persistence

    private func loadPersistedHosts() {
        if let data = defaults.data(forKey: HostStore.hostsDefaultsKey) {
            if let decoded = try? JSONDecoder().decode([HostRef].self, from: data) {
                hosts = HostStore.deduplicated(decoded)
            } else {
                // A blob this build cannot read (a truncated write, or a `kind`
                // from a newer build) used to fall through to an empty list, and
                // `mergeCredentials` then persisted that emptiness: every host
                // added by address was lost for good. Keep the bytes untouched.
                hostsUnreadable = true
                DiagnosticsLog.shared.record("store", "host list unreadable (\(data.count) bytes); left as is")
            }
        }
        if let activeId = defaults.string(forKey: HostStore.activeHostDefaultsKey) {
            activeHost = hosts.first { $0.id == activeId }
        }
    }

    private func mergeCredentials() {
        guard let stored = try? credentials.loadAll() else { return }
        for credential in stored {
            let key = OriginKey.normalized(credential.origin)
            if let index = hosts.firstIndex(where: { $0.id == key }) {
                if hosts[index].kind != .paired {
                    hosts[index] = HostRef(kind: .paired, id: key, name: hosts[index].name)
                }
            } else {
                hosts.append(HostRef(kind: .paired, id: key, name: nil))
            }
        }
        persist()
    }

    private func persist() {
        // Never write over a list this launch could not read: that would turn a
        // recoverable parse failure into permanent data loss.
        if !hostsUnreadable, let data = try? JSONEncoder().encode(hosts) {
            defaults.set(data, forKey: HostStore.hostsDefaultsKey)
        }
        if let activeHost {
            defaults.set(activeHost.id, forKey: HostStore.activeHostDefaultsKey)
        } else {
            defaults.removeObject(forKey: HostStore.activeHostDefaultsKey)
        }
    }

    private static func deduplicated(_ hosts: [HostRef]) -> [HostRef] {
        var seen: Set<String> = []
        var result: [HostRef] = []
        for host in hosts where seen.insert(host.id).inserted {
            result.append(host)
        }
        return result
    }

    // MARK: Host list

    /// The full host list; there is no cap.
    public func status(for host: HostRef) -> HostStatus {
        let live = sessionsByHost[host.id]
        let credential = credential(for: host)
        let paired = credential.map { !$0.deviceToken.isEmpty && !$0.deviceId.isEmpty } ?? false
        let state = live?.state ?? (paired ? .idle : .unauthorized)
        return HostStatus(
            state: state,
            online: state == .connected,
            lastSeen: lastSeenByHost[host.id] ?? live?.lastSeen,
            version: healthByHost[host.id]?.version,
            keyChanged: keyChanged(host),
            error: live?.lastError)
    }

    public func setActiveHost(_ host: HostRef) {
        activeHost = host
        defaults.set(host.id, forKey: HostStore.activeHostDefaultsKey)
    }

    /// Renames a host (local only; the Host never sees host names).
    public func rename(_ host: HostRef, to name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DshError(code: DshError.Code.badRequest, message: "a host name cannot be empty")
        }
        guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        hosts[index] = HostRef(kind: hosts[index].kind, id: hosts[index].id, name: trimmed)
        if activeHost?.id == host.id {
            activeHost = hosts[index]
        }
        persist()
    }

    /// Removes the host and its Keychain credential.
    public func remove(_ host: HostRef) async throws {
        if let live = sessionsByHost[host.id] {
            live.disconnect()
        }
        sessionsByHost.removeValue(forKey: host.id)
        sessionSubscriptions.removeValue(forKey: host.id)
        dropChatModels(for: host)
        if let url = URL(string: host.id) {
            do {
                try credentials.delete(origin: url)
            } catch {
                // The row still goes away; a stale Keychain item is harmless.
            }
        }
        invalidateCredentialCache()
        hosts.removeAll { $0.id == host.id }
        healthByHost.removeValue(forKey: host.id)
        lastSeenByHost.removeValue(forKey: host.id)
        if activeHost?.id == host.id {
            activeHost = hosts.first
        }
        persist()
    }

    /// Revokes this device on the Host and drops the local token, keeping the
    /// host row so the user can pair it again.
    public func revoke(_ host: HostRef) async throws {
        guard let credential = credential(for: host) else {
            throw DshError.needsPairing(message: "this host has no device credential to revoke")
        }
        let client = DeviceAuthClient(credential: credential, keychain: credentials)
        do {
            try await client.logout()
        } catch {
            // A failed logout must not keep the token locally: the user asked
            // for it gone. The Host-side record may still expire on its own.
        }
        if let url = URL(string: host.id) {
            try? credentials.delete(origin: url)
        }
        if let live = sessionsByHost[host.id] {
            live.disconnect()
        }
        sessionsByHost.removeValue(forKey: host.id)
        sessionSubscriptions.removeValue(forKey: host.id)
        // A chat opened before the revoke still holds the old `HostSession`, and
        // that object's credential is gone: drop the models so the screen rebuilds.
        dropChatModels(for: host)
        invalidateCredentialCache()
        if let index = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[index] = HostRef(kind: .manual, id: hosts[index].id, name: hosts[index].name)
            if activeHost?.id == host.id {
                activeHost = hosts[index]
            }
        }
        persist()
    }

    // MARK: Connecting

    public func connect(_ host: HostRef) async {
        await session(for: host).connectIfNeeded()
    }

    public func refreshAll() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        var firstFailure: DshError?
        for host in hosts {
            await refreshHealth(host)
            let live = session(for: host)
            await live.connectIfNeeded()
            if let failure = live.lastError, !failure.needsPairing, firstFailure == nil {
                firstFailure = failure
            }
            if live.state == .connected {
                lastSeenByHost[host.id] = Date()
            }
        }
        lastError = firstFailure
    }

    /// `/ios/health` for one host (never throws; keeps the last known value).
    public func refreshHealth(_ host: HostRef) async {
        guard let url = URL(string: host.id) else { return }
        do {
            let health = try await probe(url)
            healthByHost[host.id] = health
            if health.ok {
                lastSeenByHost[host.id] = Date()
            }
            if let name = health.name, !name.isEmpty,
               let index = hosts.firstIndex(where: { $0.id == host.id }),
               (hosts[index].name ?? "").isEmpty {
                hosts[index] = HostRef(kind: hosts[index].kind, id: hosts[index].id, name: name)
                if activeHost?.id == host.id {
                    activeHost = hosts[index]
                }
                persist()
            }
        } catch {
            // Offline hosts are normal; the row shows lastSeen instead.
        }
    }

    // MARK: Pairing

    /// Pairs this device with a link, persists the credential and connects.
    public func pair(_ link: PairingLink, label: String) async throws -> HostRef {
        do {
            let client = try await DeviceAuthClient.pair(link: link, label: label, keychain: credentials)
            let credential = await client.currentCredential()
            let host = upsertHost(origin: credential.origin, kind: .paired, name: nil)
            // The old session (if any) held an outdated credential. Its chat
            // models hold a `let` reference to it, so they must go too: otherwise
            // an open chat keeps talking through the dead token forever.
            sessionsByHost[host.id]?.disconnect()
            sessionsByHost.removeValue(forKey: host.id)
            sessionSubscriptions.removeValue(forKey: host.id)
            dropChatModels(for: host)
            invalidateCredentialCache()
            await refreshHealth(host)
            activeHost = hosts.first { $0.id == host.id } ?? host
            persist()
            await session(for: host).connectIfNeeded()
            return activeHost ?? host
        } catch {
            throw DshError.normalize(error)
        }
    }

    /// Adds a host by address; pairing can follow later.
    public func addManual(origin: URL, label: String) async throws -> HostRef {
        _ = label
        let key = OriginKey.normalized(origin)
        guard let normalized = URL(string: key) else {
            throw DshError(
                code: DshError.Code.pairingInvalid,
                message: "invalid host address \(origin.absoluteString)")
        }
        let host = upsertHost(origin: normalized, kind: .manual, name: nil)
        await refreshHealth(host)
        activeHost = hosts.first { $0.id == host.id } ?? host
        persist()
        return activeHost ?? host
    }

    @discardableResult
    private func upsertHost(origin: URL, kind: HostRef.Kind, name: String?) -> HostRef {
        let key = OriginKey.normalized(origin)
        if let index = hosts.firstIndex(where: { $0.id == key }) {
            let resolvedKind: HostRef.Kind = hosts[index].kind == .paired ? .paired : kind
            let host = HostRef(kind: resolvedKind, id: key, name: hosts[index].name ?? name)
            hosts[index] = host
            persist()
            return host
        }
        let host = HostRef(kind: kind, id: key, name: name)
        hosts.append(host)
        persist()
        return host
    }

    // MARK: Per-host objects

    /// The connection owner for one host (created once, then reused).
    public func session(for host: HostRef) -> HostSession {
        if let existing = sessionsByHost[host.id] { return existing }
        let created = HostSession(
            host: host,
            credential: credential(for: host),
            // The Keychain can refuse a read right after launch; the session asks
            // again on every connect rather than staying「需配对」forever.
            credentialProvider: { [weak self] in self?.credential(for: host) })
        sessionsByHost[host.id] = created
        sessionSubscriptions[host.id] = created.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        return created
    }

    /// Drops every chat model bound to a host, so a re-pair or a revoke cannot
    /// leave an open chat holding the previous `HostSession`.
    /// @param host - host whose models are stale.
    private func dropChatModels(for host: HostRef) {
        let prefix = host.id + HostStore.chatKeySeparator
        for (key, model) in chatModels where key.hasPrefix(prefix) {
            model.shutdown()
        }
        chatModels = chatModels.filter { !$0.key.hasPrefix(prefix) }
        chatModelOrder.removeAll { $0.hasPrefix(prefix) }
    }

    /// The transcript model for one session (created once, then reused).
    public func chatModel(host: HostRef, sessionId: String) -> HostChatModel {
        let key = host.id + HostStore.chatKeySeparator + sessionId
        if let existing = chatModels[key] {
            noteChatUse(key)
            return existing
        }
        // Every conversation ever opened used to keep its whole transcript alive for
        // the life of the process. Keep a small working set; a screen that needs an
        // evicted model simply asks for it again.
        while chatModels.count >= HostStore.maxCachedChats, let oldest = chatModelOrder.first {
            chatModelOrder.removeFirst()
            chatModels.removeValue(forKey: oldest)?.shutdown()
        }
        let model = HostChatModel(host: host, sessionId: sessionId, session: session(for: host))
        chatModels[key] = model
        chatModelOrder.append(key)
        return model
    }

    /// Moves `key` to the young end of the eviction order (recency, not age).
    private func noteChatUse(_ key: String) {
        if let index = chatModelOrder.firstIndex(of: key) {
            chatModelOrder.remove(at: index)
        }
        chatModelOrder.append(key)
    }

    // MARK: Identity / settings surface

    public func credential(for host: HostRef) -> HostCredential? {
        guard let url = URL(string: host.id) else { return nil }
        let key = OriginKey.normalized(url)
        if let hit = credentialCache[key] { return hit }
        if credentialCacheMisses.contains(key) { return nil }
        // `status(for:)` runs on the render path (twice per host row per pass) and
        // a Keychain read is synchronous IPC. The credential only changes on
        // pair / renew / revoke / delete, and those invalidate this cache.
        do {
            let loaded = try credentials.load(origin: url)
            if let loaded {
                credentialCache[key] = loaded
            } else {
                // A genuine "there is no item": safe to remember.
                credentialCacheMisses.insert(key)
            }
            return loaded
        } catch {
            // The Keychain refused the read this time — the device was still locked
            // right after launch, or the item was in an access state the app cannot
            // use yet. Remembering that as "this host is not paired" pinned the host
            // to 需配对 for the rest of the process lifetime, which is what "reopen
            // the app and it asks me to pair again" actually was.
            DiagnosticsLog.shared.record(
                "auth",
                "keychain read failed for \(key): \(error.localizedDescription)")
            return nil
        }
    }

    /// Forgets cached credentials so the next read goes back to the Keychain.
    private func invalidateCredentialCache() {
        credentialCache.removeAll(keepingCapacity: true)
        credentialCacheMisses.removeAll(keepingCapacity: true)
    }

    public func origin(for host: HostRef) -> URL? {
        URL(string: host.id)
    }

    public func instanceId(for host: HostRef) -> String? {
        guard let instanceId = credential(for: host)?.instanceId, !instanceId.isEmpty else { return nil }
        return instanceId
    }

    public func deviceId(for host: HostRef) -> String? {
        guard let deviceId = credential(for: host)?.deviceId, !deviceId.isEmpty else { return nil }
        return deviceId
    }

    /// A short stable fingerprint of this device's identity on that host.
    public func fingerprint(for host: HostRef) -> String? {
        guard let credential = credential(for: host) else { return nil }
        return HostStore.stableHash(credential.instanceId + "|" + credential.deviceId)
    }

    public func health(for host: HostRef) -> HostHealth? {
        healthByHost[host.id]
    }

    private func keyChanged(_ host: HostRef) -> Bool {
        guard let reported = healthByHost[host.id]?.instanceId, !reported.isEmpty else { return false }
        guard let paired = credential(for: host)?.instanceId, !paired.isEmpty else { return false }
        return reported != paired
    }

    private static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }

    public func modelCatalog(host: HostRef) async throws -> ModelCatalog {
        let live = session(for: host)
        await live.connectIfNeeded()
        return try await live.api.modelCatalog()
    }

    public func providers(host: HostRef) async throws -> [ProviderSummary] {
        let live = session(for: host)
        await live.connectIfNeeded()
        return try await live.api.listProviders()
    }

    public func configurableProviders(host: HostRef) async throws -> [ConfigurableProvider] {
        let live = session(for: host)
        await live.connectIfNeeded()
        return try await live.api.listConfigurableProviders()
    }

    public func settingsDescription(host: HostRef) async throws -> SettingsDescription {
        let live = session(for: host)
        await live.connectIfNeeded()
        return try await live.api.describeSettings()
    }
}

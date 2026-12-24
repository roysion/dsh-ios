import Foundation

// MARK: - Wire models (CONTRACT §4)

/// One `session/list` row (also the `api-session/added` payload).
///
/// `session/list` returns stored sessions newest first, including archived and
/// subagent sessions; the client filters with ``archived``/``isSubagent`` and
/// never truncates.
public struct SessionSummary: Identifiable, Codable, Equatable, Hashable, Sendable {
    /// `sessionId` on the wire.
    public let id: String
    /// Projection title; `nil` until the Host has one ("New session").
    public var title: String?
    /// Epoch-ms `updatedAt` from the Host.
    public var updatedAt: Date?
    /// A turn is running right now.
    public var running: Bool
    /// Archived in the workspace registry (rc.2 has no delete call).
    public var archived: Bool
    /// No turn yet.
    public var blank: Bool
    /// The Host currently holds a live Agent for it.
    public var agentAvailable: Bool
    public var cwd: String?
    public var parentSessionId: String?
    /// `subagent` for child sessions.
    public var origin: String?

    public var isSubagent: Bool { origin == "subagent" }

    public init(
        id: String,
        title: String? = nil,
        updatedAt: Date? = nil,
        running: Bool = false,
        archived: Bool = false,
        blank: Bool = false,
        agentAvailable: Bool = false,
        cwd: String? = nil,
        parentSessionId: String? = nil,
        origin: String? = nil
    ) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.running = running
        self.archived = archived
        self.blank = blank
        self.agentAvailable = agentAvailable
        self.cwd = cwd
        self.parentSessionId = parentSessionId
        self.origin = origin
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case sessionId
        case title
        case updatedAt
        case running
        case archived
        case blank
        case agentAvailable
        case cwd
        case parentSessionId
        case origin
        case projections
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let sessionId = try? container.decodeIfPresent(String.self, forKey: .sessionId), !sessionId.isEmpty {
            id = sessionId
        } else {
            id = (try? container.decode(String.self, forKey: .id)) ?? ""
        }
        var decodedTitle = try? container.decodeIfPresent(String.self, forKey: .title)
        if decodedTitle == nil,
           let projections = try? container.decodeIfPresent(JSONValue.self, forKey: .projections),
           // `SessionProjectionHints` nests the map: {kind, asOfSeq, values:{title:…}}.
           let nested = projections.object("values")?.string("title") ?? projections.string("title") {
            decodedTitle = nested
        }
        title = decodedTitle
        if let millis = try? container.decodeIfPresent(Double.self, forKey: .updatedAt) {
            updatedAt = Date(timeIntervalSince1970: millis / 1000)
        } else if let text = try? container.decodeIfPresent(String.self, forKey: .updatedAt) {
            updatedAt = ISO8601DateFormatter().date(from: text)
        } else {
            updatedAt = nil
        }
        running = (try? container.decodeIfPresent(Bool.self, forKey: .running)) ?? false
        archived = (try? container.decodeIfPresent(Bool.self, forKey: .archived)) ?? false
        blank = (try? container.decodeIfPresent(Bool.self, forKey: .blank)) ?? false
        agentAvailable = (try? container.decodeIfPresent(Bool.self, forKey: .agentAvailable)) ?? false
        cwd = try? container.decodeIfPresent(String.self, forKey: .cwd)
        parentSessionId = try? container.decodeIfPresent(String.self, forKey: .parentSessionId)
        origin = try? container.decodeIfPresent(String.self, forKey: .origin)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .sessionId)
        try container.encodeIfPresent(title, forKey: .title)
        if let updatedAt {
            try container.encode(updatedAt.timeIntervalSince1970 * 1000, forKey: .updatedAt)
        }
        try container.encode(running, forKey: .running)
        try container.encode(archived, forKey: .archived)
        try container.encode(blank, forKey: .blank)
        try container.encode(agentAvailable, forKey: .agentAvailable)
        try container.encodeIfPresent(cwd, forKey: .cwd)
        try container.encodeIfPresent(parentSessionId, forKey: .parentSessionId)
        try container.encodeIfPresent(origin, forKey: .origin)
    }
}

/// One model selection (`session/selectModel` `selected`, catalog `default`).
public struct ModelSelection: Codable, Equatable, Sendable {
    public let provider: String
    public let model: String
    public let reasoningEffort: String?

    public init(provider: String, model: String, reasoningEffort: String? = nil) {
        self.provider = provider
        self.model = model
        self.reasoningEffort = reasoningEffort
    }
}

/// One selectable reasoning level of a model.
public struct ReasoningEffort: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let description: String?

    public init(id: String, name: String, description: String? = nil) {
        self.id = id
        self.name = name
        self.description = description
    }
}

/// One model a provider offers (`models/catalog`).
public struct ModelInfo: Identifiable, Codable, Equatable, Sendable {
    public let provider: String
    public let id: String
    public let name: String
    public let description: String?
    public let efforts: [ReasoningEffort]
    public let defaultEffort: String?

    public init(
        provider: String,
        id: String,
        name: String,
        description: String? = nil,
        efforts: [ReasoningEffort] = [],
        defaultEffort: String? = nil
    ) {
        self.provider = provider
        self.id = id
        self.name = name
        self.description = description
        self.efforts = efforts
        self.defaultEffort = defaultEffort
    }
}

/// The models one provider route offers.
public struct ProviderGroup: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let models: [ModelInfo]

    public init(id: String, name: String, models: [ModelInfo]) {
        self.id = id
        self.name = name
        self.models = models
    }
}

/// `models/catalog` (older Hosts: `session/modelCatalog`).
///
/// Only providers with a usable credential appear; re-read after the key is
/// configured. Decoded leniently because the catalog nests `reasoning` inside
/// each model and keeps provider diagnostics in `failures`.
public struct ModelCatalog: Codable, Equatable, Sendable {
    public let defaultSelection: ModelSelection?
    public let routableProviders: [String]
    public let groups: [ProviderGroup]
    /// Provider id → human-readable configuration failure.
    public let failures: [String: String]

    public init(
        defaultSelection: ModelSelection? = nil,
        routableProviders: [String] = [],
        groups: [ProviderGroup] = [],
        failures: [String: String] = [:]
    ) {
        self.defaultSelection = defaultSelection
        self.routableProviders = routableProviders
        self.groups = groups
        self.failures = failures
    }

    private enum CodingKeys: String, CodingKey {
        case `default`
        case routableProviders
        case groups
        case failures
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        defaultSelection = try? container.decodeIfPresent(ModelSelection.self, forKey: .default)
        routableProviders = (try? container.decodeIfPresent([String].self, forKey: .routableProviders)) ?? []
        let rawGroups = (try? container.decodeIfPresent([JSONValue].self, forKey: .groups)) ?? []
        var decodedGroups: [ProviderGroup] = []
        decodedGroups.reserveCapacity(rawGroups.count)
        for rawGroup in rawGroups {
            let providerId = rawGroup.string("id") ?? rawGroup.string("provider") ?? ""
            let providerName = rawGroup.string("name") ?? providerId
            var models: [ModelInfo] = []
            for rawModel in rawGroup.array("models") ?? [] {
                let reasoning = rawModel.object("reasoning") ?? [:]
                let efforts = (reasoning["efforts"]?.arrayValue ?? []).map { rawEffort in
                    ReasoningEffort(
                        id: rawEffort.string("id") ?? "",
                        name: rawEffort.string("name") ?? rawEffort.string("id") ?? "",
                        description: rawEffort.string("description"))
                }
                models.append(ModelInfo(
                    provider: providerId,
                    id: rawModel.string("id") ?? "",
                    name: rawModel.string("name") ?? rawModel.string("id") ?? "",
                    description: rawModel.string("description"),
                    efforts: efforts,
                    defaultEffort: reasoning["defaultEffort"]?.stringValue))
            }
            decodedGroups.append(ProviderGroup(id: providerId, name: providerName, models: models))
        }
        groups = decodedGroups
        var decodedFailures: [String: String] = [:]
        for rawFailure in (try? container.decodeIfPresent([JSONValue].self, forKey: .failures)) ?? [] {
            let key = rawFailure.string("id") ?? rawFailure.string("provider") ?? ""
            guard !key.isEmpty else { continue }
            decodedFailures[key] = rawFailure.string("message") ?? rawFailure.string("reason") ?? ""
        }
        failures = decodedFailures
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(defaultSelection, forKey: .default)
        try container.encode(routableProviders, forKey: .routableProviders)
        try container.encode(groups, forKey: .groups)
        let failureList = failures.map { key, message in
            JSONValue.object(["id": .string(key), "message": .string(message)])
        }
        try container.encode(failureList, forKey: .failures)
    }
}

/// One entry of `llm/listProviders`.
public struct ProviderSummary: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// One entry of `llm/listConfigurableProviders` (registered or dormant).
public struct ConfigurableProvider: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let configured: Bool
    public let registered: Bool

    public init(id: String, name: String, configured: Bool = false, registered: Bool = false) {
        self.id = id
        self.name = name
        self.configured = configured
        self.registered = registered
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case route
        case provider
        case name
        case displayName
        case settingsNs
        case settingsPath
        case configured
        case registered
        case declared
    }

    /// `LlmConfigurableProvider` is `{provider, displayName, settingsNs, settingsPath, declared?}`;
    /// a registered/configured route may also arrive in the local shape.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = (try? container.decodeIfPresent(String.self, forKey: .provider))
            ?? (try? container.decodeIfPresent(String.self, forKey: .id))
            ?? (try? container.decodeIfPresent(String.self, forKey: .route))
            ?? ""
        id = decodedId
        name = (try? container.decodeIfPresent(String.self, forKey: .displayName))
            ?? (try? container.decodeIfPresent(String.self, forKey: .name))
            ?? decodedId
        configured = (try? container.decodeIfPresent(Bool.self, forKey: .configured)) ?? false
        if let declared = try? container.decodeIfPresent(Bool.self, forKey: .registered) {
            registered = declared
        } else if let declared = try? container.decodeIfPresent(Bool.self, forKey: .declared) {
            registered = declared
        } else {
            registered = false
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(configured, forKey: .configured)
        try container.encode(registered, forKey: .registered)
    }
}

/// One `settings/describe` namespace.
public struct SettingsNamespace: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let writable: Bool
    public let summary: String?

    public init(id: String, writable: Bool, summary: String? = nil) {
        self.id = id
        self.writable = writable
        self.summary = summary
    }

    private enum CodingKeys: String, CodingKey {
        case ns
        case id
        case writable
        case summary
        case description
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let ns = try? container.decodeIfPresent(String.self, forKey: .ns), !ns.isEmpty {
            id = ns
        } else {
            id = (try? container.decodeIfPresent(String.self, forKey: .id)) ?? ""
        }
        writable = (try? container.decodeIfPresent(Bool.self, forKey: .writable)) ?? true
        summary = (try? container.decodeIfPresent(String.self, forKey: .summary))
            ?? (try? container.decodeIfPresent(String.self, forKey: .description))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .ns)
        try container.encode(writable, forKey: .writable)
        try container.encodeIfPresent(summary, forKey: .summary)
    }
}

/// `settings/describe`.
public struct SettingsDescription: Codable, Equatable, Sendable {
    public let writable: Bool
    public let hasDocument: Bool
    public let namespaces: [SettingsNamespace]

    public init(writable: Bool = true, hasDocument: Bool = false, namespaces: [SettingsNamespace] = []) {
        self.writable = writable
        self.hasDocument = hasDocument
        self.namespaces = namespaces
    }

    private enum CodingKeys: String, CodingKey {
        case writable
        case hasDocument
        case namespaces
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        writable = (try? container.decodeIfPresent(Bool.self, forKey: .writable)) ?? true
        hasDocument = (try? container.decodeIfPresent(Bool.self, forKey: .hasDocument)) ?? false
        namespaces = (try? container.decodeIfPresent([SettingsNamespace].self, forKey: .namespaces)) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(writable, forKey: .writable)
        try container.encode(hasDocument, forKey: .hasDocument)
        try container.encode(namespaces, forKey: .namespaces)
    }
}

/// The answer of `session/prompt`; re-sending the same id is idempotent.
public struct PromptResult: Codable, Equatable, Sendable {
    public let requestId: String

    public init(requestId: String) {
        self.requestId = requestId
    }
}

/// A staged file (`fileUploads/upload` / `session/uploadFileBinary`).
public struct UploadReceipt: Codable, Equatable, Sendable {
    public let receiptId: String
    public let name: String?
    public let mediaType: String?
    public let byteCount: Int?

    public init(receiptId: String, name: String? = nil, mediaType: String? = nil, byteCount: Int? = nil) {
        self.receiptId = receiptId
        self.name = name
        self.mediaType = mediaType
        self.byteCount = byteCount
    }

    private enum CodingKeys: String, CodingKey {
        case receiptId
        case file
        case name
        case mediaType
        case byteCount
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        receiptId = (try? container.decode(String.self, forKey: .receiptId))
            ?? (try? container.decode(JSONValue.self, forKey: .file))?.string("attachmentId")
            ?? ""
        let file: JSONValue? = (try? container.decodeIfPresent(JSONValue.self, forKey: .file)) ?? nil
        name = file?.string("name")
        mediaType = file?.string("mediaType")
        byteCount = file?.int("bytes") ?? file?.int("size") ?? file?.int("byteCount")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(receiptId, forKey: .receiptId)
        let file = JSONValue.object(compact: [
            ("name", name.map { JSONValue.string($0) }),
            ("mediaType", mediaType.map { JSONValue.string($0) }),
            ("size", byteCount.map { JSONValue.number(Double($0)) }),
        ])
        try container.encode(file, forKey: .file)
    }
}

/// One child of `workspaceFiles/list`.
public struct WorkspaceFileEntry: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case file
        case directory
        case other
    }

    /// Name inside the listed directory.
    public let name: String
    /// Path relative to the listed directory (name for direct children).
    public let path: String
    public let kind: Kind
    public let size: Int?

    public var id: String { path }
    public var isDirectory: Bool { kind == .directory }

    public init(name: String, path: String, kind: Kind, size: Int? = nil) {
        self.name = name
        self.path = path
        self.kind = kind
        self.size = size
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case path
        case type
        case size
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedName = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
        name = decodedName
        path = (try? container.decodeIfPresent(String.self, forKey: .path)) ?? decodedName
        switch (try? container.decodeIfPresent(String.self, forKey: .type)) ?? "" {
        case "directory": kind = .directory
        case "file": kind = .file
        default: kind = .other
        }
        size = try? container.decodeIfPresent(Int.self, forKey: .size)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(path, forKey: .path)
        try container.encode(kind.rawValue, forKey: .type)
        try container.encodeIfPresent(size, forKey: .size)
    }
}

/// One `session/page` answer: durable records strictly before the cursor.
public struct SessionPage: Equatable, Sendable {
    /// Raw `record.event` values, in the Host's order.
    public let events: [JSONValue]
    /// Older history exists before the first record.
    public let hasMore: Bool

    public init(events: [JSONValue], hasMore: Bool) {
        self.events = events
        self.hasMore = hasMore
    }
}

/// `queue` waits for the next turn; `steer` injects into the running turn.
public enum PromptMode: String, Codable, Equatable, Sendable, CaseIterable {
    case queue
    case steer
}

/// One prompt content block (CONTRACT §4).
public enum PromptContent: Equatable, Sendable {
    case text(String)
    case image(mediaType: String, base64: String)
    case file(receiptId: String)

    /// The wire object for this block.
    public var jsonValue: JSONValue {
        switch self {
        case .text(let text):
            return .object(["type": .string("text"), "text": .string(text)])
        case .image(let mediaType, let base64):
            return .object([
                "type": .string("image"),
                "mediaType": .string(mediaType),
                "data": .string(base64),
            ])
        case .file(let receiptId):
            return .object(["type": .string("file"), "receiptId": .string(receiptId)])
        }
    }
}

/// The v1 endpoints this client branches on.
///
/// Capability is explicit in DSH: an absent endpoint answers 404,
/// `gateway/invocation-unavailable{endpoint}` or `METHOD_NOT_ALLOWED{remote}`,
/// and every one of those folds into ``DshError/Code/endpointUnavailable`` here.
public enum EndpointCapability: String, CaseIterable, Sendable {
    case sessionList = "session/list"
    case sessionCreate = "session/create"
    case sessionPrompt = "session/prompt"
    case sessionCancel = "session/cancel"
    case sessionRename = "session/rename"
    case sessionPage = "session/page"
    case sessionSelectModel = "session/selectModel"
    case sessionUpdateQueue = "session/updateQueue"
    case sessionAttachment = "session/attachment"
    case sessionArchive = "workspace/archiveSession"
    case modelsCatalog = "models/catalog"
    case llmListProviders = "llm/listProviders"
    case llmListConfigurableProviders = "llm/listConfigurableProviders"
    case settingsDescribe = "settings/describe"
    case workspaceFilesList = "workspaceFiles/list"
    case fileUploadsUpload = "fileUploads/upload"
    case uploadFileBinary = "session/uploadFileBinary"
    case pluginManagerListBundles = "pluginManager/listBundles"

    /// Arguments that are valid for a probe, or `nil` when the endpoint needs a
    /// real id and cannot be probed cheaply.
    public var probeArguments: [String: JSONValue]? {
        switch self {
        case .sessionList:
            return ["_request": .object([:])]
        case .modelsCatalog, .llmListProviders, .llmListConfigurableProviders, .settingsDescribe,
             .pluginManagerListBundles:
            return [:]
        case .sessionCreate, .sessionPrompt, .sessionCancel, .sessionRename, .sessionPage,
             .sessionSelectModel, .sessionUpdateQueue, .sessionAttachment, .sessionArchive,
             .workspaceFilesList, .fileUploadsUpload, .uploadFileBinary:
            return nil
        }
    }
}

// MARK: - SessionApi

/// Typed wrappers over the v1 RPC set of CONTRACT §4.
///
/// The API takes the two carrier protocols, not `URLSession`, so tests drive it
/// with a fake and `HostSession` passes its `HttpCarrier`. Every call maps
/// capability refusals to ``DshError/Code/endpointUnavailable`` and remembers
/// them, so a later `uploadFile` can fall back to the inline route instead of
/// retrying a 404.
public final class SessionApi: @unchecked Sendable {
    public static let sessionList = "session/list"
    public static let sessionCreate = "session/create"
    public static let sessionPrompt = "session/prompt"
    public static let sessionCancel = "session/cancel"
    public static let sessionRename = "session/rename"
    public static let sessionPage = "session/page"
    public static let sessionSelectModel = "session/selectModel"
    public static let sessionUpdateQueue = "session/updateQueue"
    public static let sessionAttachment = "session/attachment"
    public static let sessionFollow = "session/follow"

    /// `SessionAddress` is a tagged union on the wire, not a bare id.
    /// - Parameter sessionId: session to address.
    /// - Returns: the `{kind:"session", sessionId}` object every endpoint expects.
    static func sessionAddress(_ sessionId: String) -> JSONValue {
        .object(["kind": .string("session"), "sessionId": .string(sessionId)])
    }
    public static let sessionArchive = "workspace/archiveSession"
    /// Streamed workspace registry: the grouping the session list uses.
    public static let workspaceFollow = "workspace/follow"
    public static let workspacePinSession = "workspace/pinSession"
    public static let workspaceUnpinSession = "workspace/unpinSession"
    public static let workspaceUnarchiveSession = "workspace/unarchiveSession"
    public static let modelsCatalog = "models/catalog"
    public static let llmListProviders = "llm/listProviders"
    public static let llmListConfigurableProviders = "llm/listConfigurableProviders"
    public static let settingsDescribe = "settings/describe"
    public static let workspaceFilesList = "workspaceFiles/list"
    public static let fileUploadsUpload = "fileUploads/upload"
    public static let pluginManagerListBundles = "pluginManager/listBundles"
    /// The raw-byte route, an HTTP path rather than an RPC endpoint.
    public static let uploadBinaryPath = "/api/session/uploadFileBinary"
    /// Image types the Host's image branch accepts
    /// (`attachment-local`: `ImageAttachmentLimits.mediaTypes`). A caller must not
    /// send any other type as `mediaType`, or the Host refuses the upload as an
    /// unsupported image instead of accepting it as a file.
    public static let hostImageMediaTypes: Set<String> = ["image/png", "image/jpeg", "image/webp", "image/gif"]

    /// The `mediaType` query value for one upload: the type when the Host's image
    /// branch accepts it, otherwise nothing at all.
    /// @param mediaType - declared MIME type, when known.
    /// @returns the accepted image type, or nil for a plain file.
    static func hostImageMediaType(_ mediaType: String?) -> String? {
        guard let mediaType else { return nil }
        let lowercased = mediaType.lowercased()
        return hostImageMediaTypes.contains(lowercased) ? lowercased : nil
    }

    public let transport: any RpcCalling
    /// Raw-byte upload carrier; `nil` when the caller cannot stream.
    public let uploader: (any BinaryUploading)?

    private let lock = NSLock()
    private var absentEndpoints: Set<String> = []
    private var availability: [String: Bool] = [:]

    public init(transport: any RpcCalling, uploader: (any BinaryUploading)? = nil) {
        self.transport = transport
        self.uploader = uploader
    }

    // MARK: Capability state

    /// Whether `capability` is believed to exist on this Host.
    public func isAvailable(_ capability: EndpointCapability) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let known = availability[capability.rawValue] { return known }
        return !absentEndpoints.contains(capability.rawValue)
    }

    /// Probes an endpoint once; `false` means "not composed by this Host".
    ///
    /// Endpoints that need a real id cannot be probed without one, so they
    /// report their last known state instead of guessing.
    @discardableResult
    public func probe(_ capability: EndpointCapability) async throws -> Bool {
        if capability == .uploadFileBinary { return uploader != nil && isAvailable(capability) }
        guard let args = capability.probeArguments else { return isAvailable(capability) }
        do {
            _ = try await transport.callJSON(capability.rawValue, args, timeout: nil)
            recordAvailability(capability.rawValue, available: true)
            return true
        } catch {
            let failure = DshError.normalize(error)
            if failure.isEndpointAbsent(capability.rawValue) {
                recordAvailability(capability.rawValue, available: false)
                return false
            }
            throw failure
        }
    }

    /// Forgets capability knowledge (a reconnect may face another composition).
    public func resetCapabilities() {
        lock.lock()
        absentEndpoints = []
        availability = [:]
        lock.unlock()
    }

    private func recordAvailability(_ endpoint: String, available: Bool) {
        lock.lock()
        availability[endpoint] = available
        if available {
            absentEndpoints.remove(endpoint)
        } else {
            absentEndpoints.insert(endpoint)
        }
        lock.unlock()
    }

    private func normalize(_ error: Error, method: String) -> DshError {
        let failure = DshError.normalize(error)
        if failure.isEndpointAbsent(method) || failure.code == DshError.Code.methodNotAllowed {
            recordAvailability(method, available: false)
            let status = failure.details["status"]?.intValue
            return .endpointUnavailable(method, status: status)
        }
        return failure
    }

    private func call(_ method: String, _ args: [String: JSONValue]) async throws -> JSONValue {
        do {
            return try await transport.callJSON(method, args, timeout: nil)
        } catch {
            throw normalize(error, method: method)
        }
    }

    // MARK: Sessions

    /// `session/list`: every stored session, newest first, never truncated.
    public func listSessions() async throws -> [SessionSummary] {
        let value = try await call(SessionApi.sessionList, ["_request": .object([:])])
        let rows: [JSONValue]
        if let items = value.array("items") {
            rows = items
        } else if let items = value.arrayValue {
            rows = items
        } else {
            rows = []
        }
        return rows
            .compactMap { row in try? row.decode(as: SessionSummary.self) }
            // A row that lost its `sessionId` (a Host key change) would decode to
            // an empty id and collide with every other such row in `ForEach`.
            .filter { !$0.id.isEmpty }
    }

    /// `session/create`.
    public func createSession(
        cwd: String? = nil,
        workspaceId: String? = nil,
        agentPreset: String? = nil,
        sessionId: String? = nil
    ) async throws -> SessionSummary {
        let request = JSONValue.object(compact: [
            ("workspaceId", workspaceId.map { JSONValue.string($0) }),
            ("cwd", cwd.map { JSONValue.string($0) }),
            ("sessionId", sessionId.map { JSONValue.string($0) }),
            ("agentPreset", agentPreset.map { JSONValue.string($0) }),
        ])
        let value = try await call(SessionApi.sessionCreate, ["request": request])
        let createdId = value.string("sessionId") ?? sessionId ?? ""
        guard !createdId.isEmpty else {
            throw DshError.protocolFailure("session/create: response has no sessionId")
        }
        return SessionSummary(
            id: createdId,
            title: nil,
            updatedAt: Date(),
            running: false,
            archived: false,
            blank: true,
            agentAvailable: true,
            cwd: cwd)
    }

    /// `session/rename`; pins the title so automatic titling stops.
    @discardableResult
    public func renameSession(_ sessionId: String, to title: String) async throws -> String {
        let value = try await call(SessionApi.sessionRename, [
            "request": .object(["sessionId": .string(sessionId), "title": .string(title)]),
        ])
        let returned = value.string("title") ?? title
        return returned.isEmpty ? title : returned
    }

    /// `session/prompt`; returns the idempotency key echoed in the log.
    public func prompt(
        sessionId: String,
        content: [PromptContent],
        mode: PromptMode = .queue,
        requestId: String? = nil,
        clientTimeZone: String? = nil
    ) async throws -> PromptResult {
        let identifier = requestId ?? UUID().uuidString
        let request = JSONValue.object(compact: [
            ("requestId", .string(identifier)),
            ("sessionId", .string(sessionId)),
            ("mode", .string(mode.rawValue)),
            ("content", .array(content.map { $0.jsonValue })),
            ("clientTimeZone", clientTimeZone.map { JSONValue.string($0) }),
        ])
        let value = try await call(SessionApi.sessionPrompt, ["request": request])
        let returned = value.string("requestId") ?? value.stringValue ?? identifier
        return PromptResult(requestId: returned.isEmpty ? identifier : returned)
    }

    /// `session/cancel`: interrupts the running turn; accepted even when idle.
    public func cancel(_ sessionId: String) async throws {
        _ = try await call(SessionApi.sessionCancel, ["request": .object(["sessionId": .string(sessionId)])])
    }

    /// `session/page`: durable events strictly before `beforeSeq`, or the tail
    /// page ending exactly at `throughSeq`.
    ///
    /// `turnWindow` lets the Host cut the page on a turn boundary instead of in
    /// the middle of one: without it a page of `maxMessages` messages can be a
    /// single tool-heavy turn, which is a slice of the conversation rather than
    /// part of it.
    public func page(
        sessionId: String,
        throughSeq: Int,
        beforeSeq: Int? = nil,
        maxMessages: Int? = nil,
        turnWindow: (minMessages: Int, minTurns: Int)? = nil
    ) async throws -> SessionPage {
        let request = JSONValue.object(compact: [
            ("address", SessionApi.sessionAddress(sessionId)),
            ("throughSeq", .number(Double(throughSeq))),
            ("beforeSeq", beforeSeq.map { JSONValue.number(Double($0)) }),
            ("maxMessages", maxMessages.map { JSONValue.number(Double($0)) }),
            ("turnWindow", turnWindow.map { window in
                JSONValue.object([
                    "minMessages": .number(Double(window.minMessages)),
                    "minTurns": .number(Double(window.minTurns)),
                ])
            }),
        ])
        let value = try await call(SessionApi.sessionPage, ["request": request])
        let records = value.array("records") ?? []
        let events = records.compactMap { record in record["event"] }
        return SessionPage(events: events, hasMore: value.bool("hasMore") ?? false)
    }

    /// `session/selectModel`.
    public func selectModel(
        sessionId: String,
        provider: String,
        model: String,
        reasoningEffort: String? = nil
    ) async throws -> ModelSelection {
        let request = JSONValue.object(compact: [
            ("sessionId", .string(sessionId)),
            ("provider", .string(provider)),
            ("model", .string(model)),
            ("reasoningEffort", reasoningEffort.map { JSONValue.string($0) }),
        ])
        let value = try await call(SessionApi.sessionSelectModel, ["request": request])
        if let selected = value["selected"], let decoded = try? selected.decode(as: ModelSelection.self) {
            return decoded
        }
        return ModelSelection(provider: provider, model: model, reasoningEffort: reasoningEffort)
    }

    /// `session/updateQueue`: edit, remove or steer a still-queued prompt.
    public func updateQueue(
        sessionId: String,
        itemId: String,
        editText: String? = nil,
        remove: Bool = false,
        steer: Bool = false
    ) async throws {
        let action: JSONValue
        if remove {
            action = .object(["kind": .string("remove")])
        } else if steer {
            action = .object(["kind": .string("steer")])
        } else {
            action = .object([
                "kind": .string("edit"),
                "content": .array([.object(["type": .string("text"), "text": .string(editText ?? "")])]),
            ])
        }
        _ = try await call(SessionApi.sessionUpdateQueue, [
            "request": .object([
                "sessionId": .string(sessionId),
                "itemId": .string(itemId),
                "action": action,
            ]),
        ])
    }

    /// `session/attachment`: the durable image bytes behind a log reference.
    public func attachment(sessionId: String, attachmentId: String) async throws -> Data {
        let value = try await call(SessionApi.sessionAttachment, [
            "request": .object([
                "sessionId": .string(sessionId),
                "attachment": .object(["attachmentId": .string(attachmentId)]),
            ]),
        ])
        guard let encoded = value.string("data"), !encoded.isEmpty else {
            throw DshError.protocolFailure("session/attachment: response has no data")
        }
        guard let data = Data(base64Encoded: encoded) else {
            throw DshError.protocolFailure("session/attachment: data is not base64")
        }
        return data
    }

    /// `workspace/archiveSession`; returns the full archived set.
    ///
    /// rc.2 has no delete call, so the UI's "delete" archives (CONTRACT has no
    /// delete endpoint either).
    @discardableResult
    /// `workspace/archiveSession`.
    ///
    /// A session with running work is refused (`workspace/session-active`) unless
    /// the caller also asks to stop it, which is what the confirmation sheet
    /// offers when the row says it is running.
    /// @param sessionId - session to archive.
    /// @param stopActivity - stop the turn/subagents/jobs first, instead of failing.
    /// @returns the registry's archive set afterwards.
    public func archiveSession(_ sessionId: String, stopActivity: Bool = false) async throws -> [String] {
        var request: [String: JSONValue] = ["sessionId": .string(sessionId)]
        if stopActivity { request["stopActivity"] = .bool(true) }
        let value = try await call(SessionApi.sessionArchive, [
            "request": .object(request),
        ])
        return value.array("archivedSessionIds")?.compactMap { $0.stringValue } ?? []
    }

    /// `workspace/unarchiveSession`.
    /// @param sessionId - session to restore.
    /// @returns the registry's archive set afterwards.
    public func unarchiveSession(_ sessionId: String) async throws -> [String] {
        let value = try await call(SessionApi.workspaceUnarchiveSession, [
            "request": .object(["sessionId": .string(sessionId)]),
        ])
        return value.array("archivedSessionIds")?.compactMap { $0.stringValue } ?? []
    }

    /// `workspace/pinSession`: a pinned session leads its section.
    /// @param sessionId - session to pin.
    /// @returns the registry's pin set afterwards, most recently pinned first.
    public func pinSession(_ sessionId: String) async throws -> [String] {
        let value = try await call(SessionApi.workspacePinSession, [
            "request": .object(["sessionId": .string(sessionId)]),
        ])
        return value.array("pinnedSessionIds")?.compactMap { $0.stringValue } ?? []
    }

    /// `workspace/unpinSession`.
    /// @param sessionId - session to unpin.
    /// @returns the registry's pin set afterwards.
    public func unpinSession(_ sessionId: String) async throws -> [String] {
        let value = try await call(SessionApi.workspaceUnpinSession, [
            "request": .object(["sessionId": .string(sessionId)]),
        ])
        return value.array("pinnedSessionIds")?.compactMap { $0.stringValue } ?? []
    }

    // MARK: Catalog and settings

    /// `models/catalog`.
    public func modelCatalog() async throws -> ModelCatalog {
        let value = try await call(SessionApi.modelsCatalog, [:])
        return try value.decode(as: ModelCatalog.self)
    }

    /// `llm/listProviders`: registered provider routes.
    public func listProviders() async throws -> [ProviderSummary] {
        let value = try await call(SessionApi.llmListProviders, [:])
        return (value.arrayValue ?? []).compactMap { row in try? row.decode(as: ProviderSummary.self) }
    }

    /// `llm/listConfigurableProviders`: every declared route, registered or not.
    public func listConfigurableProviders() async throws -> [ConfigurableProvider] {
        let value = try await call(SessionApi.llmListConfigurableProviders, [:])
        return (value.arrayValue ?? []).compactMap { row in try? row.decode(as: ConfigurableProvider.self) }
    }

    /// `settings/describe` (read-only view of the Host's settings document).
    public func describeSettings() async throws -> SettingsDescription {
        let value = try await call(SessionApi.settingsDescribe, [:])
        return (try? value.decode(as: SettingsDescription.self))
            ?? SettingsDescription(writable: false, hasDocument: false, namespaces: [])
    }

    /// `workspaceFiles/list`; `path` `""` means the workspace root.
    public func listWorkspaceFiles(sessionId: String, path: String = "") async throws -> [WorkspaceFileEntry] {
        let wire = path.isEmpty ? "." : path
        let value = try await call(SessionApi.workspaceFilesList, [
            "workspaceFileScopeId": .string(sessionId),
            "path": .string(wire),
        ])
        let raw = value.array("entries") ?? value.arrayValue ?? []
        return raw.compactMap { row in try? row.decode(as: WorkspaceFileEntry.self) }
    }

    /// `pluginManager/listBundles` (read-only): installed bundle rows.
    ///
    /// Kept as raw JSON because the Settings screen only lists them; the Host
    /// owns the shape and may extend it.
    public func listPluginBundles() async throws -> [JSONValue] {
        let value = try await call(SessionApi.pluginManagerListBundles, [:])
        if let bundles = value.array("bundles") {
            return bundles
        }
        return value.arrayValue ?? []
    }

    // MARK: Uploads

    /// Stages a file for a later prompt.
    ///
    /// Prefers the Host's raw-byte route (`POST /api/session/uploadFileBinary`,
    /// streamed to disk). A Host without it answers 404 / an absent endpoint,
    /// and the inline `fileUploads/upload` RPC is used instead. Never guesses
    /// after a lost or malformed response.
    public func uploadFile(
        sessionId: String,
        name: String,
        mediaType: String? = nil,
        data: Data,
        timeout: TimeInterval? = 600
    ) async throws -> UploadReceipt {
        // The capability key is the RPC name (`session/uploadFileBinary`); recording
        // the HTTP path here instead meant `isAvailable(.uploadFileBinary)` never saw
        // the answer, so every upload on a Host without the route wasted a 404 first.
        let uploadCapability = EndpointCapability.uploadFileBinary.rawValue
        if let uploader, !data.isEmpty, isAvailable(.uploadFileBinary) {
            do {
                let value = try await uploader.postBinary(
                    path: SessionApi.uploadBinaryPath,
                    query: [
                        URLQueryItem(name: "sessionId", value: sessionId),
                        URLQueryItem(name: "name", value: name),
                        // The query type selects the Host's *image* branch, which
                        // rejects anything outside png/jpeg/webp/gif; omitting it
                        // is what routes a PDF/zip/text file through the stream
                        // branch. So only a type the Host accepts is sent.
                        URLQueryItem(name: "mediaType", value: SessionApi.hostImageMediaType(mediaType)),
                    ].filter { $0.value?.isEmpty == false },
                    body: data,
                    contentType: "application/octet-stream",
                    timeout: timeout)
                let receipt = try value.decode(as: UploadReceipt.self)
                guard !receipt.receiptId.isEmpty else {
                    throw DshError.protocolFailure("session/uploadFileBinary: no receipt")
                }
                recordAvailability(uploadCapability, available: true)
                return receipt
            } catch {
                let failure = DshError.normalize(error)
                let missing = failure.isEndpointAbsent(SessionApi.uploadBinaryPath)
                    || (failure.details["status"]?.intValue == 404)
                guard missing else { throw failure }
                recordAvailability(uploadCapability, available: false)
            }
        }

        let request = JSONValue.object(compact: [
            ("data", .string(data.base64EncodedString())),
            ("name", .string(name)),
        ])
        let value = try await call(SessionApi.fileUploadsUpload, [
            "agentId": .string(sessionId),
            "request": request,
        ])
        let receipt = try value.decode(as: UploadReceipt.self)
        guard !receipt.receiptId.isEmpty else {
            throw DshError.protocolFailure("fileUploads/upload: no receipt")
        }
        return receipt
    }
}

import Foundation
import Security

/// One paired device's durable identity for one Host origin (CONTRACT §2).
///
/// Stored in the Keychain as JSON, one item per Host, service
/// `dev.dshios.host.<origin>`. `deviceToken` is the only long-lived secret the
/// client holds; it is never sent anywhere except `/ios/auth/{renew,probe}` and
/// it never appears in a URL.
public struct HostCredential: Codable, Equatable, Sendable {
    /// Host origin, e.g. `http://192.168.1.20:3445`.
    public let origin: URL
    /// Plugin instance identity (`sha256(stateDir)` prefix, 16 hex).
    public let instanceId: String
    /// This device's stable id (16 random bytes, hex).
    public let deviceId: String
    /// This device's bearer secret (32 random bytes, base64url).
    public let deviceToken: String
    /// User-visible device label sent at pairing time.
    public let label: String

    public init(origin: URL, instanceId: String, deviceId: String, deviceToken: String, label: String) {
        self.origin = origin
        self.instanceId = instanceId
        self.deviceId = deviceId
        self.deviceToken = deviceToken
        self.label = label
    }

    /// Keychain key for this Host ("one HostCredential JSON per host").
    public var originKey: String { OriginKey.normalized(origin) }

    /// A copy carrying a rotated token/instance, used after `/ios/auth/renew`.
    public func replacing(instanceId: String? = nil, deviceToken: String? = nil, label: String? = nil) -> HostCredential {
        HostCredential(
            origin: origin,
            instanceId: instanceId ?? self.instanceId,
            deviceId: deviceId,
            deviceToken: deviceToken ?? self.deviceToken,
            label: label ?? self.label)
    }
}

/// Canonical spelling of an origin, so the Keychain key, `HostRef.id` and the
/// UI's identity all agree.
public enum OriginKey {
    /// Scheme + authority with a lowercased host and no trailing slash.
    public static func normalized(_ url: URL) -> String {
        var text = url.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        if var components = URLComponents(string: text) {
            components.scheme = components.scheme?.lowercased()
            components.host = components.host?.lowercased()
            return components.string ?? text
        }
        return text
    }

    /// Parses user input ("192.168.1.20:3445", "http://host:3445/") into an
    /// origin URL, defaulting to `http://` when no scheme is given.
    public static func parse(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let candidate = text.contains("://") ? text : "http://\(text)"
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return URL(string: normalized(url))
    }
}

/// One live authenticated session on the plugin's listener.
///
/// `sessionToken` lives only in memory: it is re-minted by `/ios/auth/renew`
/// after a restart or a 401, so it must never be persisted.
public struct AuthSession: Equatable, Sendable {
    public let sessionToken: String
    public let sessionExpiresAt: Date?
    public let deviceExpiresAt: Date?

    public init(sessionToken: String, sessionExpiresAt: Date?, deviceExpiresAt: Date?) {
        self.sessionToken = sessionToken
        self.sessionExpiresAt = sessionExpiresAt
        self.deviceExpiresAt = deviceExpiresAt
    }

    /// Whether the token is still usable (30 s of leeway for clock skew).
    public func isValid(now: Date = Date(), leeway: TimeInterval = 30) -> Bool {
        guard !sessionToken.isEmpty else { return false }
        guard let expires = sessionExpiresAt else { return true }
        return expires.timeIntervalSince(now) > leeway
    }
}

/// The pairing response of `POST /ios/auth/pair`.
public struct DeviceRegistration: Equatable, Sendable {
    public let protocolVersion: String
    public let instanceId: String
    public let deviceId: String
    public let deviceToken: String
    public let deviceExpiresAt: Date?
    public let sessionToken: String
    public let sessionExpiresAt: Date?
}

/// The answer of `GET /ios/health` (unauthenticated, CONTRACT §2).
public struct HostHealth: Equatable, Sendable {
    public let ok: Bool
    public let protocolVersion: String?
    public let instanceId: String?
    public let name: String?
    public let version: String?
}

/// What a device may ask its Host about its own identity.
public struct DeviceProbe: Equatable, Sendable {
    public let ok: Bool
    public let instanceId: String?
    public let deviceId: String?
    public let deviceExpiresAt: Date?
}

/// Scrubbed view of one Host the user added by address (no credential yet).
public struct HostAddress: Equatable, Sendable {
    public let origin: URL
    public let health: HostHealth?

    public init(origin: URL, health: HostHealth?) {
        self.origin = origin
        self.health = health
    }
}

/// The credential operations the transport needs from a Host connection.
///
/// `HttpCarrier` calls this for every request: it reads the current session
/// token, and on a 401 it performs exactly one silent re-authentication. An
/// actor implements it so concurrent requests share one renewal.
public protocol DeviceAuth: AnyObject, Sendable {
    /// This device's id, sent as `X-Device-Id`.
    func deviceId() async -> String
    /// The current session token, or `nil` when it must be renewed first.
    func currentSession() async -> AuthSession?
    /// Exchanges the device token for a fresh session token.
    func renewSession() async throws -> AuthSession
    /// Revokes this device and ends its session (`POST /ios/auth/logout`).
    func logout() async throws
}

/// Durable storage for per-Host credentials.
///
/// Keychain-backed in the app; in-memory in tests. `HostStore` takes this as an
/// injected dependency so the "unlimited hosts" guarantee is testable without
/// touching the Keychain.
public protocol CredentialStoring: AnyObject {
    func save(_ credential: HostCredential) throws
    func load(origin: URL) throws -> HostCredential?
    func delete(origin: URL) throws
    func loadAll() throws -> [HostCredential]
}

// MARK: - Keychain

/// Keychain-backed credential storage.
///
/// One `kSecClassGenericPassword` item per Host:
/// * service `dev.dshios.host.<origin>`, account `credential`, value = JSON;
/// * accessibility `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so the
///   token survives a reboot + first unlock but never leaves this device and is
///   never restored onto another one.
///
/// An auxiliary index item (service `dev.dshios.hosts`, account `origins`)
/// lists the origins so `loadAll()` can enumerate them; the Keychain cannot
/// query services by prefix.
public final class KeychainStore: CredentialStoring, @unchecked Sendable {
    /// Prefix of every credential service name.
    public static let servicePrefix = "dev.dshios.host."
    /// Service of the origin index (no origin segment: it is host-independent).
    public static let indexService = "dev.dshios.hosts"
    /// Account of the origin index.
    public static let indexAccount = "origins"
    /// Account of a credential item under its service.
    public static let credentialAccount = "credential"

    private let lock = NSLock()

    public init() {}

    /// `dev.dshios.host.<normalized origin>`.
    public static func service(for origin: URL) -> String {
        servicePrefix + OriginKey.normalized(origin)
    }

    public func save(_ credential: HostCredential) throws {
        lock.lock()
        defer { lock.unlock() }
        let data = try JSONEncoder().encode(credential)
        try write(service: Self.service(for: credential.origin), account: Self.credentialAccount, data: data)
        var origins = readOriginIndex()
        let key = credential.originKey
        if !origins.contains(key) {
            origins.append(key)
            try writeOriginIndex(origins)
        }
    }

    public func load(origin: URL) throws -> HostCredential? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try read(service: Self.service(for: origin), account: Self.credentialAccount) else {
            return nil
        }
        return try JSONDecoder().decode(HostCredential.self, from: data)
    }

    public func delete(origin: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        try remove(service: Self.service(for: origin), account: Self.credentialAccount)
        let key = OriginKey.normalized(origin)
        var origins = readOriginIndex()
        if let index = origins.firstIndex(of: key) {
            origins.remove(at: index)
            try writeOriginIndex(origins)
        }
    }

    public func loadAll() throws -> [HostCredential] {
        lock.lock()
        defer { lock.unlock() }
        let origins = readOriginIndex()
        var credentials: [HostCredential] = []
        credentials.reserveCapacity(origins.count)
        for key in origins {
            guard let url = URL(string: key) else { continue }
            guard let data = try read(service: Self.service(for: url), account: Self.credentialAccount) else {
                continue
            }
            if let credential = try? JSONDecoder().decode(HostCredential.self, from: data) {
                credentials.append(credential)
            }
        }
        return credentials
    }

    // MARK: Raw item access

    private func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private func read(service: String, account: String) throws -> Data? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            return item as? Data
        case errSecItemNotFound:
            return nil
        default:
            throw DshError(
                code: DshError.Code.keychainFailed,
                message: "Keychain read failed (\(status)) for \(service)")
        }
    }

    private func write(service: String, account: String, data: Data) throws {
        var query = baseQuery(service: service, account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let updateQuery = baseQuery(service: service, account: account)
            let attributes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            status = SecItemUpdate(updateQuery as CFDictionary, attributes as CFDictionary)
        }
        guard status == errSecSuccess else {
            throw DshError(
                code: DshError.Code.keychainFailed,
                message: "Keychain write failed (\(status)) for \(service)")
        }
    }

    private func remove(service: String, account: String) throws {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DshError(
                code: DshError.Code.keychainFailed,
                message: "Keychain delete failed (\(status)) for \(service)")
        }
    }

    private func readOriginIndex() -> [String] {
        guard let data = try? read(service: Self.indexService, account: Self.indexAccount),
              let origins = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return origins
    }

    private func writeOriginIndex(_ origins: [String]) throws {
        let data = try JSONEncoder().encode(origins)
        try write(service: Self.indexService, account: Self.indexAccount, data: data)
    }
}

// MARK: - Pairing link

/// A parsed `dshios://pair?o=<b64url origin>&i=<instance>&k=dsh1.<instance>.<token>`.
///
/// `o` is base64url so the origin's `:` and `//` survive one URL-encoding pass
/// (CONTRACT §1). The parser also accepts the older `#key=dsh1.…` fragment form
/// some QR renderers produce, and a bare origin is never accepted: pairing
/// always needs a one-time token.
public struct PairingLink: Equatable, Sendable {
    /// Host origin decoded from `o`.
    public let origin: URL
    /// Plugin instance id from `i`.
    public let instanceId: String
    /// The one-time token (the third `.`-separated part of `k`).
    public let token: String
    /// The full `k` value, kept so a re-share reproduces the original link.
    public let key: String

    public init(origin: URL, instanceId: String, token: String) {
        self.origin = origin
        self.instanceId = instanceId
        self.token = token
        self.key = "dsh1.\(instanceId).\(token)"
    }

    private init(origin: URL, instanceId: String, token: String, key: String) {
        self.origin = origin
        self.instanceId = instanceId
        self.token = token
        self.key = key
    }

    /// Parses a URL delivered by the `dshios://` scheme.
    public init?(url: URL) {
        self.init(string: url.absoluteString)
    }

    /// Parses a link string; `nil` for anything that is not a complete pair link.
    public init?(string: String) {
        guard let parsed = try? PairingLink.parse(string) else { return nil }
        self = parsed
    }

    /// Parses a link string, reporting why it is invalid.
    public static func parse(_ raw: String) throws -> PairingLink {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw DshError(code: DshError.Code.pairingInvalid, message: "empty pairing link")
        }
        guard let components = URLComponents(string: text),
              components.scheme?.lowercased() == "dshios" else {
            throw DshError(
                code: DshError.Code.pairingInvalid,
                message: "not a dshios:// link: \(text.prefix(64))")
        }
        let host = (components.host ?? "").lowercased()
        let path = components.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        guard host == "pair" || path == "pair" else {
            throw DshError(
                code: DshError.Code.pairingInvalid,
                message: "unsupported dshios:// destination \"\(host.isEmpty ? path : host)\"")
        }

        var params: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value { params[item.name] = value }
        }
        // Compatibility: `dshios://#key=dsh1.…` plus `o`/`i` query parameters.
        if params["k"] == nil, let fragment = components.fragment, !fragment.isEmpty {
            for field in fragment.split(separator: "&") {
                let parts = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                let name = String(parts[0]).removingPercentEncoding ?? String(parts[0])
                let value = String(parts[1]).removingPercentEncoding ?? String(parts[1])
                if params[name] == nil { params[name] = value }
            }
        }

        guard let encodedOrigin = params["o"], !encodedOrigin.isEmpty else {
            throw DshError(code: DshError.Code.pairingInvalid, message: "pair link has no origin (o)")
        }
        guard let instanceId = params["i"]?.trimmingCharacters(in: .whitespaces), !instanceId.isEmpty else {
            throw DshError(code: DshError.Code.pairingInvalid, message: "pair link has no instance (i)")
        }
        guard let key = params["k"]?.trimmingCharacters(in: .whitespaces), !key.isEmpty else {
            throw DshError(code: DshError.Code.pairingInvalid, message: "pair link has no key (k)")
        }

        let origin = try Self.decodeOrigin(encodedOrigin)
        let (keyInstance, token) = try Self.splitKey(key)
        guard keyInstance == instanceId else {
            throw DshError(
                code: DshError.Code.pairingInvalid,
                message: "pair link key instance \"\(keyInstance)\" does not match i=\"\(instanceId)\"")
        }
        return PairingLink(origin: origin, instanceId: instanceId, token: token, key: key)
    }

    /// The canonical link for this pairing (round-trips through ``init?(string:)``).
    public var url: URL {
        var components = URLComponents()
        components.scheme = "dshios"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "o", value: Base64URL.encode(Data(origin.absoluteString.utf8))),
            URLQueryItem(name: "i", value: instanceId),
            URLQueryItem(name: "k", value: key),
        ]
        return components.url ?? URL(string: "dshios://pair")!
    }

    private static func decodeOrigin(_ encoded: String) throws -> URL {
        var text: String?
        if let data = Base64URL.decode(encoded), let decoded = String(data: data, encoding: .utf8) {
            text = decoded
        }
        if text == nil {
            // Tolerate a plain (percent-encoded) origin for hand-written links.
            text = encoded.removingPercentEncoding ?? encoded
        }
        guard let candidate = text, let url = OriginKey.parse(candidate) else {
            throw DshError(
                code: DshError.Code.pairingInvalid,
                message: "pair link origin is not an http(s) origin")
        }
        return url
    }

    private static func splitKey(_ key: String) throws -> (instanceId: String, token: String) {
        let parts = key.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0].lowercased() == "dsh1" else {
            throw DshError(
                code: DshError.Code.pairingInvalid,
                message: "pair key must be dsh1.<instanceId>.<token>")
        }
        guard !parts[1].isEmpty, !parts[2].isEmpty else {
            throw DshError(code: DshError.Code.pairingInvalid, message: "pair key has an empty part")
        }
        return (parts[1], parts[2])
    }
}

// MARK: - base64url

/// Unpadded base64url, the encoding DSH uses for tokens and the `o` field.
public enum Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ text: String) -> Data? {
        var value = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = value.count % 4
        if remainder > 0 {
            value += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: value)
    }
}

// MARK: - Auth client

/// `/ios/auth/*` client plus the credential it holds (CONTRACT §2).
///
/// The actor owns the device credential, the in-memory session token, and a
/// single in-flight renewal so a burst of 401s produces one `/ios/auth/renew`.
public actor DeviceAuthClient: DeviceAuth {
    /// Version stamped into the pairing request; the UI layer may override it.
    public static let defaultClientVersion = "0.1.0"

    /// This Host's durable credential.
    public private(set) var credential: HostCredential

    private let origin: URL
    private let session: URLSession
    private let keychain: (any CredentialStoring)?
    private let clientVersion: String
    private let logger: (@Sendable (String) -> Void)?

    private var cachedSession: AuthSession?
    private var renewal: Task<AuthSession, Error>?
    /// The last failed renewal, so a dead host cannot make every foreground action
    /// wait out a fresh timeout.
    private var lastRenewFailure: (at: Date, error: DshError)?

    public init(
        credential: HostCredential,
        session: URLSession? = nil,
        keychain: (any CredentialStoring)? = nil,
        clientVersion: String = DeviceAuthClient.defaultClientVersion,
        logger: (@Sendable (String) -> Void)? = nil
    ) {
        self.credential = credential
        self.origin = credential.origin
        self.session = session ?? DeviceAuthClient.makeSession()
        self.keychain = keychain
        self.clientVersion = clientVersion
        self.logger = logger
    }

    /// A `URLSession` suitable for plugin calls: short timeouts, no cookies.
    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.httpShouldSetCookies = false
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    /// How long one `/ios/auth/renew` may take before the caller is told the host
    /// is unreachable.
    ///
    /// Renewal gates the first request after a cold start and every reconnect, so
    /// the waits add up: the field report was「操作失败 /ios/auth/renew: time out」
    /// on the home screen, where a 30 s per-attempt timeout was long enough to look
    /// like a freeze and to repeat on every reconnect backoff step.
    static let renewTimeout: TimeInterval = 8
    /// Minimum gap between two renewal attempts after a failure.
    static let renewCooldown: TimeInterval = 2

    // MARK: DeviceAuth

    public func deviceId() async -> String { credential.deviceId }

    /// Adopts a credential re-read from the Keychain.
    ///
    /// The session object for a host is created once and lives for the process, so
    /// a credential that could not be read at that moment (the device was still
    /// locked right after launch) has to be able to arrive afterwards; without this
    /// the host stayed「需配对」until the app was relaunched.
    /// @param credential - the freshly loaded credential.
    func adopt(_ credential: HostCredential) {
        self.credential = credential
        cachedSession = nil
        lastRenewFailure = nil
    }

    /// Re-examines a refused session.
    ///
    /// A 401 on the socket usually means the Host restarted (its session table lives
    /// in memory), but it can also mean this device was revoked. Only the renew
    /// endpoint can tell the two apart, and nothing else was asking it: a revoked
    /// device used to reconnect forever while the host row still showed it online.
    /// @returns the pairing error when the device was refused, nil when a fresh
    ///   session was minted or the failure was transient.
    func refreshAfterRefusal() async -> DshError? {
        cachedSession = nil
        lastRenewFailure = nil
        do {
            _ = try await renewSession()
            return nil
        } catch let failure as DshError where failure.needsPairing {
            return failure
        } catch {
            // Transient (offline, timeout): the supervisor's reconnect will retry.
            return nil
        }
    }

    public func currentSession() async -> AuthSession? {
        guard let cachedSession, cachedSession.isValid() else { return nil }
        return cachedSession
    }

    public func renewSession() async throws -> AuthSession {
        if let renewal {
            return try await renewal.value
        }
        // Fail fast inside the cooldown: a host that just timed out will time out
        // again, and every foreground action used to pay for a fresh timeout.
        if let lastRenewFailure,
           Date().timeIntervalSince(lastRenewFailure.at) < DeviceAuthClient.renewCooldown {
            throw lastRenewFailure.error
        }
        let origin = self.origin
        let session = self.session
        let credential = self.credential
        let clientVersion = self.clientVersion
        // One in-flight renewal: a burst of 401s must not mint a burst of
        // sessions (the plugin rate-limits by source address).
        let task = Task<AuthSession, Error> {
            var attempt = 0
            while true {
                do {
                    return try await DeviceAuthClient.performRenew(
                        origin: origin,
                        session: session,
                        credential: credential,
                        clientVersion: clientVersion)
                } catch {
                    let failure = DshError.normalize(error)
                    attempt += 1
                    // One retry, only for a transient failure: a Wi-Fi → cellular
                    // handover loses the first attempt and succeeds moments later,
                    // and demanding a re-pair for that is exactly what made the app
                    // ask for pairing again after being reopened.
                    let transient = failure.retryable && !failure.needsPairing
                    guard transient, attempt < 2 else { throw failure }
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            }
        }
        renewal = task
        defer { renewal = nil }
        do {
            let renewed = try await task.value
            cachedSession = renewed
            lastRenewFailure = nil
            return renewed
        } catch {
            let failure = DshError.normalize(error)
            lastRenewFailure = (Date(), failure)
            throw failure
        }
    }

    public func logout() async throws {
        let bearer = cachedSession?.sessionToken
        var headers: [String: String] = [:]
        if let bearer { headers["Authorization"] = "Bearer \(bearer)" }
        _ = try await perform(
            method: "POST",
            path: "/ios/auth/logout",
            body: .object([:]),
            extraHeaders: headers)
        cachedSession = nil
    }

    // MARK: Pairing

    /// Pairs this device using a QR/deep link, and returns an auth client that
    /// already holds a session token.
    public static func pair(
        link: PairingLink,
        label: String,
        clientVersion: String = DeviceAuthClient.defaultClientVersion,
        session: URLSession? = nil,
        keychain: (any CredentialStoring)? = nil,
        logger: (@Sendable (String) -> Void)? = nil
    ) async throws -> DeviceAuthClient {
        let client = DeviceAuthClient(
            credential: HostCredential(
                origin: link.origin,
                instanceId: link.instanceId,
                deviceId: "",
                deviceToken: "",
                label: label),
            session: session,
            keychain: keychain,
            clientVersion: clientVersion,
            logger: logger)
        let registration = try await client.register(label: label, token: link.token)
        let credential = HostCredential(
            origin: link.origin,
            instanceId: registration.instanceId,
            deviceId: registration.deviceId,
            deviceToken: registration.deviceToken,
            label: label)
        await client.adopt(credential, session: AuthSession(
            sessionToken: registration.sessionToken,
            sessionExpiresAt: registration.sessionExpiresAt,
            deviceExpiresAt: registration.deviceExpiresAt))
        return client
    }

    /// `POST /ios/auth/pair`.
    public func register(label: String, token: String) async throws -> DeviceRegistration {
        let body: JSONValue = .object([
            "token": .string(token),
            "label": .string(label),
            "platform": .string("ios"),
            "clientVersion": .string(clientVersion),
        ])
        let value = try await perform(method: "POST", path: "/ios/auth/pair", body: body)
        guard let object = value.objectValue else {
            throw DshError.protocolFailure("/ios/auth/pair: response is not an object")
        }
        guard let instanceId = object["instanceId"]?.stringValue, !instanceId.isEmpty,
              let deviceId = object["deviceId"]?.stringValue, !deviceId.isEmpty,
              let deviceToken = object["deviceToken"]?.stringValue, !deviceToken.isEmpty,
              let sessionToken = object["sessionToken"]?.stringValue, !sessionToken.isEmpty else {
            throw DshError.protocolFailure("/ios/auth/pair: response is missing device/session fields")
        }
        return DeviceRegistration(
            protocolVersion: object["protocol"]?.stringValue ?? "1",
            instanceId: instanceId,
            deviceId: deviceId,
            deviceToken: deviceToken,
            deviceExpiresAt: object.date("deviceExpiresAt"),
            sessionToken: sessionToken,
            sessionExpiresAt: object.date("sessionExpiresAt"))
    }

    /// `POST /ios/auth/probe` — confirms this device token is still accepted
    /// without minting a new session.
    public func probe() async throws -> DeviceProbe {
        let value = try await perform(
            method: "POST",
            path: "/ios/auth/probe",
            body: .object(["deviceToken": .string(credential.deviceToken)]))
        let object = value.objectValue ?? [:]
        return DeviceProbe(
            ok: object["ok"]?.boolValue ?? true,
            instanceId: object["instanceId"]?.stringValue,
            deviceId: object["deviceId"]?.stringValue,
            deviceExpiresAt: object.date("deviceExpiresAt"))
    }

    /// The current credential after any rotation.
    public func currentCredential() async -> HostCredential { credential }

    /// The current session token, live only (used by tests/diagnostics).
    public func currentToken() async -> AuthSession? { cachedSession }

    // MARK: Internals

    private func adopt(_ credential: HostCredential, session: AuthSession) {
        self.credential = credential
        self.cachedSession = session
        persist(credential)
    }

    private func persist(_ credential: HostCredential) {
        guard let keychain else { return }
        do {
            try keychain.save(credential)
        } catch {
            logger?("credential persistence failed: \(error)")
        }
    }

    private static func performRenew(
        origin: URL,
        session: URLSession,
        credential: HostCredential,
        clientVersion: String
    ) async throws -> AuthSession {
        let value: JSONValue
        do {
            value = try await DeviceAuthClient.post(
                origin: origin,
                session: session,
                path: "/ios/auth/renew",
                body: .object(["deviceToken": .string(credential.deviceToken)]),
                extraHeaders: [:],
                timeout: renewTimeout)
        } catch let failure as DshError where failure.code == DshError.Code.sessionExpired {
            // This endpoint answers 401 only when the *device* is unusable: an
            // unknown, revoked or expired token. That is the one place a 401 really
            // means "pair again", so it is upgraded here rather than for every 401
            // in the app.
            throw DeviceAuthClient.deviceRefusal(failure)
        }
        guard let object = value.objectValue else {
            throw DshError.protocolFailure("/ios/auth/renew: response is not an object")
        }
        guard let token = object["sessionToken"]?.stringValue, !token.isEmpty else {
            throw DshError.protocolFailure("/ios/auth/renew: response has no sessionToken")
        }
        return AuthSession(
            sessionToken: token,
            sessionExpiresAt: object.date("sessionExpiresAt"),
            deviceExpiresAt: object.date("deviceExpiresAt"))
    }

    /// Turns a refused renewal into the pairing error it really is.
    ///
    /// The plugin distinguishes the reasons in its answer body (`DEVICE_REVOKED`,
    /// `DEVICE_UNKNOWN`, `DEVICE_EXPIRED`); the client keeps that code so the UI can
    /// say which one happened.
    /// @param failure - the 401 from `/ios/auth/renew`.
    /// @returns the pairing error.
    private static func deviceRefusal(_ failure: DshError) -> DshError {
        for code in ["DEVICE_REVOKED", "DEVICE_UNKNOWN", "DEVICE_EXPIRED"]
        where failure.message.contains(code) {
            return DshError.needsPairing(code: code, message: failure.message)
        }
        return DshError.needsPairing(
            code: DshError.Code.needsPairing,
            message: failure.message)
    }

    /// One plugin call; `path` is an absolute path on the plugin listener.
    private func perform(
        method: String,
        path: String,
        body: JSONValue?,
        extraHeaders: [String: String] = [:]
    ) async throws -> JSONValue {
        try await DeviceAuthClient.send(
            method: method,
            origin: origin,
            session: session,
            path: path,
            body: body,
            extraHeaders: extraHeaders)
    }

    private static func post(
        origin: URL,
        session: URLSession,
        path: String,
        body: JSONValue,
        extraHeaders: [String: String],
        timeout: TimeInterval? = nil
    ) async throws -> JSONValue {
        try await send(
            method: "POST",
            origin: origin,
            session: session,
            path: path,
            body: body,
            extraHeaders: extraHeaders,
            timeout: timeout)
    }

    private static func send(
        method: String,
        origin: URL,
        session: URLSession,
        path: String,
        body: JSONValue?,
        extraHeaders: [String: String],
        timeout: TimeInterval? = nil
    ) async throws -> JSONValue {
        guard let url = URL(string: OriginKey.normalized(origin) + path) else {
            throw DshError(code: DshError.Code.pairingInvalid, message: "invalid origin \(origin)")
        }
        var request = URLRequest(url: url)
        if let timeout { request.timeoutInterval = timeout }
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: key) }
        if let body {
            do {
                request.httpBody = try body.encodedData()
            } catch {
                throw DshError.protocolFailure("\(path): could not encode request body")
            }
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw DshError.transport(error, context: "\(path)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw DshError.protocolFailure("\(path): response is not HTTP")
        }
        let text = String(decoding: data, as: UTF8.self)
        guard http.statusCode == 200 else {
            throw DshError.http(status: http.statusCode, endpoint: path, body: text.isEmpty ? nil : text)
        }
        guard !data.isEmpty else {
            throw DshError.protocolFailure("\(path): empty response body")
        }
        if let value = try? JSONValue.decode(from: data) { return value }
        throw DshError.protocolFailure("\(path): response is not JSON")
    }

    /// `GET /ios/health`, the unauthenticated handshake of the plugin listener.
    public static func fetchHealth(
        origin: URL,
        session: URLSession? = nil,
        timeout: TimeInterval = 10
    ) async throws -> HostHealth {
        guard let url = URL(string: OriginKey.normalized(origin) + "/ios/health") else {
            throw DshError.protocolFailure("invalid origin \(origin)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        let effectiveSession = session ?? makeSession()
        do {
            (data, response) = try await effectiveSession.data(for: request)
        } catch {
            throw DshError.transport(error, context: "GET /ios/health")
        }
        guard let http = response as? HTTPURLResponse else {
            throw DshError.protocolFailure("GET /ios/health: response is not HTTP")
        }
        guard http.statusCode == 200 else {
            throw DshError.http(
                status: http.statusCode,
                endpoint: "GET /ios/health",
                body: String(decoding: data, as: UTF8.self))
        }
        guard let value = try? JSONValue.decode(from: data), let object = value.objectValue else {
            throw DshError.protocolFailure("GET /ios/health: response is not a JSON object")
        }
        return HostHealth(
            ok: object["ok"]?.boolValue ?? false,
            protocolVersion: object["protocol"]?.stringValue,
            instanceId: object["instanceId"]?.stringValue,
            name: object["name"]?.stringValue,
            version: object["version"]?.stringValue)
    }
}

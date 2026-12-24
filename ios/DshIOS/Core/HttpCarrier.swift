import Foundation

/// One unary DSH call: `POST /api/<method>` with named JSON args.
///
/// Kept as a protocol so `EventsStream`, `SessionApi` and the tests can inject a
/// fake without a socket or a Keychain.
public protocol RpcCalling: AnyObject, Sendable {
    /// Calls `method` and returns the success value; throws `DshError`.
    func callJSON(_ method: String, _ args: [String: JSONValue], timeout: TimeInterval?) async throws -> JSONValue
}

/// The raw-byte upload route (`POST /api/session/uploadFileBinary`).
public protocol BinaryUploading: AnyObject, Sendable {
    func postBinary(
        path: String,
        query: [URLQueryItem],
        body: Data,
        contentType: String,
        timeout: TimeInterval?
    ) async throws -> JSONValue
}

public extension RpcCalling {
    /// Convenience with the carrier's default timeout.
    func callJSON(_ method: String, _ args: [String: JSONValue]) async throws -> JSONValue {
        try await callJSON(method, args, timeout: nil)
    }
}

/// `URLSession`-based unary carrier for one Host origin.
///
/// Every request injects the plugin's two identity headers (CONTRACT §2):
///
/// ```
/// Authorization: Bearer <sessionToken>
/// X-Device-Id: <deviceId>
/// ```
///
/// A 401 triggers **one** silent re-authentication through the injected
/// `DeviceAuth` and then repeats the same request (same `rpcId`, so a Host-side
/// idempotency check still sees one call). A second 401, or a 403/identity
/// refusal, surfaces as `DshError.needsPairing` — the UI must re-pair instead of
/// retrying.
///
/// The carrier is immutable apart from the auth actor, so it is safe to share
/// across tasks and to hold in an actor.
public final class HttpCarrier: RpcCalling, BinaryUploading, @unchecked Sendable {
    /// Prefix every unary endpoint hangs off.
    public static let apiPrefix = "/api/"

    public let origin: URL
    public let auth: any DeviceAuth
    /// Default request timeout; the plugin proxies with 120 s (CONTRACT §2).
    public let timeout: TimeInterval
    /// Response size guard: a `session/follow` snapshot can be large, nothing
    /// legitimate approaches this.
    public let maxResponseBytes: Int
    /// Request size guard: the plugin caps bodies at 160 MiB.
    public let maxRequestBytes: Int
    public let urlSession: URLSession

    private let logger: (@Sendable (String) -> Void)?

    public init(
        origin: URL,
        auth: any DeviceAuth,
        urlSession: URLSession? = nil,
        timeout: TimeInterval = 120,
        maxResponseBytes: Int = 64 * 1024 * 1024,
        maxRequestBytes: Int = 160 * 1024 * 1024,
        logger: (@Sendable (String) -> Void)? = nil
    ) {
        self.origin = origin
        self.auth = auth
        self.urlSession = urlSession ?? HttpCarrier.makeSession()
        self.timeout = timeout
        self.maxResponseBytes = maxResponseBytes
        self.maxRequestBytes = maxRequestBytes
        self.logger = logger
    }

    /// Ephemeral session: no cookie jar (the plugin uses bearer auth only), no
    /// disk cache, and no connection reuse across Hosts.
    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 300
        return URLSession(configuration: configuration)
    }

    // MARK: RpcCalling

    public func callJSON(_ method: String, _ args: [String: JSONValue], timeout: TimeInterval?) async throws -> JSONValue {
        guard let url = URL(string: OriginKey.normalized(origin) + HttpCarrier.apiPrefix + method) else {
            throw DshError(code: RpcEnvelopeError.invalidEndpoint, message: "invalid endpoint \(method)")
        }
        let requestId = UUID().uuidString
        let body: Data
        do {
            body = try RpcEnvelope.requestData(rpcId: requestId, method: method, args: args)
        } catch {
            throw DshError(code: RpcEnvelopeError.invalidEndpoint, message: "\(method): could not encode args")
        }
        guard body.count <= maxRequestBytes else {
            throw DshError(
                code: DshError.Code.bodyTooLarge,
                message: "\(method): request body of \(body.count) bytes exceeds \(maxRequestBytes)")
        }
        let effectiveTimeout = timeout ?? self.timeout
        let result = try await performAuthorized(method: method) { token, deviceId in
            var request = URLRequest(url: url, timeoutInterval: effectiveTimeout)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
            return request
        }
        guard result.status == 200 else {
            throw DshError.http(
                status: result.status,
                endpoint: method,
                body: result.text.isEmpty ? nil : result.text)
        }
        return try RpcEnvelope.parseResponse(result.data, rpcId: requestId, method: method)
    }

    // MARK: BinaryUploading

    public func postBinary(
        path: String,
        query: [URLQueryItem],
        body: Data,
        contentType: String,
        timeout: TimeInterval?
    ) async throws -> JSONValue {
        guard body.count <= maxRequestBytes else {
            throw DshError(
                code: DshError.Code.bodyTooLarge,
                message: "\(path): body of \(body.count) bytes exceeds \(maxRequestBytes)")
        }
        var components = URLComponents(string: OriginKey.normalized(origin) + path)
        components?.queryItems = query.isEmpty ? nil : query
        guard let url = components?.url else {
            throw DshError(code: RpcEnvelopeError.invalidEndpoint, message: "invalid upload path \(path)")
        }
        let effectiveTimeout = timeout ?? self.timeout
        let result = try await performAuthorized(method: path) { token, deviceId in
            var request = URLRequest(url: url, timeoutInterval: effectiveTimeout)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
            return request
        }
        guard result.status == 200 else {
            throw DshError.http(
                status: result.status,
                endpoint: path,
                body: result.text.isEmpty ? nil : result.text)
        }
        return try BinaryUploadEnvelope.parse(result.data, endpoint: path)
    }

    // MARK: Internals

    /// Performs one authorized request, renewing the session at most once.
    private func performAuthorized(
        method: String,
        makeRequest: (_ sessionToken: String, _ deviceId: String) -> URLRequest
    ) async throws -> (status: Int, data: Data, text: String) {
        var reauthenticated = false
        while true {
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
            let request = makeRequest(session.sessionToken, deviceId)
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await urlSession.data(for: request)
            } catch {
                throw DshError.transport(error, context: method)
            }
            guard let http = response as? HTTPURLResponse else {
                throw DshError.protocolFailure("\(method): response is not HTTP")
            }
            if http.statusCode == 401, !reauthenticated {
                reauthenticated = true
                logger?("\(method): 401, renewing session once")
                do {
                    _ = try await auth.renewSession()
                } catch {
                    throw DshError.normalize(error)
                }
                continue
            }
            if http.statusCode == 200, data.count > maxResponseBytes {
                throw DshError(
                    code: DshError.Code.bodyTooLarge,
                    message: "\(method): \(data.count) byte response exceeds the \(maxResponseBytes) byte guard")
            }
            // Only an error path ever reads this text (a decoded body is turned into
            // JSON from `data`), so a huge response must not be copied into a String
            // on the main thread just to be discarded.
            let preview = data.count <= 64 * 1024
                ? String(decoding: data, as: UTF8.self)
                : String(decoding: data.prefix(64 * 1024), as: UTF8.self)
            return (http.statusCode, data, preview)
        }
    }
}

/// Endpoint-validation failures owned by the transport layer.
public enum RpcEnvelopeError {
    /// The endpoint string cannot form a URL.
    public static let invalidEndpoint = "protocol/invalid-endpoint"
}

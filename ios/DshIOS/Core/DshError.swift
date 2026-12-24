import Foundation

/// The one error type the client surfaces.
///
/// DSH has two failure planes and the client must not confuse them:
/// * **business failures** are HTTP 200 with `result.ok == false` and carry a
///   Host `code` (`session/not-found`, `gateway/invocation-unavailable`, …);
/// * **carrier failures** use HTTP status codes (401/403/404/429/5xx) or a
///   transport error (`NSURLErrorDomain`).
///
/// Both are folded into this struct so the UI has a single `catch`. The
/// `retryable` flag is set by the mapper, never guessed by a view.
public struct DshError: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    /// Client-side and stable Host codes this client branches on.
    public enum Code {
        // Client-side failures.
        public static let needsPairing = "needs-pairing"
        public static let unauthenticated = "UNAUTHENTICATED"
        /// The session token was refused, but the device token may still mint a
        /// new one. Distinct from ``unauthenticated`` on purpose: a bare 401 is
        /// not proof that the user has to pair again.
        public static let sessionExpired = "auth/session-expired"
        public static let forbidden = "FORBIDDEN"
        public static let endpointUnavailable = "endpoint_unavailable"
        public static let methodNotAllowed = "METHOD_NOT_ALLOWED"
        public static let rateLimited = "RATE_LIMITED"
        public static let notConnected = "carrier/not-connected"
        public static let carrierLost = "carrier/lost"
        public static let readyTimeout = "carrier/ready-timeout"
        public static let connectTimeout = "carrier/connect-timeout"
        public static let closed = "dsh/closed"
        public static let cancelled = "dsh/cancelled"
        public static let invalidJSON = "protocol/invalid-json"
        public static let protocolInvalidResponse = "protocol/invalid-response"
        public static let protocolInvalidFrame = "protocol/invalid-frame"
        public static let rpcIDMismatch = "protocol/rpc-id-mismatch"
        public static let offline = "transport/offline"
        public static let transportTimeout = "transport/timeout"
        public static let transportUnreachable = "transport/unreachable"
        public static let transportFailed = "transport/failed"
        public static let bodyTooLarge = "transport/body-too-large"
        public static let pairingInvalid = "pairing/invalid-link"
        public static let pairingClosed = "PAIRING_CLOSED"
        public static let pairingInvalidCode = "PAIRING_INVALID"
        public static let keychainFailed = "keychain/failed"
        public static let eventStreamStale = "gateway/event-stream-stale"
        public static let serverInternal = "gateway/internal"
        public static let serverUnavailable = "gateway/unavailable"
        public static let badRequest = "gateway/bad-request"
    }

    /// Stable failure code. Server codes pass through verbatim.
    public let code: String
    /// Human-readable detail; shown as-is, never localized by this layer.
    public let message: String
    /// Whether an identical request may succeed later without user action.
    public let retryable: Bool
    /// Host `error.details`, kept for diagnostics and capability probing.
    public let details: [String: JSONValue]

    /// CONTRACT §6 spelling: `DshError(code:retryable:message:)`.
    public init(code: String, retryable: Bool = false, message: String, details: [String: JSONValue] = [:]) {
        self.code = code
        self.retryable = retryable
        self.message = message
        self.details = details
    }

    /// The property-order spelling (`code:message:retryable:`).
    public init(code: String, message: String, retryable: Bool) {
        self.init(code: code, retryable: retryable, message: message)
    }

    public var errorDescription: String? { message }

    public var description: String { "\(code): \(message)" }

    /// A pairing/identity failure that only the user can resolve.
    public var needsPairing: Bool {
        if code == Code.needsPairing { return true }
        switch code {
        // `UNAUTHENTICATED` used to be in this set, which made every 401 — a stale
        // session token, a plugin restart, a proxy answering for the wrong origin —
        // tell the user to pair again. Only the device credential being refused is
        // that, and `DeviceAuthClient.renewSession()` is the one place that can say
        // so (see `DEVICE_*`).
        case Code.pairingClosed, Code.pairingInvalidCode,
             "PEER_IDENTITY_MISMATCH", "IDENTITY_MISMATCH", "PAIRING_EXPIRED",
             "DEVICE_UNKNOWN", "DEVICE_REVOKED", "DEVICE_EXPIRED":
            return true
        default:
            return false
        }
    }

    /// Whether this failure means the endpoint does not exist on this Host.
    ///
    /// Capability probing is explicit in DSH: an absent endpoint answers 404,
    /// `gateway/invocation-unavailable` with `details.endpoint`, or (through a
    /// remote carrier) `METHOD_NOT_ALLOWED` with `details.remote == true`.
    public func isEndpointAbsent(_ endpoint: String) -> Bool {
        if code == Code.endpointUnavailable {
            if let reported = details["endpoint"]?.stringValue { return reported == endpoint }
            return true
        }
        if code == Code.methodNotAllowed, details["remote"]?.boolValue == true {
            if let reported = details["endpoint"]?.stringValue { return reported == endpoint }
            return true
        }
        if code == "gateway/invocation-unavailable" {
            return details["endpoint"]?.stringValue == endpoint || details["endpoint"] == nil
        }
        return false
    }
}

// MARK: - Mapping

public extension DshError {
    /// The client-side opaque failure for a lost connection.
    static func notConnected(_ message: String = "not connected to the Host") -> DshError {
        DshError(code: Code.notConnected, retryable: true, message: message)
    }

    /// A ready-generation loss (socket dropped, `$events` ended, ready late).
    static func carrierLost(_ message: String) -> DshError {
        DshError(code: Code.carrierLost, retryable: true, message: message)
    }

    /// `$events` did not open its `ready` item within the deadline.
    static func readyTimedOut(_ seconds: TimeInterval) -> DshError {
        DshError(
            code: Code.readyTimeout,
            retryable: true,
            message: "Host did not send $events ready within \(Int(seconds)) s")
    }

    /// `connect()` was still waiting when its own deadline expired.
    static func connectTimedOut(_ seconds: TimeInterval) -> DshError {
        DshError(
            code: Code.connectTimeout,
            retryable: true,
            message: "no ready Host generation within \(Int(seconds)) s")
    }

    /// The session closed itself.
    static func closed(_ message: String = "session closed") -> DshError {
        DshError(code: Code.closed, message: message)
    }

    /// The caller cancelled the operation.
    static func cancelled(_ message: String = "cancelled") -> DshError {
        DshError(code: Code.cancelled, message: message)
    }

    /// The endpoint is not composed by this Host (capability absent).
    static func endpointUnavailable(_ endpoint: String, status: Int? = nil) -> DshError {
        var details: [String: JSONValue] = ["endpoint": .string(endpoint)]
        if let status { details["status"] = .number(Double(status)) }
        return DshError(
            code: Code.endpointUnavailable,
            retryable: false,
            message: "Host does not provide \(endpoint)",
            details: details)
    }

    /// The Host answered with a malformed body: not JSON, wrong envelope, or
    /// a `result` this client cannot read. Never retryable — the Host is fine,
    /// the response is not.
    static func protocolFailure(_ message: String, details: [String: JSONValue] = [:]) -> DshError {
        DshError(code: Code.protocolInvalidResponse, retryable: false, message: message, details: details)
    }

    /// The Host refused this device's identity; the user must pair again.
    static func needsPairing(code: String = Code.needsPairing, message: String) -> DshError {
        DshError(code: code, retryable: false, message: message)
    }

    /// A business failure from `result = {ok:false, error:{code,message,details}}`.
    static func remote(code: String, message: String, details: [String: JSONValue] = [:], endpoint: String? = nil) -> DshError {
        if code == "gateway/invocation-unavailable", let endpoint {
            return .endpointUnavailable(endpoint)
        }
        var merged = details
        if let endpoint { merged["endpoint"] = .string(endpoint) }
        return DshError(code: code, retryable: isRetryableHostCode(code), message: message, details: merged)
    }

    /// An HTTP carrier refusal (`status` outside 200).
    static func http(status: Int, endpoint: String, body: String?) -> DshError {
        let detail = body.flatMap { $0.isEmpty ? nil : $0 }
        switch status {
        case 400:
            return DshError(code: Code.badRequest, message: detail ?? "bad request (\(endpoint))")
        case 401:
            // Retryable on purpose: the session token expired, and the carrier
            // renews it once and retries. Only a 401 *from* `/ios/auth/renew`
            // means the device credential itself is gone, and that is upgraded
            // where the renew happens (`DeviceAuthClient.performRenew`).
            return DshError(
                code: Code.sessionExpired,
                retryable: true,
                message: detail ?? "unauthorized (\(endpoint))")
        case 403:
            // The plugin answers PAIRING_CLOSED / PAIRING_INVALID / identity
            // refusals here; all of them need a new pairing, not a retry.
            if let detail, detail.contains("PAIRING_INVALID") {
                return .needsPairing(code: Code.pairingInvalidCode, message: detail)
            }
            if let detail, detail.contains("PAIRING_CLOSED") {
                return .needsPairing(code: Code.pairingClosed, message: detail)
            }
            if let detail, detail.contains("IDENTITY") || detail.contains("PEER_") {
                return .needsPairing(code: "PEER_IDENTITY_MISMATCH", message: detail)
            }
            // A plain 403 is a refusal this client cannot resolve by pairing (the
            // plugin uses 403 for `UPGRADE_NOT_ALLOWED`); a renewed session or a
            // reconnect may still work, so it stays retryable and does *not* send
            // the user to the pairing flow.
            return DshError(
                code: "auth/forbidden",
                retryable: true,
                message: detail ?? "forbidden (\(endpoint))")
        case 404:
            // A 404 is how the Host says "no method exports this endpoint" (its own
            // body carries `gateway/invocation-unavailable`). The contract pins this
            // to an absent capability; the one case it cannot express is a reverse
            // proxy answering 404 for a wrong path, which is recorded as still open
            // in ROADMAP Phase 13 rather than guessed at here.
            return .endpointUnavailable(endpoint, status: status)
        case 405:
            return DshError(
                code: Code.methodNotAllowed,
                message: detail ?? "method not allowed (\(endpoint))",
                details: ["endpoint": .string(endpoint), "remote": .bool(true)])
        case 408:
            return DshError(code: Code.transportTimeout, retryable: true, message: detail ?? "request timeout")
        case 413:
            return DshError(code: Code.bodyTooLarge, message: detail ?? "request body too large")
        case 415:
            return DshError(code: "UNSUPPORTED_CONTENT_TYPE", message: detail ?? "unsupported content type")
        case 429:
            return DshError(code: Code.rateLimited, retryable: true, message: detail ?? "rate limited")
        case 500...599:
            return DshError(
                code: Code.serverUnavailable,
                retryable: true,
                message: detail ?? "Host error \(status) (\(endpoint))")
        default:
            return DshError(
                code: "HTTP_\(status)",
                message: detail ?? "HTTP \(status) (\(endpoint))")
        }
    }

    /// A `URLSession`/`URLSessionWebSocketTask` failure.
    static func transport(_ error: Error, context: String) -> DshError {
        if let already = error as? DshError { return already }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorCancelled:
                return .cancelled(context)
            case NSURLErrorTimedOut:
                return DshError(
                    code: Code.transportTimeout,
                    retryable: true,
                    message: "\(context): timed out")
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                 NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
                return DshError(
                    code: Code.offline,
                    retryable: true,
                    message: "\(context): \(nsError.localizedDescription)")
            default:
                return DshError(
                    code: Code.transportUnreachable,
                    retryable: true,
                    message: "\(context): \(nsError.localizedDescription)")
            }
        }
        return DshError(
            code: Code.transportFailed,
            retryable: true,
            message: "\(context): \(nsError.localizedDescription)")
    }

    /// Whether a Host business code is worth an automatic retry.
    ///
    /// Deliberately small: DSH business failures are deterministic, only
    /// explicit throttling/unavailability codes can succeed unchanged later.
    static func isRetryableHostCode(_ code: String) -> Bool {
        switch code {
        case Code.rateLimited, Code.serverUnavailable, Code.serverInternal,
             "gateway/timeout", "DEADLINE_EXCEEDED", "UNAVAILABLE", "EAI_AGAIN":
            return true
        default:
            return false
        }
    }

    /// Folds any thrown value into a `DshError`.
    static func normalize(_ error: Error) -> DshError {
        if let dsh = error as? DshError { return dsh }
        if error is CancellationError { return .cancelled() }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return .transport(error, context: "transport")
        }
        return DshError(code: "dsh/unexpected", message: nsError.localizedDescription)
    }
}

// MARK: - HTTP helper

public extension DshError {
    /// A body the plugin/DSH sends for auth failures is a JSON object
    /// `{"error":"CODE","message":"…"}`. Extracts a stable code when present.
    static func code(fromBody body: String?) -> String? {
        guard let body, let data = body.data(using: .utf8) else { return nil }
        guard let value = try? JSONValue.decode(from: data) else { return nil }
        if let error = value["error"] {
            if let text = error.stringValue { return text }
            if let text = error["code"]?.stringValue { return text }
        }
        return value["code"]?.stringValue
    }
}

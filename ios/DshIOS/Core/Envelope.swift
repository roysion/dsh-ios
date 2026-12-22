import Foundation

/// The unary call envelope of `POST /api/<namespace>/<method>`.
///
/// Wire facts this file owns (CONTRACT §4, verified against the Host's
/// `ClientRequest`/`ServerResponse` in `@deepseek-ai/dsh-client-connection`):
///
/// ```json
/// -> {"type":"client-request","rpcId":"<uuid>","method":"session/list",
///     "payload":{"args":{"_request":{}}}}
/// <- {"type":"server-response","rpcId":"<uuid>",
///     "result":{"ok":true,"value":{...}}}
/// <- {"type":"server-response","rpcId":"<uuid>",
///     "result":{"ok":false,"error":{"code":"…","message":"…","details":{}}}}
/// ```
///
/// Business and gateway failures are **HTTP 200** with `ok:false`; only carrier
/// refusals use HTTP status codes. A 200 whose body is not the envelope (an
/// HTML error page from a proxy, an empty body) is a protocol error: the
/// Host is reachable but this client cannot trust the answer.
public enum RpcEnvelope {
    /// Builds the `client-request` body for one call.
    public static func requestData(rpcId: String, method: String, args: [String: JSONValue]) throws -> Data {
        try request(rpcId: rpcId, method: method, args: args).encodedData()
    }

    /// Builds the `client-request` value for one call.
    public static func request(rpcId: String, method: String, args: [String: JSONValue]) -> JSONValue {
        .object([
            "type": .string("client-request"),
            "rpcId": .string(rpcId),
            "method": .string(method),
            "payload": .object(["args": .object(args)]),
        ])
    }

    /// Decodes one response body into its success value or throws `DshError`.
    ///
    /// - Parameters:
    ///   - data: the raw HTTP body. An empty body is a protocol error.
    ///   - rpcId: the correlation id sent with the request.
    ///   - method: the endpoint, used for diagnostics and capability mapping.
    public static func parseResponse(_ data: Data, rpcId: String, method: String) throws -> JSONValue {
        switch parseOutcome(data, rpcId: rpcId, method: method) {
        case .value(let value):
            return value
        case .failure(let error):
            throw error
        }
    }

    /// Like ``parseResponse`` but returns a Host refusal instead of throwing it.
    ///
    /// Capability probes use this so an absent optional endpoint stays an
    /// ordinary answer instead of a control-flow interruption.
    public static func parseOutcome(_ data: Data, rpcId: String, method: String) -> RpcOutcome {
        guard !data.isEmpty else {
            return .failure(.protocolFailure("\(method): empty response body"))
        }
        let decoded: JSONValue
        do {
            decoded = try JSONValue.decode(from: data)
        } catch {
            let prefix = String(decoding: data.prefix(48), as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ")
            return .failure(.protocolFailure(
                "\(method): HTTP 200 body is not JSON (starts with \"\(prefix)\")"))
        }
        guard let object = decoded.objectValue else {
            return .failure(.protocolFailure("\(method): response is not a JSON object"))
        }

        // `type` and `rpcId` are present on every DSH response; tolerate their
        // absence (an older proxy may strip them) but never a wrong value.
        if let type = object["type"]?.stringValue, type != "server-response" {
            return .failure(.protocolFailure("\(method): unexpected envelope type \"\(type)\""))
        }
        if let echoed = object["rpcId"]?.stringValue, echoed != rpcId {
            return .failure(.protocolFailure(
                "\(method): response rpcId \"\(echoed)\" does not match request \"\(rpcId)\""))
        }
        guard let result = object["result"], let resultObject = result.objectValue else {
            return .failure(.protocolFailure("\(method): response has no result object"))
        }
        guard let ok = resultObject["ok"]?.boolValue else {
            return .failure(.protocolFailure("\(method): result.ok is missing or not a boolean"))
        }
        if ok {
            // `value` is absent for void results (`{"ok":true}`).
            return .value(resultObject["value"] ?? .null)
        }
        guard let errorValue = resultObject["error"] else {
            return .failure(.protocolFailure("\(method): result.ok is false without an error object"))
        }
        let error = parseError(errorValue, endpoint: method)
        return .failure(error)
    }

    /// Maps `result.error` to a `DshError`.
    public static func parseError(_ value: JSONValue, endpoint: String) -> DshError {
        guard let object = value.objectValue else {
            return .protocolFailure("\(endpoint): result.error is not an object")
        }
        let code = object["code"]?.stringValue
            ?? object["error"]?.stringValue
            ?? DshError.Code.serverInternal
        let message = object["message"]?.stringValue
            ?? object["error"]?.stringValue
            ?? "\(endpoint) failed"
        var details: [String: JSONValue] = [:]
        if let raw = object["details"]?.objectValue {
            details = raw
        } else if let raw = object["details"] {
            // Some failures carry a string/number detail; keep it verbatim.
            details["detail"] = raw
        }
        return .remote(code: code, message: message, details: details, endpoint: endpoint)
    }

    /// Whether a body could be a valid success envelope. Used by tests and by
    /// the binary-upload route, which answers the same shape.
    public static func looksLikeEnvelope(_ data: Data) -> Bool {
        guard let value = try? JSONValue.decode(from: data),
              let object = value.objectValue else { return false }
        return object["result"]?.objectValue != nil
    }
}

/// A Host refusal that must stay inspectable instead of thrown.
public enum RpcOutcome: Equatable, Sendable {
    case value(JSONValue)
    case failure(DshError)

    public var successValue: JSONValue? {
        if case .value(let value) = self { return value }
        return nil
    }

    public var failureError: DshError? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

/// A successful result this client ignores (void calls such as `session/cancel`).
///
/// An empty `init(from:)` accepts any JSON document, including `null`.
public struct EmptyResult: Decodable, Sendable {
    public init() {}
    public init(from decoder: Decoder) throws {}
}

/// The binary-upload route answer (`POST /api/session/uploadFileBinary`).
///
/// It is not an envelope: the Host answers `{"ok":true,"value":{…}}` or
/// `{"ok":false,"error":{…}}` directly, so it gets its own reader.
public enum BinaryUploadEnvelope {
    /// Decodes the receipt value or throws.
    public static func parse(_ data: Data, endpoint: String) throws -> JSONValue {
        guard !data.isEmpty else {
            throw DshError.protocolFailure("\(endpoint): empty response body")
        }
        let value: JSONValue
        do {
            value = try JSONValue.decode(from: data)
        } catch {
            throw DshError.protocolFailure("\(endpoint): response is not JSON")
        }
        guard let object = value.objectValue else {
            throw DshError.protocolFailure("\(endpoint): response is not a JSON object")
        }
        if object["ok"]?.boolValue == true {
            return object["value"] ?? .null
        }
        if let error = object["error"] {
            throw RpcEnvelope.parseError(error, endpoint: endpoint)
        }
        throw DshError.protocolFailure("\(endpoint): response carries neither ok nor error")
    }
}

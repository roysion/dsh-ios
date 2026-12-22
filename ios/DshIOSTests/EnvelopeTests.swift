import XCTest

@testable import DshIOS

/// CONTRACT §4 envelope facts: request shape, success/void/error results,
/// rpcId correlation and the explicit capability mapping.
final class EnvelopeTests: XCTestCase {
    func testRequestEnvelopeShape() {
        let value = RpcEnvelope.request(
            rpcId: "r1",
            method: "session/list",
            args: ["_request": .object([:])])

        XCTAssertEqual(value.string("type"), "client-request")
        XCTAssertEqual(value.string("rpcId"), "r1")
        XCTAssertEqual(value.string("method"), "session/list")
        XCTAssertEqual(value["payload"]?["args"]?["_request"]?.objectValue?.count, 0)
    }

    func testRequestDataIsJSON() throws {
        let data = try RpcEnvelope.requestData(
            rpcId: "r2",
            method: "session/cancel",
            args: ["request": ["sessionId": "s1"]])
        let decoded = try JSONValue.decode(from: data)
        XCTAssertEqual(decoded.string("rpcId"), "r2")
        XCTAssertEqual(decoded["payload"]?["args"]?["request"]?["sessionId"]?.stringValue, "s1")
    }

    func testSuccessResponse() throws {
        let body = Data(#"{"type":"server-response","rpcId":"r1","result":{"ok":true,"value":{"items":[]}}}"#.utf8)
        let value = try RpcEnvelope.parseResponse(body, rpcId: "r1", method: "session/list")
        XCTAssertEqual(value["items"]?.arrayValue?.count, 0)
    }

    func testVoidResponseIsNull() throws {
        let body = Data(#"{"type":"server-response","rpcId":"r1","result":{"ok":true}}"#.utf8)
        let value = try RpcEnvelope.parseResponse(body, rpcId: "r1", method: "session/cancel")
        XCTAssertTrue(value.isNull)
    }

    func testBusinessFailureCarriesCode() {
        let body = Data(#"""
        {"type":"server-response","rpcId":"r1","result":{"ok":false,
         "error":{"code":"session/not-found","message":"no such session"}}}
        """#.utf8)
        XCTAssertThrowsError(try RpcEnvelope.parseResponse(body, rpcId: "r1", method: "session/follow")) { error in
            let failure = error as? DshError
            XCTAssertEqual(failure?.code, "session/not-found")
            XCTAssertEqual(failure?.message, "no such session")
        }
    }

    func testRpcIdMismatchIsAProtocolFailure() {
        let body = Data(#"{"type":"server-response","rpcId":"other","result":{"ok":true,"value":1}}"#.utf8)
        XCTAssertThrowsError(try RpcEnvelope.parseResponse(body, rpcId: "r1", method: "session/list")) { error in
            XCTAssertEqual((error as? DshError)?.code, DshError.Code.protocolInvalidResponse)
        }
    }

    func testNonJSONBodyIsAProtocolFailure() {
        let body = Data("<html>proxy error</html>".utf8)
        XCTAssertThrowsError(try RpcEnvelope.parseResponse(body, rpcId: "r1", method: "session/list")) { error in
            XCTAssertEqual((error as? DshError)?.code, DshError.Code.protocolInvalidResponse)
        }
    }

    func testEmptyBodyIsAProtocolFailure() {
        XCTAssertThrowsError(try RpcEnvelope.parseResponse(Data(), rpcId: "r1", method: "session/list"))
    }

    func testCapabilityRefusalsAreExplicit() {
        let missing = DshError.http(status: 404, endpoint: "session/fork", body: nil)
        XCTAssertEqual(missing.code, DshError.Code.endpointUnavailable)
        XCTAssertTrue(missing.isEndpointAbsent("session/fork"))

        let methodNotAllowed = DshError.http(status: 405, endpoint: "session/fork", body: nil)
        XCTAssertEqual(methodNotAllowed.code, DshError.Code.methodNotAllowed)
        XCTAssertTrue(methodNotAllowed.isEndpointAbsent("session/fork"))

        let remote = DshError(
            code: DshError.Code.methodNotAllowed,
            message: "not available through this carrier",
            details: ["remote": .bool(true)])
        XCTAssertTrue(remote.isEndpointAbsent("session/fork"))

        let unavailable = DshError(
            code: "gateway/invocation-unavailable",
            message: "endpoint not composed",
            details: ["endpoint": .string("session/fork")])
        XCTAssertTrue(unavailable.isEndpointAbsent("session/fork"))
        XCTAssertFalse(unavailable.isEndpointAbsent("session/list"))
    }

    func testBinaryUploadEnvelope() throws {
        let ok = Data(#"{"ok":true,"value":{"receiptId":"r-1","file":{"name":"a.txt","size":3}}}"#.utf8)
        let value = try BinaryUploadEnvelope.parse(ok, endpoint: "session/uploadFileBinary")
        XCTAssertEqual(value.string("receiptId"), "r-1")
        XCTAssertEqual(value["file"]?["size"]?.intValue, 3)

        let failed = Data(#"{"ok":false,"error":{"code":"gateway/bad-request","message":"bad"}}"#.utf8)
        XCTAssertThrowsError(try BinaryUploadEnvelope.parse(failed, endpoint: "session/uploadFileBinary")) { error in
            XCTAssertEqual((error as? DshError)?.code, "gateway/bad-request")
        }
    }

    func testJSONValueIntegralRoundTrip() throws {
        let value: JSONValue = .object(["seq": .number(7), "ok": .bool(true), "name": .string("x")])
        let text = try value.encodedString()
        XCTAssertTrue(text.contains("\"seq\":7"))
        let decoded = try JSONValue.decode(from: text)
        XCTAssertEqual(decoded.int("seq"), 7)
        XCTAssertEqual(decoded.string("name"), "x")
        XCTAssertEqual(decoded.bool("ok"), true)
    }
}

import XCTest

@testable import DshIOS

/// CONTRACT §5.1 mux frame facts: the uplink `open` target is `endpoint` (the
/// Host parser rejects `method`), downlink `item` accepts `value` or the
/// contract's `item` spelling, and `error`/`end` terminate a logical stream.
final class MuxFrameTests: XCTestCase {
    func testOpenFrameUsesEndpointAndPayloadArgs() throws {
        let frame = MuxClientFrame.open(
            streamId: "s1",
            endpoint: "session/follow",
            args: ["request": ["address": "session-1"]])

        let json = frame.jsonValue
        XCTAssertEqual(json.string("type"), "open")
        XCTAssertEqual(json.string("streamId"), "s1")
        XCTAssertEqual(json.string("endpoint"), "session/follow")
        XCTAssertNil(json["method"], "the Host parser only accepts `endpoint`")
        XCTAssertEqual(json["payload"]?["args"]?["request"]?["address"]?.stringValue, "session-1")

        let text = try frame.encodedString()
        // Foundation's JSONEncoder escapes `/` as `\/`, which is still the same
        // JSON string, so compare the decoded value rather than the raw bytes.
        let roundTripped = try JSONValue.decode(from: text)
        XCTAssertEqual(roundTripped.string("endpoint"), "session/follow")
        XCTAssertFalse(text.contains("\"method\""))
    }

    func testItemEndAndCancelFrames() throws {
        XCTAssertEqual(
            MuxClientFrame.item(streamId: "s1", value: .object(["a": 1])).jsonValue,
            .object(["type": .string("item"), "streamId": .string("s1"), "value": .object(["a": 1])]))
        XCTAssertEqual(
            MuxClientFrame.item(streamId: "s1", value: nil).jsonValue,
            .object(["type": .string("item"), "streamId": .string("s1")]))
        XCTAssertEqual(
            MuxClientFrame.end(streamId: "s1").jsonValue,
            .object(["type": .string("end"), "streamId": .string("s1")]))
        XCTAssertEqual(
            MuxClientFrame.cancel(streamId: "s1").jsonValue,
            .object(["type": .string("cancel"), "streamId": .string("s1")]))
    }

    func testServerItemAcceptsBothSpellings() {
        XCTAssertEqual(
            MuxServerFrame(json: .object(["type": "item", "streamId": "s1", "value": ["a": 1]])),
            .item(streamId: "s1", value: .object(["a": 1])))
        XCTAssertEqual(
            MuxServerFrame(json: .object(["type": "item", "streamId": "s1", "item": "x"])),
            .item(streamId: "s1", value: .string("x")))
        XCTAssertEqual(
            MuxServerFrame(json: .object(["type": "item", "streamId": "s1"])),
            .item(streamId: "s1", value: nil))
    }

    func testServerEndAndErrorFrames() {
        XCTAssertEqual(
            MuxServerFrame(json: .object(["type": "end", "streamId": "s1"])),
            .end(streamId: "s1"))

        let failure = MuxServerFrame(json: .object([
            "type": "error",
            "streamId": "s1",
            "error": .object(["code": .string("gateway/internal"), "message": .string("boom")]),
        ]))
        guard case .error(let streamId, let error)? = failure else {
            XCTFail("expected an error frame")
            return
        }
        XCTAssertEqual(streamId, "s1")
        XCTAssertEqual(error.code, "gateway/internal")
        XCTAssertEqual(error.message, "boom")
        XCTAssertEqual(error.asDshError().code, "gateway/internal")
    }

    func testUnknownOrIncompleteFramesAreRejected() {
        XCTAssertNil(MuxServerFrame(json: .object(["type": "open", "streamId": "s1"])))
        XCTAssertNil(MuxServerFrame(json: .object(["type": "item"])))
        XCTAssertNil(MuxServerFrame(json: .object(["type": "item", "streamId": ""])))
        XCTAssertNil(MuxServerFrame(json: .object(["type": "error", "streamId": "s1"])))
        XCTAssertNil(MuxServerFrame(json: .string("nope")))
    }

    func testWebsocketURLDerivation() {
        XCTAssertEqual(
            MuxSocket.websocketURL(origin: URL(string: "http://192.168.1.5:3445")!)?.absoluteString,
            "ws://192.168.1.5:3445/api/remote.mux")
        XCTAssertEqual(
            MuxSocket.websocketURL(origin: URL(string: "https://dsh.example.com")!)?.absoluteString,
            "wss://dsh.example.com/api/remote.mux")
        XCTAssertNil(MuxSocket.websocketURL(origin: URL(string: "file:///tmp")!))
    }
}

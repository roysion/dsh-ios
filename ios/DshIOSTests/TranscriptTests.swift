import XCTest

@testable import DshIOS

/// Transcript assembly: `session/follow` snapshots merge by `seq` idempotently,
/// assistant-stream deltas accumulate into one draft, and pending
/// approvals/questions dedupe by `eventId` and leave on `cancel`.
@MainActor
final class TranscriptTests: XCTestCase {
    private func makeModel() -> HostChatModel {
        let host = HostRef(kind: .manual, id: "http://127.0.0.1:3445", name: "Test")
        let session = HostSession(host: host, credential: nil)
        return HostChatModel(host: host, sessionId: "session-1", session: session)
    }

    // MARK: Frame builders

    private func durableEvent(seq: Int, type: String, data: JSONValue) -> JSONValue {
        .object([
            "seq": .number(Double(seq)),
            "time": .number(1_700_000_000_000),
            "type": .string(type),
            "data": data,
        ])
    }

    private func eventFrame(_ event: JSONValue) -> JSONValue {
        .object(["type": .string("event"), "event": event])
    }

    private func snapshot(cursor: Int, events: [JSONValue]) -> JSONValue {
        .object([
            "type": .string("snapshot"),
            "cursor": .number(Double(cursor)),
            "records": .array(events.map { .object(["event": $0]) }),
            "projections": .object(["title": .string("Test session")]),
            "assistantStream": .object(["revision": .number(2)]),
        ])
    }

    private func userMessage(seq: Int, text: String) -> JSONValue {
        durableEvent(seq: seq, type: "user/message", data: .object([
            "role": .string("user"),
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
        ]))
    }

    private func assistantMessage(seq: Int, text: String) -> JSONValue {
        durableEvent(seq: seq, type: "assistant/message", data: .object([
            "message": .object([
                "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
                "source": .object(["kind": .string("model")]),
            ]),
        ]))
    }

    private func streamFrame(_ frame: JSONValue) -> JSONValue {
        .object(["type": .string("assistant-stream"), "frame": frame])
    }

    private func chunkFrame(attemptId: String, revision: Int, index: Int, chunk: JSONValue) -> JSONValue {
        streamFrame(.object([
            "type": .string("chunk"),
            "attemptId": .string(attemptId),
            "revision": .number(Double(revision)),
            "index": .number(Double(index)),
            "time": .number(1_700_000_000_000),
            "chunk": chunk,
        ]))
    }

    private func textDelta(_ text: String) -> JSONValue {
        .object([
            "type": .string("text-delta"),
            "index": .number(0),
            "text": .string(text),
        ])
    }

    // MARK: Tests

    func testSnapshotMergesByIdempotently() {
        let model = makeModel()
        let frame = snapshot(cursor: 2, events: [
            userMessage(seq: 1, text: "hi"),
            assistantMessage(seq: 2, text: "hello"),
        ])

        model.apply(followFrame: frame)
        XCTAssertEqual(model.items.count, 2)
        XCTAssertEqual(model.items.first?.role, .user)
        XCTAssertEqual(model.items.first?.text, "hi")
        XCTAssertEqual(model.items.first?.id, "u1")
        XCTAssertEqual(model.items.last?.role, .assistant)
        XCTAssertEqual(model.items.last?.text, "hello")
        XCTAssertEqual(model.items.last?.id, "a2")
        XCTAssertEqual(model.title, "Test session")

        // Replaying the same snapshot (a resync) must not duplicate rows.
        model.apply(followFrame: frame)
        XCTAssertEqual(model.items.count, 2)

        // The same durable event twice is one row.
        let toolCall = durableEvent(seq: 3, type: "tool/call", data: .object([
            "callId": .string("call-1"),
            "name": .string("bash"),
            "arguments": .string("{\"command\":\"ls\"}"),
        ]))
        model.apply(followFrame: eventFrame(toolCall))
        model.apply(followFrame: eventFrame(toolCall))
        XCTAssertEqual(model.items.count, 3)
        XCTAssertEqual(model.items.last?.role, .tool)
        XCTAssertEqual(model.items.last?.toolName, "bash")
        XCTAssertEqual(model.items.last?.toolStatus, .running)
    }

    func testResyncSnapshotKeepsOlderHistory() {
        let model = makeModel()
        model.apply(followFrame: snapshot(cursor: 2, events: [
            userMessage(seq: 1, text: "first"),
            assistantMessage(seq: 2, text: "second"),
        ]))
        XCTAssertEqual(model.items.count, 2)

        // A resync window that only carries seq 2 must not drop seq 1.
        model.apply(followFrame: snapshot(cursor: 2, events: [assistantMessage(seq: 2, text: "second")]))
        XCTAssertEqual(model.items.count, 2)
        XCTAssertEqual(model.items.first?.text, "first")
    }

    func testToolResultUpdatesTheToolRow() {
        let model = makeModel()
        model.apply(followFrame: snapshot(cursor: 2, events: [
            durableEvent(seq: 1, type: "tool/call", data: .object([
                "callId": .string("call-1"),
                "name": .string("bash"),
                "arguments": .string("{}"),
            ])),
            durableEvent(seq: 2, type: "tool/result", data: .object([
                "message": .object([
                    "toolCallId": .string("call-1"),
                    "content": .array([.object(["type": .string("text"), "text": .string("done")])]),
                ]),
            ])),
        ]))
        XCTAssertEqual(model.items.count, 1)
        XCTAssertEqual(model.items.first?.role, .tool)
        XCTAssertEqual(model.items.first?.toolStatus, .succeeded)
        XCTAssertEqual(model.items.first?.toolResult, "done")
        XCTAssertFalse(model.items.first?.streaming ?? true)
    }

    func testAssistantStreamAccumulatesThenTheDurableMessageReplacesTheDraft() {
        let model = makeModel()
        model.apply(followFrame: snapshot(cursor: 0, events: []))
        XCTAssertTrue(model.items.isEmpty)

        model.apply(followFrame: streamFrame(.object([
            "type": .string("start"),
            "attemptId": .string("attempt-1"),
            "revision": .number(3),
            "turn": .number(1),
            "step": .number(1),
            "startedAfterSeq": .number(0),
        ])))
        model.apply(followFrame: chunkFrame(attemptId: "attempt-1", revision: 4, index: 0, chunk: textDelta("Hel")))
        model.apply(followFrame: chunkFrame(attemptId: "attempt-1", revision: 5, index: 1, chunk: textDelta("lo")))

        XCTAssertTrue(model.isStreaming)
        XCTAssertEqual(model.streamingText, "Hello")
        // The live attempt is *not* a transcript row any more: it has its own
        // observable so a streamed chunk cannot invalidate the whole screen.
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.stream.text, "Hello")
        XCTAssertTrue(model.stream.active)
        XCTAssertTrue(model.stream.streaming)
        XCTAssertEqual(model.stream.attemptId, "attempt-1")

        // The durable message commits the same text; the draft row goes away.
        // The turn itself is still open — only `turn/end` closes it — so
        // `isStreaming` deliberately stays true here.
        model.apply(followFrame: eventFrame(assistantMessage(seq: 1, text: "Hello")))
        XCTAssertTrue(model.isStreaming, "a durable message does not end the turn")
        XCTAssertEqual(model.items.count, 1)
        XCTAssertEqual(model.items.first?.id, "a1")
        XCTAssertEqual(model.items.first?.text, "Hello")
        XCTAssertFalse(model.items.first?.streaming ?? true)
        XCTAssertFalse(model.stream.active)
        XCTAssertEqual(model.stream.text, "")
    }

    func testPendingApprovalsAndQuestionsDedupeByEventId() {
        let model = makeModel()
        let approval = ApprovalRequest(eventId: "e1", sessionId: "session-1", toolName: "bash")
        model.apply(.approval(approval))
        model.apply(.approval(approval))
        XCTAssertEqual(model.pendingApprovals.count, 1)
        XCTAssertEqual(model.pendingApprovals.first?.eventId, "e1")

        let question = QuestionRequest(eventId: "q1", sessionId: "session-1", questions: [])
        model.apply(.question(question))
        model.apply(.question(question))
        XCTAssertEqual(model.pendingQuestions.count, 1)

        // Another client answered: both cards must disappear.
        model.apply(.cancelled(eventId: "e1"))
        XCTAssertTrue(model.pendingApprovals.isEmpty)
        XCTAssertEqual(model.pendingQuestions.count, 1)

        model.apply(.cancelled(eventId: "q1"))
        XCTAssertTrue(model.pendingQuestions.isEmpty)
    }

    func testApprovalsForAnotherSessionAreIgnored() {
        let model = makeModel()
        model.apply(.approval(ApprovalRequest(eventId: "e1", sessionId: "other-session", toolName: "bash")))
        XCTAssertTrue(model.pendingApprovals.isEmpty)
    }
}

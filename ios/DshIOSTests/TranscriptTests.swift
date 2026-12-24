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

    private func durableEvent(
        seq: Int,
        type: String,
        data: JSONValue,
        surfaceOp: JSONValue? = nil
    ) -> JSONValue {
        var object: [String: JSONValue] = [
            "seq": .number(Double(seq)),
            "time": .number(1_700_000_000_000),
            "type": .string(type),
            "data": data,
        ]
        if let surfaceOp { object["surfaceOp"] = surfaceOp }
        return .object(object)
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

    // MARK: One row per run of tool calls

    private func toolPair(seq: Int, callId: String, turn: Int? = nil, step: Int? = nil) -> [JSONValue] {
        var call: [String: JSONValue] = [
            "callId": .string(callId),
            "name": .string("bash"),
            "arguments": .string(#"{"command":"ls"}"#),
        ]
        if let turn { call["turn"] = .number(Double(turn)) }
        if let step { call["step"] = .number(Double(step)) }
        return [
            durableEvent(seq: seq, type: "tool/call", data: .object(call)),
            durableEvent(seq: seq + 1, type: "tool/result", data: .object([
                "message": .object([
                    "toolCallId": .string(callId),
                    "content": .array([.object(["type": .string("text"), "text": .string("ok")])]),
                ]),
            ])),
        ]
    }

    /// One model step's settled message, the way DSH's loop emits it: a text block
    /// (often empty when the step only calls tools) plus its turn/step.
    private func assistantStep(seq: Int, turn: Int, step: Int, text: String) -> JSONValue {
        durableEvent(seq: seq, type: "assistant/message", data: .object([
            "turn": .number(Double(turn)),
            "step": .number(Double(step)),
            "message": .object([
                "content": .array(text.isEmpty ? [] : [.object(["type": .string("text"), "text": .string(text)])]),
            ]),
        ]))
    }

    func testToolCallsOfAdjacentStepsInOneTurnFoldIntoOneRow() {
        let model = makeModel()
        var events: [JSONValue] = [userMessage(seq: 1, text: "go")]
        var seq = 2
        for step in 1...3 {
            // DSH runs one model step per tool batch, so a step's (empty) assistant
            // message lands between two tool calls. Dropping those is what keeps the
            // tool rows adjacent — and adjacent is what folds.
            events.append(assistantStep(seq: seq, turn: 1, step: step, text: ""))
            events += toolPair(seq: seq + 1, callId: "c\(step)", turn: 1, step: step)
            seq += 3
        }
        model.apply(followFrame: snapshot(cursor: seq, events: events))

        XCTAssertEqual(model.items.filter { $0.role == .tool }.count, 3)
        XCTAssertEqual(model.rows.count, 2, "one user row plus one folded run")
        guard case .process(let group)? = model.rows.last else {
            return XCTFail("three bash calls in one turn must fold into one row")
        }
        XCTAssertEqual(group.count, 3)
        XCTAssertEqual(group.map(\.step), [1, 2, 3])
    }

    func testToolCallsOfDifferentTurnsDoNotFoldTogether() {
        let model = makeModel()
        model.apply(followFrame: snapshot(cursor: 8, events:
            [userMessage(seq: 1, text: "one")]
            + toolPair(seq: 2, callId: "a", turn: 1, step: 1)
            + toolPair(seq: 4, callId: "b", turn: 1, step: 2)
            + [userMessage(seq: 6, text: "two")]
            + toolPair(seq: 7, callId: "c", turn: 2, step: 1)
            + toolPair(seq: 9, callId: "d", turn: 2, step: 2)))

        // Two turns, each with a pair of calls: the user message between them breaks
        // the run the same way a visible reply does.
        XCTAssertEqual(model.rows.count, 4)
        if case .process(let first) = model.rows[1] { XCTAssertEqual(first.count, 2) } else {
            XCTFail("turn 1's calls fold together")
        }
        if case .process(let second) = model.rows[3] { XCTAssertEqual(second.count, 2) } else {
            XCTFail("turn 2's calls fold together")
        }
    }

    func testARunOfBashCallsIsOneRow() {
        let model = makeModel()
        var events: [JSONValue] = [userMessage(seq: 1, text: "go")]
        events += toolPair(seq: 2, callId: "c1")
        events += toolPair(seq: 4, callId: "c2")
        events += toolPair(seq: 6, callId: "c3")
        model.apply(followFrame: snapshot(cursor: 6, events: events))

        XCTAssertEqual(model.items.filter { $0.role == .tool }.count, 3)
        XCTAssertEqual(model.rows.count, 2, "one user row plus one folded tool row")
        guard case .process(let group)? = model.rows.last else {
            return XCTFail("a run of tool calls must fold into one row")
        }
        XCTAssertEqual(group.count, 3)
        XCTAssertEqual(group.map(\.toolName), ["bash", "bash", "bash"])
        XCTAssertEqual(group.map(\.toolStatus), [.succeeded, .succeeded, .succeeded])
    }

    /// The field report: the phone showed a wall of bash and nothing else.
    ///
    /// Two things conspired. The Host's opening page is counted in *messages*, and
    /// every model step of a tool batch settles one, so a single heavy turn can fill
    /// a whole page and leave the prompt outside it. And those steps settle with a
    /// blank `"\n\n"` text plus reasoning — rows the fold did not own, so each drew
    /// an invisible bubble and split the run into one fold per step.
    func testAToolHeavyTurnKeepsItsPromptAndFoldsIntoOneRun() {
        let model = makeModel()
        var events: [JSONValue] = [userMessage(seq: 0, text: "查一下")]
        var seq = 1
        for step in 1...30 {
            events.append(durableEvent(seq: seq, type: "assistant/message", data: .object([
                "turn": .number(1),
                "step": .number(Double(step)),
                "message": .object(["content": .array([
                    .object(["type": .string("reasoning"), "text": .string("第 \(step) 步的思考")]),
                    .object(["type": .string("text"), "text": .string("\n\n")]),
                    .object(["type": .string("tool-call"), "id": .string("c\(step)"), "name": .string("bash")]),
                ])]),
            ])))
            events += toolPair(seq: seq + 1, callId: "c\(step)", turn: 1, step: step)
            seq += 3
        }
        model.apply(followFrame: snapshot(cursor: seq, events: events))

        XCTAssertEqual(model.rows.count, 2, "the prompt plus one process run")
        guard case .item(let prompt) = model.rows[0] else {
            return XCTFail("the human prompt must stay a row of its own")
        }
        XCTAssertEqual(prompt.role, .user)
        guard case .process(let run)? = model.rows.last else {
            return XCTFail("a tool-heavy turn is one folded run")
        }
        XCTAssertEqual(run.filter { $0.role == .tool }.count, 30)
        XCTAssertEqual(run.filter { $0.role == .assistant }.count, 30, "reasoning-only steps ride inside the run")
        XCTAssertEqual(Set(run.map { $0.turn ?? -1 }), [1])
    }

    /// The page window is part of the request, not a Host default to live with.
    func testFollowRequestAsksForWholeTurns() {
        let request = HostChatModel.followRequest("abc")
        XCTAssertEqual(request["maxMessages"]?.intValue, 500)
        let window = request["turnWindow"]?.objectValue ?? [:]
        XCTAssertEqual(window["minMessages"]?.intValue, 50)
        XCTAssertEqual(window["minTurns"]?.intValue, 2)
        XCTAssertTrue(
            (window["minMessages"]?.intValue ?? 0) <= (request["maxMessages"]?.intValue ?? 0),
            "the Host rejects a window whose minimum exceeds the page")
        XCTAssertEqual(request["assistantStream"]?.boolValue, true)
        XCTAssertEqual(request["address"], SessionApi.sessionAddress("abc"))
    }

    /// A reconnect opening sends the in-flight attempt as a *compact* stream.
    ///
    /// The Host does not send the original deltas: it sends run-length records
    /// (`reasoning-chunks`/`text-chunks`/`tool-call-chunks`) that only its own
    /// `expandAssistantStream` turns back into deltas. Feeding the records straight
    /// to the draft matched no case, so after a reconnect the reply under way was
    /// invisible until it committed.
    func testAReconnectSnapshotRestoresTheCompactStream() {
        let model = makeModel()
        model.apply(followFrame: snapshot(cursor: 0, events: []))
        model.apply(followFrame: .object([
            "type": .string("snapshot"),
            "cursor": .number(5),
            "records": .array([]),
            "assistantStream": .object([
                "revision": .number(7),
                "activeAttempt": .object([
                    "attemptId": .string("attempt-1"),
                    "startedAfterSeq": .number(5),
                    "turn": .number(1),
                    "step": .number(1),
                    "nextIndex": .number(3),
                    "stream": .array([
                        .object([
                            "type": .string("reasoning-chunks"),
                            "time0": .number(1),
                            "index": .number(0),
                            "dt": .array([]),
                            "texts": .array([.string("先想"), .string("一下")]),
                        ]),
                        .object([
                            "type": .string("text-chunks"),
                            "time0": .number(2),
                            "index": .number(1),
                            "dt": .array([]),
                            "texts": .array([.string("正在"), .string("执行")]),
                        ]),
                        .object([
                            "type": .string("tool-call-chunks"),
                            "time0": .number(3),
                            "index": .number(2),
                            "dt": .array([]),
                            "id": .string("call-1"),
                            "name": .string("bash"),
                            "args": .array([.string(#"{"command":"#), .string(#""ls"}"#)]),
                        ]),
                    ]),
                ]),
            ]),
        ]))

        XCTAssertEqual(model.stream.text, "正在执行")
        XCTAssertEqual(model.stream.reasoning, "先想一下")
        XCTAssertEqual(model.stream.toolCalls.count, 1)
        XCTAssertEqual(model.stream.toolCalls.first?.toolName, "bash")
        XCTAssertEqual(model.stream.toolCalls.first?.toolArguments, #"{"command":"ls"}"#)
        XCTAssertTrue(model.stream.active)
    }

    func testACommittedToolCallLeavesTheDraft() {
        let model = makeModel()
        model.apply(followFrame: snapshot(cursor: 0, events: []))
        model.apply(followFrame: streamFrame(.object([
            "type": .string("start"),
            "attemptId": .string("attempt-1"),
            "revision": .number(3),
            "turn": .number(1),
            "step": .number(1),
            "startedAfterSeq": .number(0),
        ])))
        model.apply(followFrame: chunkFrame(
            attemptId: "attempt-1",
            revision: 4,
            index: 0,
            chunk: .object([
                "type": .string("tool-call-delta"),
                "index": .number(0),
                "id": .string("call-1"),
                "name": .string("bash"),
                "argumentsDelta": .string("{}"),
            ])))
        XCTAssertEqual(model.stream.toolCalls.count, 1)

        // The durable call lands while the attempt is still open: it must leave the
        // draft, or the same call is drawn twice.
        model.apply(followFrame: eventFrame(durableEvent(seq: 1, type: "tool/call", data: .object([
            "callId": .string("call-1"),
            "name": .string("bash"),
            "arguments": .string("{}"),
        ]))))
        XCTAssertEqual(model.items.filter { $0.role == .tool }.count, 1)
        XCTAssertTrue(model.stream.toolCalls.isEmpty)
    }

    // MARK: Parity with what DSH shows

    func testDSHHiddenEntriesAreNotRows() {
        let model = makeModel()
        // Injected context (a skill body, AGENTS.md, a notice) arrives as a
        // user-role message; DSH draws it in its folded process area, not as a bubble.
        let injected = durableEvent(seq: 1, type: "user/message", data: .object([
            "content": .array([.object(["type": .string("text"), "text": .string("AGENTS.md contents")])]),
            "source": .object(["kind": .string("instructions")]),
        ]))
        // A replacement-surface message rewrote history instead of appending to it.
        let replaced = durableEvent(seq: 2, type: "user/message", data: .object([
            "content": .array([.object(["type": .string("text"), "text": .string("rewritten")])]),
            "source": .object(["kind": .string("user")]),
        ]), surfaceOp: .object(["op": .string("replace"), "startSeq": .number(1), "endSeq": .number(1)]))
        // A settled assistant message whose only blocks were empty has nothing to show.
        let emptyAssistant = durableEvent(seq: 3, type: "assistant/message", data: .object([
            "turn": .number(1),
            "step": .number(1),
            "message": .object(["content": .array([])]),
        ]))
        model.apply(followFrame: snapshot(cursor: 3, events: [injected, replaced, emptyAssistant]))

        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.rows.isEmpty)
    }

    func testTurnEndNoticesMatchDSH() {
        func items(for reason: JSONValue) -> [ChatItem] {
            let model = makeModel()
            model.apply(followFrame: snapshot(cursor: 1, events: [
                durableEvent(seq: 1, type: "turn/end", data: .object(["reason": reason])),
            ]))
            return model.items
        }

        XCTAssertTrue(
            items(for: .object(["kind": .string("blocked")])).isEmpty,
            "a turn the safety policy blocked has no row in DSH")
        XCTAssertTrue(
            items(for: .object([
                "kind": .string("aborted"),
                "reason": .object(["kind": .string("user")]),
            ])).isEmpty,
            "a plain stop is the user's own doing and DSH shows nothing for it")
        XCTAssertEqual(
            items(for: .object([
                "kind": .string("aborted"),
                "reason": .object(["kind": .string("hook"), "reason": .string("deepseek-account/signed-out")]),
            ])).count,
            1,
            "a sign-out is the one aborted ending DSH explains")
        XCTAssertEqual(items(for: .object(["kind": .string("interrupted")])).count, 1)
        XCTAssertEqual(
            items(for: .object([
                "kind": .string("error"),
                "error": .object(["message": .string("boom")]),
            ])).first?.text,
            "boom")
    }

    func testARetriedAttemptReplacesTheStepRow() {
        let model = makeModel()
        func assistant(seq: Int, text: String) -> JSONValue {
            durableEvent(seq: seq, type: "assistant/message", data: .object([
                "turn": .number(1),
                "step": .number(1),
                "message": .object([
                    "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
                ]),
            ]))
        }
        model.apply(followFrame: snapshot(cursor: 1, events: [assistant(seq: 1, text: "first try")]))
        model.apply(followFrame: eventFrame(assistant(seq: 2, text: "second try")))

        XCTAssertEqual(model.items.count, 1, "`${turn}:${step}` is one row, not two")
        XCTAssertEqual(model.items.first?.text, "second try")
    }

    func testAResyncSnapshotWithoutAnActiveAttemptClearsTheDraft() {
        let model = makeModel()
        model.apply(followFrame: snapshot(cursor: 0, events: []))
        model.apply(followFrame: streamFrame(.object([
            "type": .string("start"),
            "attemptId": .string("attempt-1"),
            "revision": .number(3),
            "turn": .number(1),
            "step": .number(1),
            "startedAfterSeq": .number(0),
        ])))
        model.apply(followFrame: chunkFrame(
            attemptId: "attempt-1", revision: 4, index: 0, chunk: textDelta("hi")))
        XCTAssertEqual(model.stream.text, "hi")

        // While this client was away the attempt committed, so the resync carries no
        // activeAttempt. Holding the old draft left a reply with a spinner that no
        // event would ever finish.
        model.apply(followFrame: snapshot(cursor: 5, events: []))
        XCTAssertFalse(model.stream.active)
        XCTAssertEqual(model.stream.text, "")
    }

    func testTheSnapshotSaysWhetherOlderMessagesExist() {
        let model = makeModel()
        model.apply(followFrame: .object([
            "type": .string("snapshot"),
            "cursor": .number(200),
            "records": .array([.object(["event": userMessage(seq: 150, text: "tail")])]),
            "hasMore": .bool(true),
        ]))

        XCTAssertTrue(model.hasMoreHistory)
        XCTAssertEqual(model.items.count, 1)
    }

    func testOlderMessagesMergeInOrderAndAreIdempotent() {
        let model = makeModel()
        model.apply(followFrame: .object([
            "type": .string("snapshot"),
            "cursor": .number(200),
            "records": .array([.object(["event": userMessage(seq: 150, text: "tail")])]),
            "hasMore": .bool(true),
        ]))

        model.mergeHistory([userMessage(seq: 10, text: "old")], hasMore: false)
        XCTAssertEqual(model.items.map(\.text), ["old", "tail"])
        XCTAssertFalse(model.hasMoreHistory)

        // A page that overlaps what is already held must not duplicate anything.
        model.mergeHistory([userMessage(seq: 10, text: "old")], hasMore: false)
        XCTAssertEqual(model.items.count, 2)
    }

    func testEventsThatCannotBecomeRowsAreNotKept() {
        let model = makeModel()
        // The Host emits these around every model step; none of them is a row, and
        // keeping them grew the transcript for nothing.
        model.apply(followFrame: .object([
            "type": .string("snapshot"),
            "cursor": .number(3),
            "records": .array([
                .object(["event": durableEvent(seq: 1, type: "step/start", data: .object([
                    "turn": .number(1), "step": .number(1),
                ]))]),
                .object(["event": durableEvent(seq: 2, type: "step/end", data: .object([
                    "turn": .number(1), "step": .number(1),
                ]))]),
                .object(["event": durableEvent(seq: 3, type: "todo/write", data: .object([:]))]),
            ]),
        ]))

        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.storedEventCount, 0)

        model.apply(followFrame: eventFrame(userMessage(seq: 4, text: "hi")))
        XCTAssertEqual(model.storedEventCount, 1)
        XCTAssertEqual(model.items.count, 1)
    }
}

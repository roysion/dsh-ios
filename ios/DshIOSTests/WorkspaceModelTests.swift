// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Workspace grouping: the wire shapes captured from a live Host
// (`workspace/follow` baseline + increments), and the ordering rules copied from
// `packages/client/ui-workspace/src/client/tree.ts`.

import XCTest

@testable import DshIOS

final class WorkspaceModelTests: XCTestCase {

    // MARK: Fixtures

    /// One `WorkspaceView` as the Host sends it.
    private func workspace(
        _ id: String,
        title: String,
        sessionIds: [String] = [],
        path: String? = nil
    ) -> JSONValue {
        var object: [String: JSONValue] = [
            "workspaceId": .string(id),
            "path": .string(path ?? "/volume1/projects/\(title)"),
            "title": .string(title),
            "sessionIds": .array(sessionIds.map { .string($0) }),
            "createdAt": .string("2026-12-22T12:53:20.591Z"),
            "updatedAt": .string("2026-12-22T12:53:20.591Z"),
        ]
        if path != nil { object["path"] = .string(path!) }
        return .object(object)
    }

    /// A baseline frame.
    private func baseline(
        workspaces: [JSONValue],
        archived: [String] = [],
        pinned: [String] = []
    ) -> JSONValue {
        .object([
            "type": .string("baseline"),
            "value": .object([
                "items": .array(workspaces),
                "archivedSessionIds": .array(archived.map { .string($0) }),
                "pinnedSessionIds": .array(pinned.map { .string($0) }),
            ]),
        ])
    }

    /// A session row as `session/list` reports it.
    private func summary(
        _ id: String,
        minutesAgo: Int,
        running: Bool = false,
        origin: String? = nil
    ) -> SessionSummary {
        SessionSummary(
            id: id,
            title: id,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000 - Double(minutesAgo) * 60),
            running: running,
            origin: origin)
    }

    /// A provisional blank session: `summary` has no `blank` initializer.
    private func blankSummary(_ id: String) -> SessionSummary {
        var row = summary(id, minutesAgo: 0)
        row.blank = true
        return row
    }

    /// Two workspaces and one ungrouped session, the shape the probe measured.
    private func measuredSnapshot() -> WorkspaceSnapshot {
        var snapshot = WorkspaceSnapshot()
        snapshot.apply(baseline(
            workspaces: [
                workspace("w-a", title: "工作区A", sessionIds: ["s1", "s2", "s3"]),
                workspace("w-b", title: "工作区B", sessionIds: ["s4"]),
            ],
            archived: ["s3"],
            pinned: ["s2"]))
        return snapshot
    }

    // MARK: Snapshot

    func testBaselineBecomesSnapshot() {
        let snapshot = measuredSnapshot()
        XCTAssertEqual(snapshot.workspaces.map(\.id), ["w-a", "w-b"])
        XCTAssertEqual(snapshot.workspaces.first?.title, "工作区A")
        XCTAssertEqual(snapshot.workspaces.first?.sessionIds, ["s1", "s2", "s3"])
        XCTAssertEqual(snapshot.archivedSessionIds, ["s3"])
        XCTAssertEqual(snapshot.pinnedSessionIds, ["s2"])
        XCTAssertEqual(snapshot.workspace(owning: "s4")?.id, "w-b")
        XCTAssertNil(snapshot.workspace(owning: "s9"))
        XCTAssertTrue(snapshot.isArchived("s3"))
        XCTAssertFalse(snapshot.isArchived("s1"))
        XCTAssertTrue(snapshot.isPinned("s2"))
        // The ISO instant parses (fractional seconds included).
        XCTAssertEqual(snapshot.workspaces.first?.createdAt.map { Int($0.timeIntervalSince1970) }, 1_797_944_000)
    }

    func testMuxItemEnvelopeIsUnwrapped() {
        var snapshot = WorkspaceSnapshot()
        let wrapped: JSONValue = .object([
            "type": .string("item"),
            "streamId": .string("w1"),
            "value": baseline(workspaces: [workspace("w-a", title: "A")], pinned: ["x"]),
        ])
        XCTAssertTrue(snapshot.apply(wrapped))
        XCTAssertEqual(snapshot.workspaces.map(\.id), ["w-a"])
        XCTAssertEqual(snapshot.pinnedSessionIds, ["x"])
    }

    func testIncrementsUpdateTheSnapshot() {
        var snapshot = measuredSnapshot()

        // upsert replaces one workspace in place, or appends a new one.
        XCTAssertTrue(snapshot.apply(.object([
            "type": .string("upsert"),
            "workspace": workspace("w-b", title: "工作区B2", sessionIds: ["s4", "s5"]),
        ])))
        XCTAssertEqual(snapshot.workspaces.map(\.title), ["工作区A", "工作区B2"])
        XCTAssertEqual(snapshot.workspace(owning: "s5")?.id, "w-b")

        // order rewrites the section order; unknown ids are ignored.
        XCTAssertTrue(snapshot.apply(.object([
            "type": .string("order"),
            "workspaceIds": .array([.string("w-b"), .string("w-a"), .string("gone")]),
        ])))
        XCTAssertEqual(snapshot.workspaces.map(\.id), ["w-b", "w-a"])

        // pinned and archived are whole-set replacements.
        XCTAssertTrue(snapshot.apply(.object([
            "type": .string("pinned"),
            "pinnedSessionIds": .array([.string("s1"), .string("s4")]),
        ])))
        XCTAssertEqual(snapshot.pinnedSessionIds, ["s1", "s4"])
        XCTAssertTrue(snapshot.apply(.object([
            "type": .string("archived"),
            "archivedSessionIds": .array([.string("s5")]),
        ])))
        XCTAssertEqual(snapshot.archivedSessionIds, ["s5"])

        // remove drops the workspace.
        XCTAssertTrue(snapshot.apply(.object([
            "type": .string("remove"),
            "workspaceId": .string("w-b"),
        ])))
        XCTAssertEqual(snapshot.workspaces.map(\.id), ["w-a"])

        // An unchanged frame reports no change, so the publisher stays quiet.
        XCTAssertFalse(snapshot.apply(.object([
            "type": .string("archived"),
            "archivedSessionIds": .array([.string("s5")]),
        ])))
        // An unknown frame type is ignored rather than crashing.
        XCTAssertFalse(snapshot.apply(.object(["type": .string("something-new")])))
        XCTAssertFalse(snapshot.apply(.object([:])))
    }

    func testLocalMutatorsMirrorTheHost() {
        var snapshot = measuredSnapshot()
        snapshot.setArchived("s1", true)
        XCTAssertTrue(snapshot.isArchived("s1"))
        snapshot.setArchived("s1", false)
        XCTAssertFalse(snapshot.isArchived("s1"))

        snapshot.setPinned("s4", true)
        XCTAssertEqual(snapshot.pinnedSessionIds, ["s4", "s2"])
        snapshot.setPinned("s4", false)
        XCTAssertEqual(snapshot.pinnedSessionIds, ["s2"])

        // Archiving a pinned session also clears the pin, as the Host does.
        snapshot.setArchived("s2", true)
        XCTAssertFalse(snapshot.isPinned("s2"))

        snapshot.applyPinned(["z"])
        XCTAssertEqual(snapshot.pinnedSessionIds, ["z"])
        snapshot.applyArchived(["q"])
        XCTAssertEqual(snapshot.archivedSessionIds, ["q"])
    }

    // MARK: Grouping

    func testGroupsFollowTheHostOrder() {
        let snapshot = measuredSnapshot()
        let sessions = [
            summary("s1", minutesAgo: 30),
            summary("s2", minutesAgo: 40),   // pinned
            summary("s3", minutesAgo: 10),   // archived
            summary("s4", minutesAgo: 5),
            summary("u1", minutesAgo: 20),   // ungrouped
            summary("u2", minutesAgo: 60),   // ungrouped
        ]
        let groups = SessionGrouping.groups(sessions: sessions, snapshot: snapshot, includeArchived: false)

        XCTAssertEqual(groups.map(\.id), ["w-a", "w-b", SessionGrouping.ungroupedKey])
        XCTAssertEqual(groups.map(\.title), ["工作区A", "工作区B", "未分组"])
        // Pinned leads, then the Host's manual order; the archived row is hidden.
        XCTAssertEqual(groups[0].sessions.map(\.id), ["s2", "s1"])
        XCTAssertEqual(groups[1].sessions.map(\.id), ["s4"])
        // Ungrouped rows are ordered by recency.
        XCTAssertEqual(groups[2].sessions.map(\.id), ["u1", "u2"])
        XCTAssertTrue(groups[2].isUngrouped)
        XCTAssertEqual(groups[0].path, "/volume1/projects/工作区A")
    }

    func testArchivedRowsTrailTheirSectionWhenShown() {
        let snapshot = measuredSnapshot()
        let sessions = [
            summary("s1", minutesAgo: 30),
            summary("s2", minutesAgo: 40),
            summary("s3", minutesAgo: 10),
        ]
        let groups = SessionGrouping.groups(sessions: sessions, snapshot: snapshot, includeArchived: true)
        XCTAssertEqual(groups[0].sessions.map(\.id), ["s2", "s1", "s3"])
    }

    func testEmptyWorkspacesStillAppear() {
        // DSH shows every workspace, so the phone can start a session in an empty
        // one instead of hiding the group.
        var snapshot = WorkspaceSnapshot()
        snapshot.apply(baseline(workspaces: [
            workspace("w-empty", title: "空工作区"),
            workspace("w-full", title: "有会话", sessionIds: ["s1"]),
        ]))
        let groups = SessionGrouping.groups(
            sessions: [summary("s1", minutesAgo: 1)],
            snapshot: snapshot,
            includeArchived: false)
        XCTAssertEqual(groups.map(\.id), ["w-empty", "w-full"])
        XCTAssertTrue(groups[0].sessions.isEmpty)
        XCTAssertEqual(groups[1].sessions.map(\.id), ["s1"])
    }

    func testTheBlankSessionLeadsItsSection() {
        // DSH keeps the provisional "New session" row on top of the section it
        // belongs to, ahead of pinned rows.
        var snapshot = WorkspaceSnapshot()
        snapshot.apply(baseline(
            workspaces: [workspace("w-a", title: "A", sessionIds: ["draft", "s1", "s2"])],
            pinned: ["s2"]))
        let sessions = [
            blankSummary("draft"),
            summary("s1", minutesAgo: 5),
            summary("s2", minutesAgo: 10),
        ]
        let groups = SessionGrouping.groups(sessions: sessions, snapshot: snapshot, includeArchived: false)
        XCTAssertEqual(groups[0].sessions.map(\.id), ["draft", "s2", "s1"])
    }

    func testSubagentsAreNotTopLevelRows() {
        let snapshot = measuredSnapshot()
        let child = summary("c1", minutesAgo: 1, origin: "subagent")
        let groups = SessionGrouping.groups(
            sessions: [summary("s1", minutesAgo: 2), child],
            snapshot: snapshot,
            includeArchived: false)
        XCTAssertEqual(groups[0].sessions.map(\.id), ["s1"])
        XCTAssertFalse(groups.contains { $0.sessions.contains { $0.id == "c1" } })
    }

    func testUngroupedBucketIsAbsentWhenEverythingIsAccounted() {
        let snapshot = measuredSnapshot()
        let groups = SessionGrouping.groups(
            sessions: [summary("s1", minutesAgo: 1), summary("s2", minutesAgo: 2), summary("s3", minutesAgo: 3)],
            snapshot: snapshot,
            includeArchived: true)
        XCTAssertFalse(groups.contains { $0.isUngrouped })
    }

    func testOrderingFallsBackToRecencyWithoutManualOrder() {
        var snapshot = WorkspaceSnapshot()
        snapshot.apply(baseline(workspaces: [workspace("w-a", title: "A")]))
        let sessions = [
            summary("newest", minutesAgo: 1),
            summary("oldest", minutesAgo: 90),
            summary("middle", minutesAgo: 30),
        ]
        let groups = SessionGrouping.groups(sessions: sessions, snapshot: snapshot, includeArchived: false)
        // The workspace has no members, so every session lands in the ungrouped
        // bucket, ordered by recency.
        XCTAssertEqual(groups.map(\.id), ["w-a", SessionGrouping.ungroupedKey])
        XCTAssertTrue(groups[0].sessions.isEmpty)
        XCTAssertEqual(groups[1].sessions.map(\.id), ["newest", "middle", "oldest"])
    }

    func testEmptySnapshotYieldsOneUngroupedSection() {
        let groups = SessionGrouping.groups(
            sessions: [summary("a", minutesAgo: 2), summary("b", minutesAgo: 1)],
            snapshot: WorkspaceSnapshot(),
            includeArchived: false)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].sessions.map(\.id), ["b", "a"])
    }

    func testDisplayTitleFallsBackToTheDirectoryName() {
        let view = WorkspaceView(id: "w", path: "/srv/项目/alpha", title: "  ")
        XCTAssertEqual(view.displayTitle, "alpha")
        XCTAssertEqual(WorkspaceView(id: "w", path: "/srv/beta", title: "Beta").displayTitle, "Beta")
        XCTAssertEqual(WorkspaceView(id: "w", path: "", title: "").displayTitle, "")
    }
}

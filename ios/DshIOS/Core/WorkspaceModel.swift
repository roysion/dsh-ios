// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Workspaces: the grouping the DSH sidebar uses, mirrored on the phone.
//
// The Host never puts a workspace id on a session. Membership lives in the
// workspace registry instead, which is streamed on the mux endpoint
// `workspace/follow` (`packages/api/workspace-controller/src/types.ts`):
//
//     {type:"baseline", value:{items:[WorkspaceView…],
//                              archivedSessionIds:[…], pinnedSessionIds:[…]}}
//     {type:"upsert"|"remove"|"order"|"archived"|"pinned"|"replace", …}
//
// Everything in this file is pure: parsing a frame, keeping the snapshot, and
// deriving the ordered groups. No I/O, so the tests are deterministic.

import Foundation

// MARK: - One workspace

/// One workspace as the Host reports it (`WorkspaceView`).
public struct WorkspaceView: Identifiable, Equatable, Sendable {
    /// `workspaceId` on the wire; also the group key.
    public let id: String
    /// Canonical host directory path.
    public let path: String
    /// User-visible title; DSH derives it from the directory name.
    public let title: String
    /// Sessions accounted to this workspace, in the Host's manual order.
    public let sessionIds: [String]
    public let createdAt: Date?
    public let updatedAt: Date?

    public init(
        id: String,
        path: String,
        title: String,
        sessionIds: [String] = [],
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.path = path
        self.title = title
        self.sessionIds = sessionIds
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// The label to show: the Host title, else the directory name, else the path.
    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let base = (path as NSString).lastPathComponent
        return base.isEmpty ? path : base
    }

    /// Parse one `WorkspaceView` object.
    /// @param value - the JSON object.
    /// @returns the workspace, or nil when `workspaceId` is missing.
    public static func decode(_ value: JSONValue) -> WorkspaceView? {
        guard let id = value.string("workspaceId"), !id.isEmpty else { return nil }
        let path = value.string("path") ?? ""
        return WorkspaceView(
            id: id,
            path: path,
            title: value.string("title") ?? "",
            sessionIds: (value.array("sessionIds") ?? []).compactMap { $0.stringValue },
            createdAt: parseInstant(value.string("createdAt")),
            updatedAt: parseInstant(value.string("updatedAt")))
    }

    /// Parse an ISO-8601 instant, with or without fractional seconds.
    /// @param text - the wire text.
    /// @returns the date, or nil when it does not parse.
    static func parseInstant(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        if let date = InstantFormats.withFraction.date(from: text) { return date }
        return InstantFormats.plain.date(from: text)
    }

    /// Two reusable parsers, one per wire shape.
    ///
    /// Building an `ISO8601DateFormatter` is not free, and `workspace/follow`
    /// delivers a whole registry per baseline: two per workspace per frame added
    /// up to a visible hitch on a large host. `ISO8601DateFormatter` is not
    /// thread-safe, and these are only ever touched from the main actor, which is
    /// where every projection decode happens.
    private enum InstantFormats {
        static let withFraction: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()

        static let plain: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter
        }()
    }
}

// MARK: - Snapshot

/// The workspace registry as of one `workspace/follow` generation.
///
/// Regenerated from a `baseline` on every connection, then kept current by the
/// increments; the struct stays immutable from the UI's point of view.
public struct WorkspaceSnapshot: Equatable, Sendable {
    /// Workspaces in the Host's manual order.
    public private(set) var workspaces: [WorkspaceView]
    /// Sessions archived in the registry (the Host sends no `archived` flag).
    public private(set) var archivedSessionIds: Set<String>
    /// Registry-global pin set, most recently pinned first.
    public private(set) var pinnedSessionIds: [String]

    public init(
        workspaces: [WorkspaceView] = [],
        archivedSessionIds: Set<String> = [],
        pinnedSessionIds: [String] = []
    ) {
        self.workspaces = workspaces
        self.archivedSessionIds = archivedSessionIds
        self.pinnedSessionIds = pinnedSessionIds
    }

    /// No workspace is known yet; the list falls back to one flat section.
    public var isEmpty: Bool { workspaces.isEmpty }

    /// Whether a session is archived, according to the registry.
    /// @param sessionId - session identity.
    /// @returns true when the registry has it in the archive set.
    public func isArchived(_ sessionId: String) -> Bool {
        archivedSessionIds.contains(sessionId)
    }

    /// Whether a session is pinned.
    /// @param sessionId - session identity.
    /// @returns true when the registry has it in the pin set.
    public func isPinned(_ sessionId: String) -> Bool {
        pinnedSessionIds.contains(sessionId)
    }

    /// The workspace that accounts for a session.
    /// @param sessionId - session identity.
    /// @returns the workspace, or nil for an ungrouped session.
    public func workspace(owning sessionId: String) -> WorkspaceView? {
        workspaces.first { $0.sessionIds.contains(sessionId) }
    }

    /// Apply one frame of the stream.
    ///
    /// Accepts both a raw frame and the `item` envelope the mux forwards, so a
    /// caller does not have to unwrap the stream twice.
    /// @param frame - one `workspace/follow` item value.
    /// @returns true when the snapshot changed, so the caller can avoid republishing.
    @discardableResult
    public mutating func apply(_ frame: JSONValue) -> Bool {
        // The mux wraps the value: `{type:"item", value:{type:"baseline", …}}`.
        if frame.string("type") == "item", let inner = frame["value"] {
            return apply(inner)
        }
        guard let type = frame.string("type") else { return false }
        switch type {
        case "baseline", "replace":
            guard let value = frame["value"] else { return false }
            return replace(with: value)

        case "upsert":
            guard let raw = frame["workspace"], let workspace = WorkspaceView.decode(raw) else { return false }
            if let index = workspaces.firstIndex(where: { $0.id == workspace.id }) {
                guard workspaces[index] != workspace else { return false }
                workspaces[index] = workspace
            } else {
                workspaces.append(workspace)
            }
            return true

        case "remove":
            guard let id = frame.string("workspaceId") else { return false }
            let before = workspaces.count
            workspaces.removeAll { $0.id == id }
            return workspaces.count != before

        case "order":
            guard let raw = frame.array("workspaceIds") else { return false }
            let order = raw.compactMap { $0.stringValue }
            let byId = Dictionary(workspaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // A workspace the order names but this snapshot has not seen yet is
            // simply not shown until its `upsert` arrives; one this snapshot has
            // but the order omits keeps its place at the end.
            var reordered = order.compactMap { byId[$0] }
            reordered.append(contentsOf: workspaces.filter { !order.contains($0.id) })
            guard reordered != workspaces else { return false }
            workspaces = reordered
            return true

        case "archived":
            let ids = Set((frame.array("archivedSessionIds") ?? []).compactMap { $0.stringValue })
            guard ids != archivedSessionIds else { return false }
            archivedSessionIds = ids
            return true

        case "pinned":
            let ids = (frame.array("pinnedSessionIds") ?? []).compactMap { $0.stringValue }
            guard ids != pinnedSessionIds else { return false }
            pinnedSessionIds = ids
            return true

        default:
            return false
        }
    }

    /// Replace the pin set with the Host's answer to a pin/unpin call.
    /// @param ids - `pinnedSessionIds` from the response, most recent first.
    public mutating func applyPinned(_ ids: [String]) {
        pinnedSessionIds = ids
    }

    /// Replace the archive set with the Host's answer to an archive call.
    /// @param ids - `archivedSessionIds` from the response.
    public mutating func applyArchived(_ ids: [String]) {
        archivedSessionIds = Set(ids)
    }

    /// Archive or restore one session locally, so the list reacts in the same
    /// runloop as the tap instead of waiting for the stream increment.
    /// @param sessionId - session identity.
    /// @param archived - the state after the call.
    public mutating func setArchived(_ sessionId: String, _ archived: Bool) {
        if archived {
            archivedSessionIds.insert(sessionId)
            // The Host drops an archived session from the pin set.
            pinnedSessionIds.removeAll { $0 == sessionId }
        } else {
            archivedSessionIds.remove(sessionId)
        }
    }

    /// Pin or unpin one session locally.
    /// @param sessionId - session identity.
    /// @param pinned - the state after the call.
    public mutating func setPinned(_ sessionId: String, _ pinned: Bool) {
        let rest = pinnedSessionIds.filter { $0 != sessionId }
        pinnedSessionIds = pinned ? [sessionId] + rest : rest
    }

    /// Replace everything with one baseline payload.
    /// @param value - the baseline object.
    /// @returns true when the snapshot changed.
    private mutating func replace(with value: JSONValue) -> Bool {
        let items = (value.array("items") ?? []).compactMap { WorkspaceView.decode($0) }
        let archived = Set((value.array("archivedSessionIds") ?? []).compactMap { $0.stringValue })
        let pinned = (value.array("pinnedSessionIds") ?? []).compactMap { $0.stringValue }
        let next = WorkspaceSnapshot(workspaces: items, archivedSessionIds: archived, pinnedSessionIds: pinned)
        guard next != self else { return false }
        self = next
        return true
    }
}

// MARK: - Grouping

/// One section of the session list: a workspace, or the ungrouped bucket.
public struct SessionGroup: Identifiable, Equatable {
    /// Workspace id, or ``SessionGrouping/ungroupedKey`` for the last bucket.
    public let id: String
    public let title: String
    /// Backing directory, when the Host reported one.
    public let path: String?
    /// No workspace accounts for this bucket.
    public let isUngrouped: Bool
    /// Sessions in Host order: pinned, then manual, then by recency.
    public let sessions: [SessionSummary]

    public init(id: String, title: String, path: String?, isUngrouped: Bool, sessions: [SessionSummary]) {
        self.id = id
        self.title = title
        self.path = path
        self.isUngrouped = isUngrouped
        self.sessions = sessions
    }
}

/// Derive the grouped session list the DSH sidebar shows.
///
/// Faithful to `packages/client/ui-workspace/src/client/tree.ts`:
/// * a workspace section lists its `sessionIds` in the Host's own order — that
///   order *is* the manual order the desktop wrote — with the provisional blank
///   session first, then pinned rows, then the rest in place;
/// * a pinned row is *moved to the front of its section*, keeping its relative
///   order (the registry-wide pin set decides membership, not the order);
/// * archived rows keep their slot (the app greys them) and disappear entirely
///   unless the user asked to see them;
/// * the ungrouped bucket is ordered by recency first, then gets the same
///   blank/pinned partition;
/// * sections follow the Host's workspace order and the ungrouped bucket closes
///   the list.
public enum SessionGrouping {
    /// Group key of the bucket that holds sessions outside every workspace.
    public static let ungroupedKey = ""
    /// Section title of that bucket.
    public static let ungroupedTitle = "未分组"

    /// Partition one section into the order DSH renders.
    /// @param members - members in the section's base order.
    /// @param summaries - session metadata (`blank` drives the placeholder slot).
    /// @param snapshot - registry state (pins and the archive set).
    /// @param includeArchived - whether archived rows stay visible.
    /// @returns ordered session ids.
    public static func orderedIds(
        members: [String],
        summaries: [String: SessionSummary],
        snapshot: WorkspaceSnapshot,
        includeArchived: Bool
    ) -> [String] {
        var blanks: [String] = []
        var pinned: [String] = []
        var rest: [String] = []
        for id in members {
            let archived = snapshot.isArchived(id)
            if archived && !includeArchived { continue }
            if summaries[id]?.blank == true {
                blanks.append(id)
            } else if !archived && snapshot.isPinned(id) {
                pinned.append(id)
            } else {
                rest.append(id)
            }
        }
        return blanks + pinned + rest
    }

    /// Order ids by recency, newest first, with the identity as a stable tiebreak.
    /// @param ids - candidate session ids.
    /// @param summaries - session metadata.
    /// @returns the ordered ids.
    public static func byRecency(_ ids: [String], summaries: [String: SessionSummary]) -> [String] {
        ids.sorted { lhs, rhs in
            let left = summaries[lhs]?.updatedAt ?? .distantPast
            let right = summaries[rhs]?.updatedAt ?? .distantPast
            if left != right { return left > right }
            return lhs < rhs
        }
    }

    /// Build every section of the list.
    /// @param sessions - the Host's session list.
    /// @param snapshot - the workspace registry.
    /// @param includeArchived - whether archived sessions stay in the list.
    /// @returns the sections, in display order.
    public static func groups(
        sessions: [SessionSummary],
        snapshot: WorkspaceSnapshot,
        includeArchived: Bool
    ) -> [SessionGroup] {
        let summaries = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Subagent children are rows under their parent on the desktop, not
        // top-level sections here.
        let topLevel = sessions.filter { !$0.isSubagent }
        let topLevelIds = Set(topLevel.map(\.id))
        var accounted = Set<String>()
        var groups: [SessionGroup] = []

        for workspace in snapshot.workspaces {
            // A member missing from `session/list` (a list that has not caught up
            // yet) is skipped rather than rendered as a blank row.
            let members = workspace.sessionIds.filter { topLevelIds.contains($0) }
            accounted.formUnion(members)
            let ordered = orderedIds(
                members: members,
                summaries: summaries,
                snapshot: snapshot,
                includeArchived: includeArchived)
            groups.append(SessionGroup(
                id: workspace.id,
                title: workspace.displayTitle,
                path: workspace.path.isEmpty ? nil : workspace.path,
                isUngrouped: false,
                sessions: ordered.compactMap { summaries[$0] }))
        }

        let loose = topLevel.filter { !accounted.contains($0.id) }.map(\.id)
        let orderedUngrouped = orderedIds(
            members: byRecency(loose, summaries: summaries),
            summaries: summaries,
            snapshot: snapshot,
            includeArchived: includeArchived)
        if !orderedUngrouped.isEmpty {
            groups.append(SessionGroup(
                id: ungroupedKey,
                title: ungroupedTitle,
                path: nil,
                isUngrouped: true,
                sessions: orderedUngrouped.compactMap { summaries[$0] }))
        }
        return groups
    }
}

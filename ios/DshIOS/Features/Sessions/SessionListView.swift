// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// One host's sessions: create, rename, archive, delete (rc.2 archives rather
// than deleting — `deleteSession` drops the row from the host's index).
//
// The list is unbounded and lazy: `LazyVStack` renders what is visible, and
// archived sessions are filtered, not truncated.

import SwiftUI

// MARK: - Session row

struct SessionRowView: View {
    let session: SessionSummary
    /// Archived state comes from the workspace registry, not from the summary:
    /// `session/list` has no `archived` field.
    var archived: Bool = false
    /// In the registry's global pin set.
    var pinned: Bool = false

    private var title: String {
        if let title = session.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return "新会话"
    }

    private var timestamp: Date? {
        session.updatedAt
    }

    var body: some View {
        HStack(alignment: .top, spacing: DshSpacing.m) {
            Image(systemName: session.running
                ? "bolt.horizontal.circle.fill"
                : (pinned ? "pin.circle.fill" : "bubble.left.and.text.bubble.right"))
                .font(DshFont.body)
                .foregroundColor(session.running ? DshColor.busy : (pinned ? DshColor.accent : DshColor.textTertiary))
                .frame(width: 26)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(DshFont.body)
                    .foregroundColor(DshColor.text)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)

                HStack(spacing: DshSpacing.xs) {
                    if let timestamp {
                        Text(RelativeTime.short(timestamp))
                            .font(DshFont.caption)
                            .foregroundColor(DshColor.textTertiary)
                    }
                    if session.running {
                        DshBadge(text: "运行中", tone: DshColor.busy)
                    }
                    if pinned {
                        DshBadge(text: "已置顶", tone: DshColor.accent)
                    }
                    if archived {
                        DshBadge(text: "已归档", tone: DshColor.textSecondary)
                    }
                    if let cwd = session.cwd, !cwd.isEmpty {
                        Text((cwd as NSString).lastPathComponent)
                            .font(DshFont.monoCaption2)
                            .foregroundColor(DshColor.textTertiary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 0)

            Image(systemName: "chevron.right")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textTertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, DshSpacing.l)
        .padding(.vertical, DshSpacing.m)
        .frame(minHeight: DshMetrics.hitTarget)
        .contentShape(Rectangle())
    }
}

// MARK: - Screen

struct SessionListView: View {
    let host: HostRef
    @ObservedObject var store: HostStore
    @StateObject private var session: HostSession

    @EnvironmentObject private var router: AppRouter

    @State private var showArchived = false
    /// Folded workspace sections, persisted per host so a return visit keeps the
    /// shape the user left. Keyed by workspace id, or `SessionGrouping.ungroupedKey`.
    @State private var collapsedGroups: Set<String> = []
    @State private var renamingSession: SessionSummary?
    @State private var renameText = ""
    @State private var deletingSession: SessionSummary?
    @State private var archivingSession: SessionSummary?
    @State private var createdSessionId: String?
    @State private var isCreating = false
    @State private var actionErrorMessage: String?
    /// The host's local remark (the Host never sees it).
    @State private var isRenamingHost = false
    @State private var hostRenameText = ""

    init(host: HostRef, store: HostStore) {
        self.host = host
        self.store = store
        _session = StateObject(wrappedValue: store.session(for: host))
    }

    var body: some View {
        content
            .navigationTitle(currentHost.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    menu
                }
            }
            .refreshable {
                await session.refresh()
            }
            .task {
                collapsedGroups = Self.loadCollapsed(host: host)
                await session.connectIfNeeded()
                await session.refresh()
            }
            .onChange(of: collapsedGroups) { value in
                Self.saveCollapsed(value, host: host)
            }
            .navigationDestination(isPresented: createdSessionBinding) {
                if let createdSessionId {
                    ChatView(
                        host: host,
                        sessionId: createdSessionId,
                        model: store.chatModel(host: host, sessionId: createdSessionId)
                    )
                }
            }
            .alert("重命名会话", isPresented: renamingBinding) {
                TextField("会话名称", text: $renameText)
                Button("取消", role: .cancel) { renamingSession = nil }
                Button("保存") { commitRename() }
            }
            .alert("备注主机名", isPresented: $isRenamingHost) {
                TextField("主机名称", text: $hostRenameText)
                Button("取消", role: .cancel) {}
                Button("保存") { commitHostRename() }
            } message: {
                Text("只改本机上的显示名，主机本身看不到。")
            }
            .confirmationDialog("归档会话？", isPresented: archivingBinding, titleVisibility: .visible) {
                Button(archivingSession?.running == true ? "停止并归档" : "归档") { commitArchive() }
                Button("取消", role: .cancel) { archivingSession = nil }
            } message: {
                Text(archivingSession?.running == true
                    ? "这个会话正在运行，归档会先停止它当前的 turn、子代理和后台任务。归档后可以随时取消归档。"
                    : "归档后会话仍在主机上，可通过「显示已归档」或「取消归档」找回。")
            }
            .confirmationDialog("删除会话？", isPresented: deletingBinding, titleVisibility: .visible) {
                Button("删除", role: .destructive) { commitDelete() }
                Button("取消", role: .cancel) { deletingSession = nil }
            } message: {
                Text("当前版本的 DSH 没有单独的删除接口，删除会把这个会话从列表中归档移除。历史内容仍留在主机上。")
            }
            .alert("操作失败", isPresented: actionErrorBinding) {
                Button("好", role: .cancel) { actionErrorMessage = nil }
            } message: {
                Text(actionErrorMessage ?? "")
            }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if session.state == .unauthorized {
            ScrollView {
                EmptyStateView(
                    systemImage: "key.slash",
                    title: "需要重新配对",
                    message: "这台主机不认识本设备的凭据了，可能是令牌过期或在主机上被吊销。重新配对即可恢复。"
                ) {
                    Button {
                        router.startPairing(.manual, prefillOrigin: URL(string: host.id))
                    } label: {
                        Label("重新配对", systemImage: "qrcode")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                .padding(.top, DshSpacing.xxl)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    connectionBanner

                    if let error = session.lastError, session.sessions.isEmpty {
                        ErrorStateView(error: error, onRetry: {
                            Task { await session.connectIfNeeded() }
                        })
                        .padding(.top, DshSpacing.xl)
                    } else if session.sessions.isEmpty {
                        emptyState
                    } else {
                        listHeader
                        ForEach(groups) { group in
                            Section {
                                if !collapsedGroups.contains(group.id) {
                                    ForEach(group.sessions) { item in
                                        sessionRow(item)
                                        Divider()
                                            .overlay(DshColor.hairline)
                                            .padding(.leading, DshSpacing.l)
                                    }
                                }
                            } header: {
                                groupHeader(group)
                            }
                        }
                    }
                }
                .padding(.bottom, DshSpacing.xxl)
            }
            .animation(.easeOut(duration: DshMotion.standard), value: groups.map { group in
                "\(group.id):\(group.sessions.map(\.id).joined(separator: ","))"
            })
        }
    }

    private var listHeader: some View {
        HStack(alignment: .center, spacing: DshSpacing.s) {
            SectionHeader(
                title: "会话",
                detail: groupingSummary
            )
            Spacer(minLength: 0)
            if archivedCount > 0 {
                Button {
                    showArchived.toggle()
                } label: {
                    Text(showArchived ? "隐藏已归档" : "显示已归档")
                        .font(DshFont.caption)
                }
                .buttonStyle(.borderless)
                // A 13 pt caption label is a ~26 pt tap target; the rows around it
                // are 44 pt, and the toggle is the only way to see archived
                // sessions, so it cannot be a small target.
                .frame(minHeight: DshMetrics.hitTarget)
                .contentShape(Rectangle())
                .accessibilityHint(showArchived ? "从列表中隐藏已归档的会话" : "在列表中显示已归档的会话")
            }
        }
        .padding(.horizontal, DshSpacing.l)
        .padding(.top, DshSpacing.s)
    }

    @ViewBuilder
    private var connectionBanner: some View {
        switch session.state {
        case .connecting:
            bannerRow(text: "正在连接主机…", tone: DshColor.busy, showsSpinner: true)
        case .reconnecting:
            bannerRow(text: "连接断开，正在重连…", tone: DshColor.busy, showsSpinner: true)
        case .offline:
            bannerRow(text: "主机离线", tone: DshColor.textSecondary, showsSpinner: false)
        case .connected, .idle, .unauthorized:
            EmptyView()
        }
    }

    private func bannerRow(text: String, tone: Color, showsSpinner: Bool) -> some View {
        HStack(spacing: DshSpacing.s) {
            if showsSpinner {
                ProgressView()
                    .scaleEffect(0.8)
            } else {
                StatusDot(tone: tone)
            }
            Text(text)
                .font(DshFont.footnote)
                .foregroundColor(DshColor.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DshSpacing.l)
        .padding(.vertical, DshSpacing.s)
        .accessibilityElement(children: .combine)
    }

    private var emptyState: some View {
        EmptyStateView(
            systemImage: "text.bubble",
            title: "还没有会话",
            message: "在这台主机上新建一个会话，就可以开始对话了。"
        ) {
            Button {
                createSession()
            } label: {
                Label("新建会话", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(isCreating)
            .overlay {
                if isCreating {
                    ProgressView()
                }
            }
        }
        .padding(.top, DshSpacing.xxl)
    }

    private func sessionRow(_ item: SessionSummary) -> some View {
        SwipeActionsRow(actions: swipeActions(for: item)) {
            NavigationLink(value: AppRoute.chat(host, sessionId: item.id)) {
                SessionRowView(
                    session: item,
                    archived: session.workspace.isArchived(item.id),
                    pinned: session.workspace.isPinned(item.id))
                    .dshAccessibilityRow(
                        label: item.title ?? "新会话",
                        hint: "打开会话",
                        value: [
                            item.updatedAt.map { RelativeTime.spoken($0) },
                            item.running ? "运行中" : nil,
                            item.archived ? "已归档" : nil
                        ].compactMap { $0 }.joined(separator: "，")
                    )
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button {
                    beginRename(item)
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
                if session.workspace.isPinned(item.id) {
                    Button {
                        togglePin(item, pinned: false)
                    } label: {
                        Label("取消置顶", systemImage: "pin.slash")
                    }
                } else {
                    Button {
                        togglePin(item, pinned: true)
                    } label: {
                        Label("置顶", systemImage: "pin")
                    }
                }
                if session.workspace.isArchived(item.id) {
                    Button {
                        restoreSession(item)
                    } label: {
                        Label("取消归档", systemImage: "archivebox.fill")
                    }
                } else {
                    Button {
                        archivingSession = item
                    } label: {
                        Label("归档", systemImage: "archivebox")
                    }
                }
                Divider()
                Button(role: .destructive) {
                    deletingSession = item
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
        }
    }

    /// "New session" chooses its workspace, like the desktop's new-session row.
    @ViewBuilder
    private var newSessionMenu: some View {
        if session.workspace.workspaces.isEmpty {
            Button {
                createSession()
            } label: {
                Label("新建会话", systemImage: "square.and.pencil")
            }
        } else {
            Menu {
                ForEach(session.workspace.workspaces) { workspace in
                    Button {
                        createSession(in: workspace.id)
                    } label: {
                        Label(workspace.displayTitle, systemImage: "folder")
                    }
                }
                Divider()
                Button {
                    createSession()
                } label: {
                    Label("不指定工作区", systemImage: "tray")
                }
            } label: {
                Label("新建会话", systemImage: "square.and.pencil")
            }
        }
    }

    private var menu: some View {
        Menu {
            newSessionMenu
            Button {
                Task {
                    await session.refresh()
                    await session.refreshWorkspace()
                }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            Button {
                Task { await session.connectIfNeeded() }
            } label: {
                Label("重新连接", systemImage: "antenna.radiowaves.left.and.right")
            }
            Button {
                hostRenameText = currentHost.name ?? ""
                isRenamingHost = true
            } label: {
                Label("备注主机名", systemImage: "pencil")
            }
            Divider()
            NavigationLink(value: AppRoute.settings(host)) {
                Label("主机设置", systemImage: "gearshape")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(DshFont.body)
                .frame(minWidth: DshMetrics.hitTarget, minHeight: DshMetrics.hitTarget)
        }
        .accessibilityLabel("更多操作")
    }

    // MARK: Derived

    /// The store's current copy of this host. The screen is pushed with a `HostRef`
    /// value, so without this a remark would not show until the screen was left and
    /// opened again.
    private var currentHost: HostRef {
        store.hosts.first(where: { $0.id == host.id }) ?? host
    }

    private func commitHostRename() {
        let name = hostRenameText.trimmingCharacters(in: .whitespacesAndNewlines)
        // An empty name used to return silently: the alert closed and nothing
        // happened, so the user could not tell what they had done wrong.
        guard !name.isEmpty else {
            actionErrorMessage = "主机名不能为空。"
            return
        }
        Task {
            do {
                try await store.rename(host, to: name)
            } catch {
                actionErrorMessage = DshError.normalize(error).userMessage
            }
        }
    }

    /// The grouped list DSH shows: one section per workspace in the Host's order,
    /// then the ungrouped bucket. Until the first `workspace/follow` baseline
    /// arrives — and on a Host without the workspace API — everything sits in one
    /// flat "会话" section, which is exactly the old behaviour.
    private var groups: [SessionGroup] {
        let snapshot = session.workspace
        guard !snapshot.isEmpty else {
            let summaries = Dictionary(session.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let ids = SessionGrouping.orderedIds(
                members: SessionGrouping.byRecency(session.sessions.map(\.id), summaries: summaries),
                summaries: summaries,
                snapshot: snapshot,
                includeArchived: showArchived)
            let rows = ids.compactMap { summaries[$0] }
            return rows.isEmpty
                ? []
                : [SessionGroup(id: "flat", title: "会话", path: nil, isUngrouped: true, sessions: rows)]
        }
        return SessionGrouping.groups(
            sessions: session.sessions,
            snapshot: snapshot,
            includeArchived: showArchived)
    }

    /// Archived sessions the registry knows about; `session/list` has no flag.
    private var archivedCount: Int {
        session.workspace.archivedSessionIds.count
    }

    private var groupingSummary: String {
        let workspaces = session.workspace.workspaces.count
        if workspaces == 0 { return "共 \(session.sessions.count) 个" }
        return "\(workspaces) 个工作区 · 共 \(session.sessions.count) 个"
    }

    /// One section header: fold toggle, title, count, backing directory and a
    /// shortcut to start a session in that workspace.
    private func groupHeader(_ group: SessionGroup) -> some View {
        let collapsed = collapsedGroups.contains(group.id)
        return HStack(spacing: DshSpacing.s) {
            Button {
                toggleCollapsed(group.id)
            } label: {
                HStack(spacing: DshSpacing.xs) {
                    Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                        .font(DshFont.caption2)
                        .foregroundColor(DshColor.textTertiary)
                        .frame(width: 12)
                    Image(systemName: group.isUngrouped ? "tray" : "folder")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                    Text(group.title)
                        .font(DshFont.footnote.weight(.semibold))
                        .foregroundColor(DshColor.text)
                        .lineLimit(1)
                    CountBadge(count: group.sessions.count)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(group.title)，\(group.sessions.count) 个会话")
            .accessibilityHint(collapsed ? "展开分组" : "收起分组")

            Spacer(minLength: 0)

            if !group.isUngrouped {
                Button {
                    createSession(in: group.id)
                } label: {
                    Image(systemName: "plus")
                        .font(DshFont.caption)
                        .frame(minWidth: DshMetrics.hitTarget, minHeight: 32)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("在 \(group.title) 新建会话")
            }
        }
        .padding(.horizontal, DshSpacing.l)
        .padding(.vertical, DshSpacing.xs)
        .background(DshColor.groupedCanvas)
    }

    private func toggleCollapsed(_ id: String) {
        if collapsedGroups.contains(id) {
            collapsedGroups.remove(id)
        } else {
            collapsedGroups.insert(id)
        }
    }

    private static func collapseKey(_ host: HostRef) -> String {
        "iosAccess.collapsedGroups.\(host.id)"
    }

    private static func loadCollapsed(host: HostRef) -> Set<String> {
        let raw = UserDefaults.standard.string(forKey: collapseKey(host)) ?? ""
        return Set(raw.split(separator: "\n").map(String.init))
    }

    private static func saveCollapsed(_ value: Set<String>, host: HostRef) {
        UserDefaults.standard.set(value.sorted().joined(separator: "\n"), forKey: collapseKey(host))
    }

    // MARK: Actions

    private func createSession(in workspaceId: String? = nil) {
        guard !isCreating else { return }
        isCreating = true
        Task {
            do {
                let created = try await session.createSession(in: workspaceId)
                isCreating = false
                await session.refresh()
                // The Host appends the new session to the workspace's sessionIds;
                // reopening the stream picks that up immediately.
                await session.refreshWorkspace()
                createdSessionId = created.id
            } catch let error as DshError {
                isCreating = false
                actionErrorMessage = error.userMessage
            } catch {
                isCreating = false
                actionErrorMessage = error.localizedDescription
            }
        }
    }

    /// Pin or unpin a row; the pin set is global and leads every section.
    private func togglePin(_ item: SessionSummary, pinned: Bool) {
        Task {
            do {
                try await session.setPinned(item.id, pinned: pinned)
            } catch let error as DshError {
                actionErrorMessage = error.userMessage
            } catch {
                actionErrorMessage = error.localizedDescription
            }
        }
    }

    /// Restore an archived session to its section.
    private func restoreSession(_ item: SessionSummary) {
        Task {
            do {
                try await session.unarchiveSession(item.id)
                await session.refresh()
            } catch let error as DshError {
                actionErrorMessage = error.userMessage
            } catch {
                actionErrorMessage = error.localizedDescription
            }
        }
    }

    private func beginRename(_ item: SessionSummary) {
        renamingSession = item
        renameText = item.title ?? ""
    }

    private func commitRename() {
        guard let item = renamingSession else { return }
        let newTitle = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        // Validate before clearing the pending session: clearing it first closed the
        // rename alert with no feedback when the title was empty.
        guard !newTitle.isEmpty else {
            actionErrorMessage = "会话名不能为空。"
            return
        }
        renamingSession = nil
        Task {
            do {
                try await session.renameSession(item.id, to: newTitle)
                await session.refresh()
            } catch let error as DshError {
                actionErrorMessage = error.userMessage
            } catch {
                actionErrorMessage = error.localizedDescription
            }
        }
    }

    private func commitArchive() {
        guard let item = archivingSession else { return }
        archivingSession = nil
        Task {
            do {
                // A session with running work is refused unless the archive also
                // stops it, and the confirmation dialog says so.
                try await session.archiveSession(item.id, stopActivity: item.running)
                await session.refresh()
            } catch let error as DshError {
                actionErrorMessage = error.userMessage
            } catch {
                actionErrorMessage = error.localizedDescription
            }
        }
    }

    /// Swipes follow the registry: pin/unpin, and archive or restore.
    private func swipeActions(for item: SessionSummary) -> [SwipeAction] {
        let pinned = session.workspace.isPinned(item.id)
        let archived = session.workspace.isArchived(item.id)
        var actions: [SwipeAction] = [
            SwipeAction(title: "重命名", systemImage: "pencil", tint: DshColor.neutral) {
                beginRename(item)
            },
            SwipeAction(
                title: pinned ? "取消置顶" : "置顶",
                systemImage: pinned ? "pin.slash" : "pin",
                tint: DshColor.accent
            ) {
                togglePin(item, pinned: !pinned)
            },
        ]
        if archived {
            actions.append(SwipeAction(title: "取消归档", systemImage: "archivebox.fill", tint: DshColor.success) {
                restoreSession(item)
            })
        } else {
            actions.append(SwipeAction(title: "归档", systemImage: "archivebox", tint: DshColor.warning) {
                archivingSession = item
            })
        }
        actions.append(SwipeAction(title: "删除", systemImage: "trash", tint: DshColor.danger) {
            deletingSession = item
        })
        return actions
    }

    private func commitDelete() {
        guard let item = deletingSession else { return }
        deletingSession = nil
        Task {
            do {
                try await session.deleteSession(item.id)
                await session.refresh()
            } catch let error as DshError {
                actionErrorMessage = error.userMessage
            } catch {
                actionErrorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Bindings

    private var createdSessionBinding: Binding<Bool> {
        Binding(
            get: { createdSessionId != nil },
            set: { if !$0 { createdSessionId = nil } }
        )
    }

    private var renamingBinding: Binding<Bool> {
        Binding(
            get: { renamingSession != nil },
            set: { if !$0 { renamingSession = nil } }
        )
    }

    private var archivingBinding: Binding<Bool> {
        Binding(
            get: { archivingSession != nil },
            set: { if !$0 { archivingSession = nil } }
        )
    }

    private var deletingBinding: Binding<Bool> {
        Binding(
            get: { deletingSession != nil },
            set: { if !$0 { deletingSession = nil } }
        )
    }

    private var actionErrorBinding: Binding<Bool> {
        Binding(
            get: { actionErrorMessage != nil },
            set: { if !$0 { actionErrorMessage = nil } }
        )
    }
}

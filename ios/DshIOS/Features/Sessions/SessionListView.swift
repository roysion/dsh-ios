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
            Image(systemName: session.running ? "bolt.horizontal.circle.fill" : "bubble.left.and.text.bubble.right")
                .font(DshFont.body)
                .foregroundColor(session.running ? DshColor.busy : DshColor.textTertiary)
                .frame(width: 26)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(DshFont.body)
                    .foregroundColor(DshColor.text)
                    .lineLimit(2)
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
                    if session.archived {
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
    @State private var renamingSession: SessionSummary?
    @State private var renameText = ""
    @State private var deletingSession: SessionSummary?
    @State private var archivingSession: SessionSummary?
    @State private var createdSessionId: String?
    @State private var isCreating = false
    @State private var actionErrorMessage: String?

    init(host: HostRef, store: HostStore) {
        self.host = host
        self.store = store
        _session = StateObject(wrappedValue: store.session(for: host))
    }

    var body: some View {
        content
            .navigationTitle(host.displayName)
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
                await session.connectIfNeeded()
                await session.refresh()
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
            .confirmationDialog("归档会话？", isPresented: archivingBinding, titleVisibility: .visible) {
                Button("归档") { commitArchive() }
                Button("取消", role: .cancel) { archivingSession = nil }
            } message: {
                Text("归档后会话仍在主机上，可通过「显示已归档」找回。")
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
                LazyVStack(alignment: .leading, spacing: 0) {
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
                        ForEach(visibleSessions) { item in
                            sessionRow(item)
                            Divider()
                                .overlay(DshColor.hairline)
                                .padding(.leading, DshSpacing.l)
                        }
                    }
                }
                .padding(.bottom, DshSpacing.xxl)
            }
            .animation(.easeOut(duration: DshMotion.standard), value: visibleSessions.map(\.id))
        }
    }

    private var listHeader: some View {
        HStack(alignment: .center, spacing: DshSpacing.s) {
            SectionHeader(
                title: "会话",
                detail: "共 \(session.sessions.count) 个"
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
                SessionRowView(session: item)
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
                if !item.archived {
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

    private var menu: some View {
        Menu {
            Button {
                createSession()
            } label: {
                Label("新建会话", systemImage: "square.and.pencil")
            }
            Button {
                Task { await session.refresh() }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            Button {
                Task { await session.connectIfNeeded() }
            } label: {
                Label("重新连接", systemImage: "antenna.radiowaves.left.and.right")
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

    private var visibleSessions: [SessionSummary] {
        let filtered = showArchived ? session.sessions : session.sessions.filter { !$0.archived }
        return filtered.sorted { lhs, rhs in
            (lhs.updatedAt ?? .distantPast) > (rhs.updatedAt ?? .distantPast)
        }
    }

    private var archivedCount: Int {
        session.sessions.filter(\.archived).count
    }

    // MARK: Actions

    private func createSession() {
        guard !isCreating else { return }
        isCreating = true
        Task {
            do {
                let created = try await session.createSession()
                isCreating = false
                await session.refresh()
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

    private func beginRename(_ item: SessionSummary) {
        renamingSession = item
        renameText = item.title ?? ""
    }

    private func commitRename() {
        guard let item = renamingSession else { return }
        let newTitle = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingSession = nil
        guard !newTitle.isEmpty else { return }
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
                try await session.archiveSession(item.id)
                await session.refresh()
            } catch let error as DshError {
                actionErrorMessage = error.userMessage
            } catch {
                actionErrorMessage = error.localizedDescription
            }
        }
    }

    /// Archive is offered only for live sessions: rc.2 has no un-archive call,
    /// so once archived the row keeps rename/delete.
    private func swipeActions(for item: SessionSummary) -> [SwipeAction] {
        var actions: [SwipeAction] = [
            SwipeAction(title: "重命名", systemImage: "pencil", tint: DshColor.neutral) {
                beginRename(item)
            }
        ]
        if !item.archived {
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


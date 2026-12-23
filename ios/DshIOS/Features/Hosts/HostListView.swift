// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The host list: every host the user ever paired, with live state.
// There is no cap on this list — `store.hosts` is rendered in full by a
// `LazyVStack`, which only materialises visible rows.

import SwiftUI

// MARK: - Host presentation

extension HostRef {
    /// A human name: the user's label, else the host part of the origin.
    var displayName: String {
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        if let host = URL(string: id)?.host, !host.isEmpty {
            return host
        }
        return id
    }
}

extension HostStatus {
    /// "在线" / "重连中…" / "离线 · 5 分钟前" / "需配对".
    var stateLabel: String {
        switch state {
        case .connected:
            return "在线"
        case .connecting:
            return "连接中…"
        case .reconnecting:
            return "重连中…"
        case .offline:
            if let lastSeen {
                return "离线 · \(RelativeTime.short(lastSeen))"
            }
            return "离线"
        case .unauthorized:
            return "需配对"
        case .idle:
            return online ? "在线" : "未连接"
        }
    }

    var stateTone: Color {
        switch state {
        case .connected:
            return DshColor.online
        case .connecting, .reconnecting:
            return DshColor.busy
        case .unauthorized:
            return DshColor.danger
        case .offline, .idle:
            return DshColor.offline
        }
    }

    /// Spoken state for VoiceOver, with the absolute time when offline.
    var accessibilityState: String {
        switch state {
        case .connected: return "在线"
        case .connecting: return "正在连接"
        case .reconnecting: return "正在重新连接"
        case .offline:
            if let lastSeen { return "离线，最后在线 \(RelativeTime.spoken(lastSeen))" }
            return "离线"
        case .unauthorized: return "需要配对"
        case .idle: return online ? "在线" : "未连接"
        }
    }
}

// MARK: - Host row

struct HostRowView: View {
    let host: HostRef
    let status: HostStatus

    var body: some View {
        HStack(alignment: .center, spacing: DshSpacing.m) {
            StatusDot(tone: status.stateTone, size: 10)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: DshSpacing.xs) {
                    Text(host.displayName)
                        .font(DshFont.bodyEmphasized)
                        .foregroundColor(DshColor.text)
                        // At accessibility text sizes one line leaves a few glyphs,
                        // and the origin below is truncated in the middle, so two
                        // hosts on one LAN become indistinguishable.
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if status.keyChanged {
                        DshBadge(text: "身份已变化", tone: DshColor.danger, filled: true)
                    }
                    if host.kind == .manual && status.state == .unauthorized {
                        DshBadge(text: "待配对", tone: DshColor.warning)
                    }
                }

                Text(host.id)
                    .font(DshFont.monoCaption)
                    .foregroundColor(DshColor.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: DshSpacing.xs) {
                    Text(status.stateLabel)
                        .font(DshFont.caption)
                        .foregroundColor(status.stateTone)
                    if let version = status.version, !version.isEmpty {
                        Text("·")
                            .font(DshFont.caption)
                            .foregroundColor(DshColor.textTertiary)
                        Text(version)
                            .font(DshFont.monoCaption2)
                            .foregroundColor(DshColor.textTertiary)
                    }
                }
            }

            Spacer(minLength: DshSpacing.s)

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

// MARK: - Host list

struct HostListView: View {
    @Binding var path: NavigationPath

    @EnvironmentObject private var store: HostStore
    @EnvironmentObject private var router: AppRouter

    @State private var search = ""
    @State private var renamingHost: HostRef?
    @State private var renameText = ""
    @State private var deletingHost: HostRef?
    @State private var keyChangeHost: HostRef?
    @State private var actionErrorMessage: String?
    @State private var showsGeneralSettings = false
    @State private var isCheckingUpdates = false
    @State private var updateCheckMessage: String?

    var body: some View {
        content
            .navigationTitle("主机")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $search, prompt: "搜索名称或地址")
            .refreshable {
                await store.refreshAll()
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    HStack(spacing: DshSpacing.xs) {
                        Button {
                            showsGeneralSettings = true
                        } label: {
                            Image(systemName: "gearshape")
                                .frame(minWidth: DshMetrics.hitTarget, minHeight: DshMetrics.hitTarget)
                        }
                        .accessibilityLabel("设置")
                        .accessibilityHint("外观、思考过程、诊断与更新")

                        // The version sits next to the gear and is itself the
                        // update button: tapping it asks GitHub for a newer release.
                        Button {
                            checkForUpdates()
                        } label: {
                            if isCheckingUpdates {
                                ProgressView().scaleEffect(0.7)
                            } else {
                                Text("v\(RunningVersion.current.short)")
                                    .font(DshFont.monoCaption2)
                                    .foregroundColor(DshColor.textSecondary)
                            }
                        }
                        .accessibilityLabel("当前版本 \(RunningVersion.current.displayText)，点按检查更新")
                        // No `.alert` here: a toolbar lives in its own render
                        // layer, so an alert attached to a ToolbarItem button
                        // silently fails to present on several iOS versions.
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    addMenu
                }
            }
            .sheet(isPresented: $showsGeneralSettings) {
                GeneralSettingsView()
            }
            .alert("重命名主机", isPresented: renamingBinding) {
                TextField("主机名称", text: $renameText)
                Button("取消", role: .cancel) { renamingHost = nil }
                Button("保存") { commitRename() }
            } message: {
                Text("给这台主机起一个容易分辨的名字。")
            }
            .confirmationDialog("删除主机？", isPresented: deletingBinding, titleVisibility: .visible) {
                Button("删除", role: .destructive) { commitDelete() }
                Button("取消", role: .cancel) { deletingHost = nil }
            } message: {
                Text("会从本机移除该主机的地址和配对凭据，主机上的记录不受影响。")
            }
            .alert("主机身份已变化", isPresented: keyChangeBinding) {
                Button("重新配对") {
                    if let host = keyChangeHost {
                        router.startPairing(.manual, prefillOrigin: URL(string: host.id))
                    }
                    keyChangeHost = nil
                }
                Button("取消", role: .cancel) { keyChangeHost = nil }
            } message: {
                Text("该主机的实例标识与上次配对时不同。可能是 DSH 重装、状态目录被移动，也可能不是同一台机器。确认是你自己的主机后再重新配对。")
            }
            .alert("操作失败", isPresented: actionErrorBinding) {
                Button("好", role: .cancel) { actionErrorMessage = nil }
            } message: {
                Text(actionErrorMessage ?? "")
            }
            // Attached at the body top level (not inside the toolbar) so the
            // alert reliably presents above the whole navigation stack.
            .alert("更新检查", isPresented: updateCheckBinding) {
                Button("好", role: .cancel) { updateCheckMessage = nil }
            } message: {
                Text(updateCheckMessage ?? "")
            }
    }

    private var updateCheckBinding: Binding<Bool> {
        Binding(
            get: { updateCheckMessage != nil },
            set: { presented in if !presented { updateCheckMessage = nil } }
        )
    }

    /// The version label is the update button: one request, and the answer in words.
    private func checkForUpdates() {
        guard !isCheckingUpdates else { return }
        isCheckingUpdates = true
        updateCheckMessage = nil
        Task {
            // Reset the flag on every exit path (return, throw, cancellation);
            // otherwise the button would stay disabled forever if the Task died early.
            defer { isCheckingUpdates = false }
            let coordinator = UpdateCoordinator.shared
            await coordinator.checkNow()
            switch coordinator.bannerKind {
            case .available, .downloading, .ready:
                if let release = coordinator.release {
                    updateCheckMessage = "发现新版本 \(release.versionText)，更新卡片已显示在屏幕上方。"
                } else {
                    updateCheckMessage = "发现新版本，更新卡片已显示在屏幕上方。"
                }
            case .failed:
                updateCheckMessage = coordinator.failureMessage ?? "检查更新失败，请稍后再试。"
            case .hidden:
                updateCheckMessage = "已是最新版本 \(RunningVersion.current.displayText)。"
            }
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if store.hosts.isEmpty {
            if store.isBusy {
                ScrollView {
                    VStack(spacing: DshSpacing.l) {
                        ForEach(0..<4, id: \.self) { _ in
                            SkeletonRow(lines: 3)
                                .padding(.horizontal, DshSpacing.l)
                        }
                    }
                    .padding(.top, DshSpacing.l)
                }
            } else if let error = store.lastError {
                ScrollView {
                    ErrorStateView(error: error, onRetry: {
                        Task { await store.refreshAll() }
                    })
                    .padding(.top, DshSpacing.xxl)
                }
            } else {
                emptyState
            }
        } else {
            hostList
        }
    }

    private var emptyState: some View {
        ScrollView {
            EmptyStateView(
                systemImage: "desktopcomputer",
                title: "还没有主机",
                message: "在运行 DSH 的电脑上打开配对面板，用手机扫描二维码即可连接。也可以手动填写地址和配对码。"
            ) {
                Button {
                    router.startPairing(.scan)
                } label: {
                    Label("扫码配对", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    router.startPairing(.manual)
                } label: {
                    Label("手动添加", systemImage: "keyboard")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            .padding(.top, DshSpacing.xxl)
        }
    }

    private var hostList: some View {
        ScrollView {
            // No cap: every host is rendered; the stack is lazy so long lists
            // stay cheap.
            LazyVStack(alignment: .leading, spacing: 0) {
                if let error = store.lastError {
                    ErrorBanner(error: error, onRetry: {
                        Task { await store.refreshAll() }
                    }, onDismiss: {
                        store.lastError = nil
                    })
                    .padding(.horizontal, DshSpacing.l)
                    .padding(.vertical, DshSpacing.s)
                }

                if filteredHosts.isEmpty {
                    EmptyStateView(
                        systemImage: "magnifyingglass",
                        title: "没有匹配的主机",
                        message: "换个关键词试试，或清除搜索。"
                    )
                    .padding(.top, DshSpacing.xxl)
                } else {
                    ForEach(filteredHosts, id: \.self) { host in
                        // Resolve the live status once per row/frame; the row
                        // body previously called `store.status(for:)` twice.
                        let status = store.status(for: host)
                        hostRow(host, status: status)
                            .accessibilityElement(children: .contain)
                        Divider()
                            .overlay(DshColor.hairline)
                            .padding(.leading, DshSpacing.l)
                    }
                }
            }
            .padding(.bottom, DshSpacing.xxl)
        }
    }

    private func hostRow(_ host: HostRef, status: HostStatus) -> some View {
        SwipeActionsRow(actions: [
            SwipeAction(title: "重命名", systemImage: "pencil", tint: DshColor.neutral) {
                beginRename(host)
            },
            SwipeAction(title: "删除", systemImage: "trash", tint: DshColor.danger) {
                deletingHost = host
            }
        ]) {
            HostRowView(host: host, status: status)
                .dshAccessibilityRow(
                    label: host.displayName,
                    hint: "打开会话列表",
                    value: "\(status.accessibilityState)，\(host.id)"
                )
                .accessibilityAddTraits(.isButton)
                .onTapGesture { open(host) }
                .contextMenu {
                    Button {
                        beginRename(host)
                    } label: {
                        Label("重命名", systemImage: "pencil")
                    }
                    Button {
                        path.append(AppRoute.settings(host))
                    } label: {
                        Label("设置", systemImage: "gearshape")
                    }
                    Button {
                        Task { await store.connect(host) }
                    } label: {
                        Label("重新连接", systemImage: "arrow.clockwise")
                    }
                    Divider()
                    Button(role: .destructive) {
                        deletingHost = host
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
        }
    }

    private var addMenu: some View {
        Menu {
            Button {
                router.startPairing(.scan)
            } label: {
                Label("扫码配对", systemImage: "qrcode.viewfinder")
            }
            Button {
                router.startPairing(.paste)
            } label: {
                Label("粘贴配对链接", systemImage: "doc.on.clipboard")
            }
            Button {
                router.startPairing(.manual)
            } label: {
                Label("手动添加地址", systemImage: "keyboard")
            }
        } label: {
            Image(systemName: "plus")
                .font(DshFont.body)
                .frame(minWidth: DshMetrics.hitTarget, minHeight: DshMetrics.hitTarget)
        }
        .accessibilityLabel("添加主机")
    }

    // MARK: Actions

    private var filteredHosts: [HostRef] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return store.hosts }
        return store.hosts.filter { host in
            host.displayName.lowercased().contains(query) || host.id.lowercased().contains(query)
        }
    }

    private func open(_ host: HostRef) {
        let status = store.status(for: host)
        if status.keyChanged {
            keyChangeHost = host
        } else if status.state == .unauthorized {
            // The device token is gone or was revoked: pairing is the only way back.
            router.startPairing(.manual, prefillOrigin: URL(string: host.id))
        } else {
            store.setActiveHost(host)
            path.append(AppRoute.sessions(host))
        }
    }

    private func beginRename(_ host: HostRef) {
        renamingHost = host
        renameText = host.name ?? ""
    }

    private func commitRename() {
        guard let host = renamingHost else { return }
        let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingHost = nil
        guard !newName.isEmpty, newName != host.name else { return }
        Task {
            do {
                try await store.rename(host, to: newName)
            } catch {
                actionErrorMessage = (error as? DshError)?.userMessage ?? error.localizedDescription
            }
        }
    }

    private func commitDelete() {
        guard let host = deletingHost else { return }
        deletingHost = nil
        Task {
            do {
                try await store.remove(host)
            } catch {
                actionErrorMessage = (error as? DshError)?.userMessage ?? error.localizedDescription
            }
        }
    }

    // MARK: Presentation bindings

    private var renamingBinding: Binding<Bool> {
        Binding(
            get: { renamingHost != nil },
            set: { if !$0 { renamingHost = nil } }
        )
    }

    private var deletingBinding: Binding<Bool> {
        Binding(
            get: { deletingHost != nil },
            set: { if !$0 { deletingHost = nil } }
        )
    }

    private var keyChangeBinding: Binding<Bool> {
        Binding(
            get: { keyChangeHost != nil },
            set: { if !$0 { keyChangeHost = nil } }
        )
    }

    private var actionErrorBinding: Binding<Bool> {
        Binding(
            get: { actionErrorMessage != nil },
            set: { if !$0 { actionErrorMessage = nil } }
        )
    }
}

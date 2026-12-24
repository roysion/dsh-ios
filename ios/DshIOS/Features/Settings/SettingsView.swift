// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Settings: per-host connection, identity and model configuration plus the
// app-level appearance choice, the redacted diagnostics export, the "about"
// block and the two destructive exits (revoke this device, forget this host).
//
// Why one screen instead of a host page and an app page: this app has exactly
// one job on one host at a time. Everything that is *about that host* reads as a
// property of the connection the user is already looking at, and the two
// genuinely app-wide things (appearance, the diagnostics bundle) sit next to
// them rather than behind a second-level menu nobody opens.
//
// Two honest limitations are surfaced instead of hidden:
//
// * **Notifications are not implemented.** v1 has no push channel (APNs needs a
//   paid account, and the client is built for free self-signing), so approvals
//   and questions are handled on the front-facing card. The row says so.
// * **A pairing link cannot be minted here.** Pairing links carry a one-time
//   token that only the host can create (`/api/ios-access/pairing/open` is
//   loopback-only by contract), so this screen copies the *deep-link template*
//   with the origin and instance id filled in, and offers a real "pair again"
//   flow on top of it.
//
// The default model is a client preference: rc.2's `session/selectModel` is
// per-session and the settings document may be read-only, so the choice is
// stored in `UserDefaults` per host and applied by `ChatView` only when a
// session arrives without a restored selection. No host state is written.

import SwiftUI
import UIKit

// MARK: - Default model preference

/// The app-level default model, per host (see the file comment above).
enum DefaultModelPreference {
    private static let prefix = "chat.defaultModel."

    static func key(hostId: String) -> String {
        prefix + hostId
    }

    static func load(hostId: String) -> ModelSelection? {
        guard let data = UserDefaults.standard.data(forKey: key(hostId: hostId)) else { return nil }
        return try? JSONDecoder().decode(ModelSelection.self, from: data)
    }

    static func save(_ selection: ModelSelection?, hostId: String) {
        let defaults = UserDefaults.standard
        guard let selection, let data = try? JSONEncoder().encode(selection) else {
            defaults.removeObject(forKey: key(hostId: hostId))
            return
        }
        defaults.set(data, forKey: key(hostId: hostId))
    }
}

/// Display preferences both the Settings screen and the chat read.
///
/// A reasoning block is the model's own scratchpad: useful while debugging, noise
/// for a normal conversation, so it is a client-side choice. The Host still sends
/// it — this only decides whether the app renders it.
enum ChatDisplayPreference {
    static let showsReasoningKey = "chat.showsReasoning"
}

// MARK: - Screen

@MainActor
struct SettingsView: View {
    let host: HostRef
    @ObservedObject var store: HostStore

    @EnvironmentObject private var router: AppRouter
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw: String = AppearanceMode.system.rawValue
    @AppStorage(ChatDisplayPreference.showsReasoningKey) private var showsReasoning = true

    // Remote state, loaded together and refreshed as a unit.
    @State private var catalog: ModelCatalog?
    @State private var providers: [ProviderSummary] = []
    @State private var configurableProviders: [ConfigurableProvider] = []
    @State private var settingsDescription: SettingsDescription?
    @State private var health: HostHealth?

    @State private var defaultSelection: ModelSelection?
    @State private var loadFailure: DshError?
    @State private var actionMessage: String?
    @State private var actionMessageIsError = false
    @State private var copiedField: String?
    /// The exported report file, driving the share sheet.
    @State private var reportShare: ShareItem?

    @State private var isLoading = false
    @State private var isConnecting = false
    @State private var isRevoking = false
    @State private var didLoad = false

    @State private var confirmRevoke = false
    @State private var confirmRemove = false
    @State private var confirmClearLog = false

    // MARK: Body

    var body: some View {
        Form {
            loadFailureSection
            connectionSection
            identitySection
            modelsSection
            appearanceSection
            diagnosticsSection
            // GitHub-Release update flow: check, download with progress, share to
            // the signing app. Shared instance with the banner shown by the app root.
            UpdateSettingsSection()
            aboutSection
            destructiveSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load(force: false) }
        .refreshable { await load(force: true) }
        .onChange(of: defaultSelection) { selection in
            // Written immediately: the preference belongs to the app, not to a
            // draft of this screen.
            DefaultModelPreference.save(selection, hostId: host.id)
        }
        .alert(actionMessageIsError ? "操作失败" : "提示", isPresented: actionMessageBinding) {
            Button("好", role: .cancel) { actionMessage = nil }
        } message: {
            Text(actionMessage ?? "")
        }
        .confirmationDialog("吊销本设备？", isPresented: $confirmRevoke, titleVisibility: .visible) {
            Button("吊销", role: .destructive) { revokeDevice() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("主机会立刻注销本设备的令牌。之后要重新配对才能继续使用这台主机。")
        }
        .confirmationDialog("删除这台主机？", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("删除", role: .destructive) { removeHost() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会从本机移除该主机的地址和配对凭据。主机上的记录、会话和设备登记都不受影响。")
        }
        .confirmationDialog("清空诊断日志？", isPresented: $confirmClearLog, titleVisibility: .visible) {
            Button("清空", role: .destructive) { clearDiagnostics() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只清空本机内存里的日志缓冲，不影响主机。")
        }
    }

    // MARK: Sections

    @ViewBuilder
    private var loadFailureSection: some View {
        if let loadFailure {
            Section {
                ErrorBanner(error: loadFailure, onRetry: {
                    Task { await load(force: true) }
                }, onDismiss: {
                    self.loadFailure = nil
                })
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
        }
    }

    private var connectionSection: some View {
        Section {
            if status.keyChanged {
                HStack(alignment: .top, spacing: DshSpacing.s) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.warning)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("主机身份已变化")
                            .font(DshFont.subheadlineEmphasized)
                            .foregroundColor(DshColor.text)
                        Text("实例标识与配对时不同。可能是 DSH 重装、状态目录被移动，也可能不是同一台机器。确认后再继续使用。")
                            .font(DshFont.caption)
                            .foregroundColor(DshColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("主机身份已变化，实例标识与配对时不同")
            }

            if let origin = originURL {
                KeyValueRow(label: "主机地址", value: origin.absoluteString, monospaced: true, selectable: true)
            }
            if let instanceId = instanceIdentifier {
                KeyValueRow(label: "实例标识", value: instanceId, monospaced: true, selectable: true)
            }

            HStack(spacing: DshSpacing.s) {
                StatusDot(tone: status.stateTone, size: 9)
                Text(status.stateLabel)
                    .font(DshFont.body)
                    .foregroundColor(DshColor.text)
                Spacer(minLength: 0)
                if status.state == .connected, let version = health?.version, !version.isEmpty {
                    Text(version)
                        .font(DshFont.monoCaption2)
                        .foregroundColor(DshColor.textTertiary)
                } else if let lastSeen = status.lastSeen {
                    Text(RelativeTime.short(lastSeen))
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textTertiary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("主机状态：\(status.accessibilityState)")

            KeyValueRow(label: "协议版本", value: protocolVersion, monospaced: true)

            Button {
                reconnect()
            } label: {
                HStack(spacing: DshSpacing.s) {
                    Label("重新连接", systemImage: "arrow.clockwise")
                    Spacer(minLength: 0)
                    if isConnecting {
                        ProgressView().scaleEffect(0.8)
                    }
                }
                .contentShape(Rectangle())
            }
            .disabled(isConnecting)

            Button {
                Task { await load(force: true) }
            } label: {
                HStack(spacing: DshSpacing.s) {
                    Label("刷新主机信息", systemImage: "arrow.triangle.2.circlepath")
                    Spacer(minLength: 0)
                    if isLoading {
                        ProgressView().scaleEffect(0.8)
                    }
                }
                .contentShape(Rectangle())
            }
            .disabled(isLoading)
        } header: {
            sectionHeader("连接", detail: status.stateLabel)
        } footer: {
            Text("地址、实例标识与协议版本来自配对时写入的设备凭据，用于判断连的是不是同一台主机。")
        }
    }

    private var identitySection: some View {
        Section {
            if let credential {
                KeyValueRow(label: "设备名称", value: credential.label)
                KeyValueRow(label: "设备 ID", value: credential.deviceId, monospaced: true, selectable: true)
            }
            if let fingerprint {
                HStack(alignment: .top, spacing: DshSpacing.s) {
                    KeyValueRow(label: "身份指纹", value: fingerprint, monospaced: true, selectable: true)
                    Button {
                        copy(fingerprint, field: "fingerprint")
                    } label: {
                        Image(systemName: copiedField == "fingerprint" ? "checkmark" : "doc.on.doc")
                            .font(DshFont.caption)
                            .foregroundColor(DshColor.textSecondary)
                            .frame(width: DshMetrics.hitTarget, height: DshMetrics.hitTarget)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("复制身份指纹")
                }
            }

            Button {
                router.startPairing(.manual, prefillOrigin: originURL)
            } label: {
                Label("重新配对这台主机", systemImage: "qrcode")
                    .contentShape(Rectangle())
            }

            Button(role: .destructive) {
                confirmRevoke = true
            } label: {
                HStack(spacing: DshSpacing.s) {
                    Label("吊销本设备", systemImage: "key.slash")
                    Spacer(minLength: 0)
                    if isRevoking {
                        ProgressView().scaleEffect(0.8)
                    }
                }
                .contentShape(Rectangle())
            }
            .disabled(isRevoking)
        } header: {
            sectionHeader("本机身份")
        } footer: {
            Text("指纹是实例标识与设备 ID 的短摘要，用于确认真机没变。吊销只影响这一台设备，其它已配对设备不受影响。")
        }
    }

    private var modelsSection: some View {
        Section {
            NavigationLink {
                ModelSettingsView(
                    groups: catalog?.groups ?? [],
                    failures: catalog?.failures ?? [:],
                    hostDefault: catalog?.defaultSelection,
                    selection: $defaultSelection
                )
            } label: {
                HStack(spacing: DshSpacing.s) {
                    Label("默认模型", systemImage: "cpu")
                    Spacer(minLength: 0)
                    Text(defaultSelectionLabel)
                        .font(DshFont.footnote)
                        .foregroundColor(DshColor.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .disabled(catalog == nil)

            if let hostDefault = catalog?.defaultSelection {
                KeyValueRow(label: "主机默认", value: describe(hostDefault), monospaced: true)
            }

            if configurableProviders.isEmpty {
                if providers.isEmpty {
                    Text(isLoading ? "正在读取模型渠道…" : "这台主机没有报告模型渠道。")
                        .font(DshFont.footnote)
                        .foregroundColor(DshColor.textSecondary)
                } else {
                    ForEach(providers) { provider in
                        providerRow(name: provider.name, configured: true, registered: true)
                    }
                }
            } else {
                ForEach(configurableProviders) { provider in
                    providerRow(name: provider.name, configured: provider.configured, registered: provider.registered)
                }
            }

            if let failures = catalog?.failures, !failures.isEmpty {
                ForEach(failures.keys.sorted(), id: \.self) { provider in
                    HStack(alignment: .top, spacing: DshSpacing.s) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(DshFont.caption)
                            .foregroundColor(DshColor.warning)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(provider)
                                .font(DshFont.monoCaption)
                                .foregroundColor(DshColor.text)
                            Text(failures[provider] ?? "")
                                .font(DshFont.caption)
                                .foregroundColor(DshColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        } header: {
            sectionHeader("模型", detail: catalog.map { "\($0.groups.count) 组" })
        } footer: {
            Text("默认模型只在会话没有恢复自己的选择时生效；在会话里切换模型仍然优先。推理强度使用模型自带的默认值。")
        }
    }

    private func providerRow(name: String, configured: Bool, registered: Bool) -> some View {
        HStack(spacing: DshSpacing.s) {
            Text(name)
                .font(DshFont.body)
                .foregroundColor(DshColor.text)
            Spacer(minLength: 0)
            if !registered {
                DshBadge(text: "未注册", tone: DshColor.textSecondary)
            }
            DshBadge(
                text: configured ? "已配置" : "未配置",
                tone: configured ? DshColor.success : DshColor.warning
            )
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name)，\(configured ? "已配置" : "未配置")\(registered ? "" : "，未注册")")
    }

    private var appearanceSection: some View {
        Section {
            Picker("外观", selection: $appearanceRaw) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.title).tag(mode.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("外观")

            Toggle(isOn: $showsReasoning) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("显示思考过程")
                        .font(DshFont.body)
                        .foregroundColor(DshColor.text)
                    Text("关掉后，助手回复里不再出现可展开的「思考过程」。模型照常思考，只是不显示。")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityLabel("显示思考过程")

            HStack(alignment: .top, spacing: DshSpacing.s) {
                Image(systemName: "bell")
                    .font(DshFont.body)
                    .foregroundColor(DshColor.textTertiary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("设备通知")
                        .font(DshFont.body)
                        .foregroundColor(DshColor.text)
                    Text("未启用：需要主机侧推送通道，v1 不自建 APNs。")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                DshBadge(text: "未启用", tone: DshColor.textSecondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("设备通知，未启用，需要主机侧推送通道")
        } header: {
            sectionHeader("通知与外观")
        } footer: {
            Text("审批和提问会以卡片形式出现在对话里，打开 App 就能就地作答。推送留到有付费开发者账号后再做。")
        }
    }

    private var diagnosticsSection: some View {
        Section {
            HStack(spacing: DshSpacing.s) {
                Label("日志记录", systemImage: "doc.text.magnifyingglass")
                Spacer(minLength: 0)
                Text("\(logEntryCount) 条")
                    .font(DshFont.monoCaption)
                    .foregroundColor(DshColor.textSecondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("日志记录，\(logEntryCount) 条")

            // Exported as a named `.txt` document: a bare string left the sheet to
            // invent a name (Files saved it with no extension at all).
            Button {
                reportShare = DiagnosticsLog.shared.exportFile(
                    host: host,
                    status: status,
                    fingerprint: fingerprint,
                    appVersion: appVersion
                ).map { ShareItem(url: $0, title: "DSH iOS diagnostics") }
            } label: {
                Label("导出诊断报告（.txt）", systemImage: "square.and.arrow.up")
                    .contentShape(Rectangle())
            }
            .sheet(item: $reportShare) { item in
                ShareSheet(activityItems: [item.url])
            }

            Button {
                copy(diagnosticsReport, field: "report")
            } label: {
                Label(copiedField == "report" ? "已复制诊断报告" : "复制诊断报告", systemImage: "doc.on.doc")
                    .contentShape(Rectangle())
            }

            Button {
                copy(pairingLinkTemplate, field: "pairing")
            } label: {
                Label(copiedField == "pairing" ? "已复制配对链接" : "复制配对链接", systemImage: "link")
                    .contentShape(Rectangle())
            }
            .disabled(pairingLinkTemplate == nil)

            Button(role: .destructive) {
                confirmClearLog = true
            } label: {
                Label("清空日志", systemImage: "trash")
                    .contentShape(Rectangle())
            }
        } header: {
            sectionHeader("诊断")
        } footer: {
            Text("诊断报告在写入时就已脱敏：令牌、Bearer 头、dsh1. 配对码和 32 位以上的随机串都会替换成 <redacted>。配对链接里的 k= 是一次性配对码的占位符，需要在主机面板上取到真码后才能使用。")
        }
    }

    private var aboutSection: some View {
        Section {
            KeyValueRow(label: "客户端版本", value: appVersion, monospaced: true)
            KeyValueRow(label: "协议版本", value: protocolVersion, monospaced: true)
            if let hostVersion = health?.version, !hostVersion.isEmpty {
                KeyValueRow(label: "主机 DSH 版本", value: hostVersion, monospaced: true)
            }
            if let name = health?.name, !name.isEmpty {
                KeyValueRow(label: "主机名称", value: name)
            }
            if let settingsDescription {
                HStack(spacing: DshSpacing.s) {
                    Text("主机设置")
                        .font(DshFont.body)
                        .foregroundColor(DshColor.text)
                    Spacer(minLength: 0)
                    DshBadge(
                        text: settingsDescription.writable ? "可写" : "只读",
                        tone: settingsDescription.writable ? DshColor.success : DshColor.textSecondary
                    )
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("主机设置，\(settingsDescription.writable ? "可写" : "只读")")
            }

            Link(destination: Self.projectURL) {
                Label("DeepSeek Harness 项目", systemImage: "safari")
            }

            Link(destination: Self.documentationURL) {
                Label("协议与安装文档", systemImage: "book")
            }
        } header: {
            sectionHeader("关于")
        } footer: {
            Text("原创 SwiftUI 实现，无第三方运行时依赖。协议契约、安装与架构说明随源码发布：docs/CONTRACT.md、docs/INSTALL.md、docs/ARCHITECTURE.md。")
        }
    }

    private var destructiveSection: some View {
        Section {
            Button(role: .destructive) {
                confirmRemove = true
            } label: {
                Label("删除这台主机", systemImage: "trash")
                    .contentShape(Rectangle())
            }
        } header: {
            sectionHeader("移除")
        } footer: {
            Text("只删除本机的地址与凭据。想彻底断开一台设备时，先在主机上吊销它，再删除这里的记录。")
        }
    }

    private func sectionHeader(_ title: String, detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DshSpacing.s) {
            Text(title)
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
            Spacer(minLength: 0)
            if let detail {
                Text(detail)
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.textTertiary)
            }
        }
        .textCase(.uppercase)
        .accessibilityAddTraits(.isHeader)
    }

    // MARK: Loaded state

    /// This project's own repository: the app is signed by whoever builds it, so
    /// the source it came from is the only honest link.
    private static let projectURL = URL(string: "https://github.com/roysion/dsh-ios")
        ?? URL(fileURLWithPath: "/")
    /// The frozen wire contract — what the "协议与安装文档" row actually means.
    private static let documentationURL = URL(string: "https://github.com/roysion/dsh-ios/blob/main/docs/CONTRACT.md")
        ?? URL(fileURLWithPath: "/")

    private var status: HostStatus {
        store.status(for: host)
    }

    private var originURL: URL? {
        store.origin(for: host) ?? URL(string: host.id)
    }

    private var instanceIdentifier: String? {
        store.instanceId(for: host) ?? credential?.instanceId
    }

    private var credential: HostCredential? {
        store.credential(for: host)
    }

    private var fingerprint: String? {
        store.fingerprint(for: host)
    }

    private var protocolVersion: String {
        if let version = health?.protocolVersion, !version.isEmpty { return version }
        return "1"
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "—"
        if let build = info?["CFBundleVersion"] as? String, !build.isEmpty {
            return "\(short) (\(build))"
        }
        return short
    }

    private var defaultSelectionLabel: String {
        if let defaultSelection { return describe(defaultSelection) }
        if let hostDefault = catalog?.defaultSelection { return "跟随主机（\(describe(hostDefault))）" }
        return "未设置"
    }

    private func describe(_ selection: ModelSelection) -> String {
        var parts: [String] = ["\(selection.provider)/\(selection.model)"]
        if let effort = selection.reasoningEffort, !effort.isEmpty {
            parts.append(effort)
        }
        return parts.joined(separator: " · ")
    }

    private var logEntryCount: Int {
        DiagnosticsLog.shared.entries.count
    }

    private var diagnosticsReport: String {
        DiagnosticsLog.shared.export(
            host: host,
            status: status,
            fingerprint: fingerprint,
            appVersion: appVersion
        )
    }

    /// The deep-link template: origin and instance id are real, the one-time
    /// pairing code (`k=`) can only come from the host's pairing panel.
    private var pairingLinkTemplate: String? {
        guard let origin = originURL, let instanceId = instanceIdentifier, !instanceId.isEmpty else { return nil }
        guard let encodedOrigin = Self.base64URL(origin.absoluteString) else { return nil }
        return "dshios://pair?o=\(encodedOrigin)&i=\(instanceId)&k=dsh1.\(instanceId).<一次性配对码>"
    }

    private var actionMessageBinding: Binding<Bool> {
        Binding(
            get: { actionMessage != nil },
            set: { presented in
                if !presented { actionMessage = nil }
            }
        )
    }

    // MARK: Actions

    private func load(force: Bool) async {
        guard !isLoading else { return }
        guard force || !didLoad else { return }
        didLoad = true
        isLoading = true
        // Deferred so a cancelled Task or a hung await cannot strand `isLoading` at
        // true, which would leave every control on this screen disabled for good.
        defer { isLoading = false }
        loadFailure = nil

        defaultSelection = DefaultModelPreference.load(hostId: host.id)

        await store.refreshHealth(host)
        health = store.health(for: host)

        // Read sequentially, but each call fails on its own: one endpoint a Host
        // does not expose used to abort the other three and report the whole screen
        // as broken, leaving an empty model list that looked like "no models".
        var failures: [String] = []
        do {
            catalog = try await store.modelCatalog(host: host)
        } catch {
            failures.append("模型目录：\(DshError.normalize(error).userMessage)")
        }
        do {
            providers = try await store.providers(host: host)
        } catch {
            failures.append("渠道：\(DshError.normalize(error).userMessage)")
        }
        do {
            configurableProviders = try await store.configurableProviders(host: host)
        } catch {
            failures.append("可配置渠道：\(DshError.normalize(error).userMessage)")
        }
        do {
            settingsDescription = try await store.settingsDescription(host: host)
        } catch {
            failures.append("设置说明：\(DshError.normalize(error).userMessage)")
        }
        if !failures.isEmpty {
            loadFailure = DshError(code: "settings/partial", message: failures.joined(separator: "；"))
        }
    }

    private func reconnect() {
        guard !isConnecting else { return }
        isConnecting = true
        actionMessage = nil
        Task {
            await store.connect(host)
            health = store.health(for: host)
            isConnecting = false
            switch status.state {
            case .connected:
                report("已连接。", isError: false)
            case .unauthorized:
                report("这台主机要求重新配对：回到主机列表，重新扫描配对二维码。", isError: true)
            default:
                report("还是连不上。确认手机和主机在同一网络，且主机上的 DSH 正在运行。", isError: true)
            }
        }
    }

    private func revokeDevice() {
        guard !isRevoking else { return }
        isRevoking = true
        Task {
            do {
                try await store.revoke(host)
                report("已吊销本设备。重新使用这台主机需要再配对一次。", isError: false)
            } catch {
                report((error as? DshError)?.userMessage ?? error.localizedDescription, isError: true)
            }
            isRevoking = false
        }
    }

    private func removeHost() {
        Task {
            do {
                try await store.remove(host)
                dismiss()
            } catch {
                report((error as? DshError)?.userMessage ?? error.localizedDescription, isError: true)
            }
        }
    }

    private func clearDiagnostics() {
        DiagnosticsLog.shared.clear()
        report("诊断日志已清空。", isError: false)
    }

    private func report(_ message: String, isError: Bool) {
        actionMessage = message
        actionMessageIsError = isError
    }

    private func copy(_ text: String?, field: String) {
        guard let text, !text.isEmpty else { return }
        UIPasteboard.general.string = text
        copiedField = field
        Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if copiedField == field { copiedField = nil }
        }
    }

    /// base64url without padding, per CONTRACT §1 (`o=<b64url(origin)>`).
    private static func base64URL(_ string: String) -> String? {
        guard let data = string.data(using: .utf8) else { return nil }
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Model picker

/// One host's `models/catalog`, grouped by provider, plus the "follow the host"
/// choice that clears the local preference.
private struct ModelSettingsView: View {
    let groups: [ProviderGroup]
    let failures: [String: String]
    let hostDefault: ModelSelection?
    @Binding var selection: ModelSelection?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                row(
                    title: "跟随主机默认",
                    subtitle: hostDefault.map(describe) ?? "主机没有声明默认模型",
                    selected: selection == nil
                ) {
                    selection = nil
                    dismiss()
                }
            } footer: {
                Text("清除本机的默认模型偏好。会话恢复不到模型时，由主机自己决定。")
            }

            if groups.isEmpty {
                Section {
                    Text("主机没有报告可选模型。")
                        .font(DshFont.footnote)
                        .foregroundColor(DshColor.textSecondary)
                }
            }

            ForEach(groups) { group in
                Section {
                    ForEach(group.models) { model in
                        row(
                            title: model.name,
                            subtitle: subtitle(for: model),
                            selected: isSelected(model)
                        ) {
                            selection = ModelSelection(
                                provider: model.provider,
                                model: model.id,
                                reasoningEffort: model.defaultEffort ?? model.efforts.first?.id
                            )
                            dismiss()
                        }
                    }
                } header: {
                    Text(group.name)
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .textCase(.uppercase)
                }
            }

            if !failures.isEmpty {
                Section {
                    ForEach(failures.keys.sorted(), id: \.self) { provider in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(provider)
                                .font(DshFont.monoCaption)
                                .foregroundColor(DshColor.text)
                            Text(failures[provider] ?? "")
                                .font(DshFont.caption)
                                .foregroundColor(DshColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    Text("未就绪的渠道")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .textCase(.uppercase)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("默认模型")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(
        title: String,
        subtitle: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: DshSpacing.s) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(selected ? DshFont.bodyEmphasized : DshFont.body)
                        .foregroundColor(DshColor.text)
                        .multilineTextAlignment(.leading)
                    Text(subtitle)
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .font(DshFont.subheadlineEmphasized)
                        .foregroundColor(DshColor.accent)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)，\(subtitle)")
        .accessibilityValue(selected ? "已选为默认" : "未选中")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func isSelected(_ model: ModelInfo) -> Bool {
        guard let selection else { return false }
        return selection.provider == model.provider && selection.model == model.id
    }

    private func subtitle(for model: ModelInfo) -> String {
        var parts: [String] = []
        if let description = model.description?.trimmingCharacters(in: .whitespacesAndNewlines),
           !description.isEmpty {
            parts.append(description)
        }
        parts.append(model.id)
        if model.efforts.count > 1 {
            parts.append("\(model.efforts.count) 档推理强度")
        }
        return parts.joined(separator: " · ")
    }

    private func describe(_ selection: ModelSelection) -> String {
        var parts: [String] = ["\(selection.provider)/\(selection.model)"]
        if let effort = selection.reasoningEffort, !effort.isEmpty {
            parts.append(effort)
        }
        return parts.joined(separator: " · ")
    }
}

// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// App-wide settings, reachable from the host list's top-left gear.
//
// The host-scoped screen (`SettingsView`) still owns everything that needs a host
// — pairing, identity, models, the network selection. This one is only about the
// app itself: how it looks, whether reasoning is rendered, diagnostics, updates.

import SwiftUI
import UIKit

@MainActor
struct GeneralSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var updates = UpdateCoordinator.shared

    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw: String = AppearanceMode.system.rawValue
    @AppStorage(ChatDisplayPreference.showsReasoningKey) private var showsReasoning = true

    @State private var confirmClearLog = false
    @State private var copiedReport = false
    @State private var isChecking = false
    /// The exported report file, driving the share sheet.
    @State private var reportShare: ShareItem?

    private static let repositoryURL = URL(string: "https://github.com/roysion/dsh-ios")
    private static let installDocURL = URL(string: "https://github.com/roysion/dsh-ios/blob/main/docs/INSTALL.md")
    private static let contractURL = URL(string: "https://github.com/roysion/dsh-ios/blob/main/docs/CONTRACT.md")

    private var appVersion: String { RunningVersion.current.displayText }

    var body: some View {
        NavigationStack {
            List {
                generalSection
                updateSection
                diagnosticsSection
                aboutSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("清空诊断日志？", isPresented: $confirmClearLog, titleVisibility: .visible) {
                Button("清空", role: .destructive) {
                    DiagnosticsLog.shared.clear()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只清空本机这份日志，主机上的记录不受影响。")
            }
        }
    }

    // MARK: Sections

    private var generalSection: some View {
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
        } header: {
            Text("通用")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
        }
    }

    private var updateSection: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("当前版本")
                        .font(DshFont.body)
                        .foregroundColor(DshColor.text)
                    Text(updates.lastChecked.map { "上次检查：\(RelativeTime.short($0))" } ?? "尚未检查过")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                }
                Spacer(minLength: 0)
                Text(appVersion)
                    .font(DshFont.monoCaption)
                    .foregroundColor(DshColor.textSecondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("当前版本 \(appVersion)")

            Button {
                checkForUpdates()
            } label: {
                HStack {
                    Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                    Spacer(minLength: 0)
                    if isChecking {
                        ProgressView().scaleEffect(0.8)
                    }
                }
            }
            .disabled(isChecking)
            .accessibilityLabel("检查更新")

            updateStatusRow
        } header: {
            Text("更新")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
        } footer: {
            Text("这是一个自行签名的安装包，App Store 不会替你更新：检查到新版本后，下载、校验、分享给签名工具重装。")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
        }
    }

    /// What the last check found, in the same words the banner uses.
    @ViewBuilder
    private var updateStatusRow: some View {
        switch updates.bannerKind {
        case .available, .downloading, .ready:
            if let release = updates.release {
                HStack(alignment: .top, spacing: DshSpacing.s) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundColor(DshColor.accent)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("有新版本 \(release.versionText)")
                            .font(DshFont.body)
                            .foregroundColor(DshColor.text)
                        Text("更新卡片显示在屏幕上方，可以在那里下载。")
                            .font(DshFont.caption)
                            .foregroundColor(DshColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
            }
        case .failed:
            if let message = updates.failureMessage {
                Text(message)
                    .font(DshFont.footnote)
                    .foregroundColor(DshColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .hidden:
            Text("已是最新版本。")
                .font(DshFont.footnote)
                .foregroundColor(DshColor.textSecondary)
        }
    }

    private var diagnosticsSection: some View {
        Section {
            // A `.txt` file rather than a bare string: the sheet's "存储到文件"
            // saved a nameless text item, and a bug report has to be a document you
            // can find again.
            Button {
                reportShare = DiagnosticsLog.shared.exportFile(
                    host: nil, status: nil, fingerprint: nil, appVersion: appVersion
                ).map { ShareItem(url: $0, title: "DSH iOS diagnostics") }
            } label: {
                Label("导出诊断报告（.txt）", systemImage: "square.and.arrow.up")
            }
            .accessibilityHint("导出为 .txt 文件；令牌、Bearer 头、配对码都会替换成 <redacted>")
            .sheet(item: $reportShare) { item in
                ShareSheet(activityItems: [item.url])
            }

            Button {
                UIPasteboard.general.string = DiagnosticsLog.shared.export(
                    host: nil, status: nil, fingerprint: nil, appVersion: appVersion)
                copiedReport = true
                // Reset the label, like the code-block copy button: otherwise the
                // button reads "已复制" forever and a second copy looks like a no-op.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                    copiedReport = false
                }
            } label: {
                Label(copiedReport ? "已复制诊断报告" : "复制诊断报告", systemImage: "doc.on.doc")
            }

            Button(role: .destructive) {
                confirmClearLog = true
            } label: {
                Label("清空诊断日志", systemImage: "trash")
            }
        } header: {
            Text("诊断")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
        } footer: {
            Text("日志会同时写到本机文件里（最多 256 KB），所以界面卡住、强杀 App 之后，重新打开导出的报告仍然包含卡住前后的记录。")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
        }
    }

    private var aboutSection: some View {
        Section {
            if let url = Self.installDocURL {
                Link(destination: url) {
                    Label("安装与签名说明", systemImage: "iphone")
                }
            }
            if let url = Self.contractURL {
                Link(destination: url) {
                    Label("协议契约", systemImage: "doc.text")
                }
            }
            if let url = Self.repositoryURL {
                Link(destination: url) {
                    Label("GitHub 仓库", systemImage: "chevron.left.forwardslash.chevron.right")
                }
            }
        } header: {
            Text("关于")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
        } footer: {
            Text("原创 SwiftUI 实现，无第三方运行时依赖。主机侧的 DSH 插件是 `dsh-ios-access`，装在同一台主机上。")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
        }
    }

    // MARK: Actions

    private func checkForUpdates() {
        // Also consult the coordinator: a check started elsewhere (the update banner)
        // leaves this view's own flag false while a check is already running.
        guard !isChecking, !updates.isChecking else { return }
        isChecking = true
        Task {
            // Reset on every exit path (throw, cancellation); otherwise the button
            // would stay disabled forever if the Task died before its last line.
            defer { isChecking = false }
            await updates.checkNow()
        }
    }
}

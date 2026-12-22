// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The three surfaces of the update flow, built from the shared tokens in
// `Features/Common/` so nothing here looks foreign next to the rest of the app:
//
// * `UpdateBanner` — compact in-app banner ("发现新版本 1.2.3 · 现在更新") with a
//   release-notes disclosure and 更新 / 稍后 / 跳过此版本;
// * `UpdateProgressView` — determinate progress with byte counts, speed and a
//   cancel button (used by the banner and by the settings row);
// * `UpdateSettingsSection` — a self-contained `Section` for the settings screen.
//   `UpdateSettingsSection()` needs no arguments: it defaults to the app-wide
//   `UpdateCoordinator.shared`, and accepts an explicit one for previews/tests.
//
// The whole thing is installed on the app's root view with
// `.updateFlow(coordinator)`, which also owns the automatic share sheet.

import SwiftUI

// MARK: - Surface chrome

/// The elevated, bordered card the banners sit in. Same radius, fill and border
/// vocabulary as `DshCard`, so an update banner reads as part of the app.
private struct BannerSurfaceModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(DshColor.elevated)
            .clipShape(RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous)
                    .strokeBorder(DshColor.attentionBorder, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.14), radius: 14, x: 0, y: 4)
    }
}

extension View {
    fileprivate func dshBannerSurface() -> some View {
        modifier(BannerSurfaceModifier())
    }
}

// MARK: - Available banner

/// "发现新版本 1.2.3 · 现在更新".
///
/// Self-contained: pass the release and the three intents, or use
/// `UpdateBanner(coordinator:release:)` to wire it to the coordinator.
@MainActor
struct UpdateBanner: View {
    let release: UpdateRelease
    /// Shown as "当前 0.1.0 (1)" in the subtitle when known.
    var currentVersionText: String? = nil
    var onUpdate: () -> Void
    var onLater: () -> Void
    var onSkip: () -> Void

    @State private var showsNotes = false

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            header
            if showsNotes, let notes = release.notes, !notes.isEmpty {
                notesView(notes)
            }
            actions
        }
        .padding(DshSpacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dshBannerSurface()
        .accessibilityElement(children: .contain)
    }

    // MARK: Parts

    private var header: some View {
        HStack(alignment: .top, spacing: DshSpacing.s) {
            Image(systemName: "arrow.down.circle.fill")
                .font(DshFont.title3)
                .foregroundColor(DshColor.accent)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("发现新版本 \(release.versionText) · 现在更新")
                    .font(DshFont.subheadlineEmphasized)
                    .foregroundColor(DshColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitle)
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: DshSpacing.xs)

            if hasNotes {
                Button {
                    withAnimation(.easeInOut(duration: DshMotion.standard)) {
                        showsNotes.toggle()
                    }
                } label: {
                    Image(systemName: showsNotes ? "chevron.up" : "chevron.down")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .frame(width: DshMetrics.hitTarget, height: DshMetrics.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showsNotes ? "收起更新说明" : "展开更新说明")
            }
        }
    }

    private var actions: some View {
        HStack(spacing: DshSpacing.s) {
            Button("更新") {
                onUpdate()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button("稍后") {
                onLater()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("跳过此版本") {
                onSkip()
            }
            .buttonStyle(.borderless)
            .font(DshFont.caption)
            .foregroundColor(DshColor.textSecondary)

            Spacer(minLength: 0)
        }
    }

    private func notesView(_ notes: String) -> some View {
        VStack(alignment: .leading, spacing: DshSpacing.xxs) {
            Text(noteTitle)
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
                .textCase(.uppercase)
            Text(notes)
                .font(DshFont.footnote)
                .foregroundColor(DshColor.text)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(DshSpacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DshColor.well)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous))
    }

    private var subtitle: String {
        let tag = release.tag
        var parts: [String] = []
        if let currentVersionText, !currentVersionText.isEmpty {
            parts.append("当前 \(currentVersionText)")
        }
        if release.isPrerelease {
            parts.append("预发布 \(tag)")
        }
        parts.append("下载后自动打开分享面板，交给签名工具重新签名")
        return parts.joined(separator: " · ")
    }

    private var noteTitle: String {
        if let title = release.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        return "更新说明"
    }

    private var hasNotes: Bool {
        guard let notes = release.notes else { return false }
        return !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension UpdateBanner {
    /// Wires the banner straight to the coordinator (the app root does this).
    @MainActor
    init(coordinator: UpdateCoordinator, release: UpdateRelease) {
        self.init(
            release: release,
            currentVersionText: coordinator.currentVersionText,
            onUpdate: { Task { await coordinator.startDownload() } },
            onLater: { coordinator.dismiss() },
            onSkip: { coordinator.skipThisVersion() }
        )
    }
}

// MARK: - Progress

/// Determinate download progress: percent, byte counts, speed, remaining time
/// and a cancel button. Used by the banner and as a settings row.
@MainActor
struct UpdateProgressView: View {
    let progress: DownloadProgress
    var versionText: String? = nil
    var showsCancel: Bool = true
    var onCancel: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            titleLine
            bar
            detailLine
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(progress.percentText)
    }

    private var titleLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: DshSpacing.s) {
            Text(title)
                .font(DshFont.subheadlineEmphasized)
                .foregroundColor(DshColor.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DshSpacing.xs)
            Text(progress.percentText)
                .font(DshFont.monoCaption)
                .foregroundColor(DshColor.textSecondary)
                .monospacedDigit()
        }
    }

    @ViewBuilder
    private var bar: some View {
        if progress.isIndeterminate {
            ProgressView()
                .progressViewStyle(.linear)
                .tint(DshColor.accent)
        } else {
            ProgressView(value: progress.fraction)
                .progressViewStyle(.linear)
                .tint(DshColor.accent)
        }
    }

    private var detailLine: some View {
        HStack(spacing: DshSpacing.m) {
            Text(progress.byteCountText)
                .font(DshFont.monoCaption2)
                .foregroundColor(DshColor.textSecondary)
                .monospacedDigit()
            Text(progress.speedText)
                .font(DshFont.monoCaption2)
                .foregroundColor(DshColor.textTertiary)
                .monospacedDigit()
            if let remaining = progress.remainingText {
                Text(remaining)
                    .font(DshFont.monoCaption2)
                    .foregroundColor(DshColor.textTertiary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
            if showsCancel, let onCancel {
                Button("取消") {
                    onCancel()
                }
                .font(DshFont.caption)
                .buttonStyle(.borderless)
                .foregroundColor(DshColor.danger)
            }
        }
    }

    private var title: String {
        if let versionText, !versionText.isEmpty {
            return "正在下载 \(versionText)"
        }
        return "正在下载更新"
    }

    private var accessibilityLabel: String {
        if let versionText, !versionText.isEmpty {
            return "正在下载版本 \(versionText)"
        }
        return "正在下载更新"
    }
}

// MARK: - Ready banner

/// Shown after a verified download: share it again, or reveal it in Files.
@MainActor
struct UpdateReadyBanner: View {
    let url: URL
    var versionText: String? = nil
    /// The release published no checksum (no `SHA256SUMS`, no GitHub digest), so
    /// the file could not be verified — say so instead of implying it was.
    var checksumMissing: Bool = false
    var onShare: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            HStack(spacing: DshSpacing.s) {
                Image(systemName: "checkmark.circle.fill")
                    .font(DshFont.title3)
                    .foregroundColor(DshColor.success)
                    .accessibilityHidden(true)
                Text(title)
                    .font(DshFont.subheadlineEmphasized)
                    .foregroundColor(DshColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: DshSpacing.xs)
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textTertiary)
                        .frame(width: DshMetrics.hitTarget, height: DshMetrics.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }

            Text(url.lastPathComponent)
                .font(DshFont.monoCaption2)
                .foregroundColor(DshColor.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)

            if checksumMissing {
                Label("这个版本没有发布校验和，文件未校验。安装前请确认来源。", systemImage: "exclamationmark.triangle")
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: DshSpacing.s) {
                Button("分享安装包") {
                    onShare()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("在文件中显示") {
                    _ = FilesPresenter.reveal(url)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer(minLength: 0)
            }

            Text("分享给 SideStore / AltStore / Sideloadly 重新签名后再安装。")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DshSpacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dshBannerSurface()
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        if let versionText, !versionText.isEmpty {
            return "安装包已就绪 · \(versionText)"
        }
        return "安装包已就绪"
    }
}

// MARK: - Settings section

/// Drop-in settings section for the update flow.
///
/// `UpdateSettingsSection()` — no arguments — works inside any `Form`/`List` and
/// talks to the app-wide `UpdateCoordinator.shared`. An explicit coordinator can
/// be injected (`UpdateSettingsSection(coordinator:)`) for previews or tests.
/// "更新失败": keeps the failure on screen after the alert is dismissed, with a
/// retry that re-offers the same release without polling GitHub again.
@MainActor
struct UpdateFailureBanner: View {
    var message: String?
    var onRetry: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            HStack(spacing: DshSpacing.s) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(DshFont.title3)
                    .foregroundColor(DshColor.warning)
                    .accessibilityHidden(true)
                Text("更新失败")
                    .font(DshFont.subheadlineEmphasized)
                    .foregroundColor(DshColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: DshSpacing.xs)
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textTertiary)
                        .frame(width: DshMetrics.hitTarget, height: DshMetrics.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }

            if let message, !message.isEmpty {
                Text(message)
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: DshSpacing.s) {
                Button("重试") {
                    onRetry()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Spacer(minLength: 0)
            }
        }
        .padding(DshSpacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dshBannerSurface()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(message.map { "更新失败：\($0)" } ?? "更新失败")
    }
}

@MainActor
struct UpdateSettingsSection: View {
    @ObservedObject private var coordinator: UpdateCoordinator

    init(coordinator: UpdateCoordinator? = nil) {
        _coordinator = ObservedObject(wrappedValue: coordinator ?? UpdateCoordinator.shared)
    }

    var body: some View {
        Section {
            versionRow
            actionRow
            phaseRows
        } header: {
            header
        } footer: {
            footer
        }
    }

    // MARK: Header / footer

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: DshSpacing.s) {
            Text("更新")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
            Spacer(minLength: 0)
            if coordinator.isChecking {
                Text("检查中…")
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.textTertiary)
            } else if coordinator.isDownloading {
                Text(coordinator.progress.percentText)
                    .font(DshFont.monoCaption2)
                    .foregroundColor(DshColor.textTertiary)
            }
        }
        .textCase(.uppercase)
    }

    private var footer: some View {
        Text("更新来自 GitHub Releases（roysion/dsh-ios）。本 App 以未签名 IPA 分发，下载后需要你自己用签名工具（SideStore / AltStore / Sideloadly）重新签名安装；免费 Apple ID 的签名 7 天到期后也要这样重装。GitHub 的匿名接口每小时有限流，失败时稍后再试。")
    }

    // MARK: Rows

    private var versionRow: some View {
        HStack(spacing: DshSpacing.s) {
            Label("当前版本", systemImage: "app.badge")
            Spacer(minLength: 0)
            Text(coordinator.currentVersionText)
                .font(DshFont.monoCaption)
                .foregroundColor(DshColor.textSecondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("当前版本 \(coordinator.currentVersionText)")
    }

    private var actionRow: some View {
        VStack(alignment: .leading, spacing: DshSpacing.xs) {
            Button {
                Task { await coordinator.checkNow() }
            } label: {
                HStack(spacing: DshSpacing.s) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundColor(DshColor.accent)
                        .accessibilityHidden(true)
                    Text(coordinator.isChecking ? "正在检查更新…" : "检查更新")
                        .foregroundColor(DshColor.text)
                    Spacer(minLength: 0)
                    if coordinator.isChecking {
                        ProgressView()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(coordinator.isChecking || coordinator.isDownloading)

            Text(lastCheckedText)
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
        }
    }

    @ViewBuilder
    private var phaseRows: some View {
        switch coordinator.phase {
        case .available(let release):
            availableRow(release)
        case .downloading(let progress):
            UpdateProgressView(
                progress: progress,
                versionText: coordinator.release?.versionText,
                onCancel: { coordinator.cancel() }
            )
            .padding(.vertical, DshSpacing.xs)
        case .ready(let url):
            readyRow(url)
        case .failed(let message):
            failureRow(message)
        case .idle, .checking:
            skippedRow
        }
    }

    private func availableRow(_ release: UpdateRelease) -> some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            HStack(spacing: DshSpacing.s) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundColor(DshColor.accent)
                    .accessibilityHidden(true)
                Text("新版本 \(release.versionText)")
                    .font(DshFont.body)
                    .foregroundColor(DshColor.text)
                if release.isPrerelease {
                    DshBadge(text: "预发布", tone: DshColor.warning)
                }
                Spacer(minLength: 0)
                DshBadge(text: "可更新", tone: DshColor.success, filled: true)
            }

            Text(assetDetail(release))
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: DshSpacing.s) {
                Button("下载并分享") {
                    Task { await coordinator.startDownload() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("跳过此版本") {
                    coordinator.skipThisVersion()
                }
                .buttonStyle(.borderless)
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)

                Spacer(minLength: 0)
            }

            if let notes = release.notes,
               !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(notes)
                    .font(DshFont.footnote)
                    .foregroundColor(DshColor.textSecondary)
                    .lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func readyRow(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            HStack(spacing: DshSpacing.s) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(DshColor.success)
                    .accessibilityHidden(true)
                Text("安装包已就绪")
                    .font(DshFont.body)
                    .foregroundColor(DshColor.text)
                Spacer(minLength: 0)
                DshBadge(text: "已下载", tone: DshColor.success)
            }

            Text(url.lastPathComponent)
                .font(DshFont.monoCaption2)
                .foregroundColor(DshColor.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: DshSpacing.s) {
                Button("分享安装包") {
                    coordinator.share()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("在文件中显示") {
                    _ = FilesPresenter.reveal(url)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer(minLength: 0)
            }

            Text("分享给 SideStore / AltStore / Sideloadly，重新签名后再安装。")
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func failureRow(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            Text(message)
                .font(DshFont.footnote)
                .foregroundColor(DshColor.danger)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: DshSpacing.s) {
                Button("重试") {
                    coordinator.retry()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("重新检查") {
                    Task { await coordinator.checkNow() }
                }
                .buttonStyle(.borderless)
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)

                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var skippedRow: some View {
        if let skipped = coordinator.skippedVersion {
            HStack(alignment: .top, spacing: DshSpacing.s) {
                Image(systemName: "bell.slash")
                    .foregroundColor(DshColor.textTertiary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已跳过 \(skipped)")
                        .font(DshFont.body)
                        .foregroundColor(DshColor.text)
                    Text("有新版本发布时仍会提示。")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button("取消跳过") {
                    coordinator.clearSkip()
                }
                .font(DshFont.caption)
                .buttonStyle(.borderless)
            }
            .accessibilityElement(children: .contain)
        }
    }

    // MARK: Copy

    private var lastCheckedText: String {
        guard let lastChecked = coordinator.lastChecked else {
            return "尚未检查过更新"
        }
        return "上次检查：\(RelativeTime.short(lastChecked))"
    }

    private func assetDetail(_ release: UpdateRelease) -> String {
        if let size = release.ipa.size {
            return "安装包 \(release.assetName) · \(DownloadProgress.byteText(size))"
        }
        return "安装包 \(release.assetName)"
    }
}

// MARK: - Root presentation

/// Attaches the entire update flow to a view: the banner overlay, the automatic
/// share sheet, the failure alert and the once-per-launch check.
@MainActor
struct UpdateFlowModifier: ViewModifier {
    @ObservedObject var coordinator: UpdateCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            // A floating card near the top: the bottom of the screen belongs to
            // the tab bar and the keyboard, and a card there was easy to miss
            // (or to have hidden behind them).
            .overlay(alignment: .top) {
                if coordinator.isBannerVisible {
                    bannerLayer
                        .padding(.horizontal, DshSpacing.l)
                        .padding(.top, DshSpacing.s)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .zIndex(1)
                }
            }
            .animation(
                .easeInOut(duration: DshMotion.duration(DshMotion.standard, reduceMotion: reduceMotion)),
                value: coordinator.bannerKind
            )
            .sheet(item: $coordinator.shareItem, onDismiss: { coordinator.shareItem = nil }) { item in
                ShareSheet(activityItems: [item.url])
            }
            .alert("更新失败", isPresented: alertBinding) {
                Button("好", role: .cancel) {
                    coordinator.dismissAlert()
                }
            } message: {
                Text(coordinator.alertMessage ?? "")
            }
            .task {
                coordinator.checkOnLaunch()
            }
    }

    @ViewBuilder
    private var bannerLayer: some View {
        switch coordinator.phase {
        case .available(let release):
            UpdateBanner(coordinator: coordinator, release: release)
        case .downloading(let progress):
            UpdateProgressView(
                progress: progress,
                versionText: coordinator.release?.versionText,
                onCancel: { coordinator.cancel() }
            )
            .padding(DshSpacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dshBannerSurface()
        case .ready(let url):
            UpdateReadyBanner(
                url: url,
                versionText: coordinator.release?.versionText,
                checksumMissing: coordinator.release.map {
                    $0.checksums == nil && $0.ipa.digest == nil
                } ?? false,
                onShare: { coordinator.share() },
                onDismiss: { coordinator.dismiss() }
            )
        case .failed:
            // A failure used to render nothing, so the card simply vanished and
            // the only explanation was a modal alert the user had already closed.
            UpdateFailureBanner(
                message: coordinator.failureMessage,
                onRetry: { coordinator.retry() },
                onDismiss: { coordinator.dismiss() }
            )
        case .idle, .checking:
            EmptyView()
        }
    }

    private var alertBinding: Binding<Bool> {
        Binding(
            get: { coordinator.alertMessage != nil },
            set: { isPresented in
                if !isPresented {
                    coordinator.dismissAlert()
                }
            }
        )
    }
}

extension View {
    /// Installs the in-app update flow (banner + automatic share sheet + launch
    /// check) at the app root.
    @MainActor
    func updateFlow(_ coordinator: UpdateCoordinator) -> some View {
        modifier(UpdateFlowModifier(coordinator: coordinator))
    }
}

// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Reusable, accessible building blocks shared by every screen.
// Each one is a small `View` on purpose: no clever generics, no protocol
// gymnastics — the screens stay readable and the compiler has little to infer.

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Relative time

/// Human relative time ("3 分钟前") plus an absolute fallback for VoiceOver.
///
/// One `RelativeDateTimeFormatter` is reused; it is locale-aware and its output
/// length is fine for Dynamic Type because callers always give it a text style.
enum RelativeTime {
    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        formatter.dateTimeStyle = .numeric
        // The copy around these strings is hard-coded Chinese; pinning the
        // formatter keeps the row in one language on any device.
        formatter.locale = Locale(identifier: "zh_Hans")
        return formatter
    }()

    private static let absolute: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.locale = Locale(identifier: "zh_Hans")
        return formatter
    }()

    private static let dayOnly: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.locale = Locale(identifier: "zh_Hans")
        return formatter
    }()

    /// "刚刚" / "3 分钟前" / "2 天前" — falls back to a date beyond a week.
    static func short(_ date: Date, now: Date = Date()) -> String {
        let interval = now.timeIntervalSince(date)
        if interval < 45 { return "刚刚" }
        if interval < 60 * 60 * 24 * 7 {
            return relative.localizedString(for: date, relativeTo: now)
        }
        return dayOnly.string(from: date)
    }

    /// Spoken form for VoiceOver.
    static func spoken(_ date: Date, now: Date = Date()) -> String {
        let interval = now.timeIntervalSince(date)
        if interval < 45 { return "刚刚" }
        if interval < 60 * 60 * 24 * 7 {
            return relative.localizedString(for: date, relativeTo: now)
        }
        return absolute.string(from: date)
    }

    /// Full timestamp, used in diagnostics and tooltips.
    static func full(_ date: Date) -> String {
        absolute.string(from: date)
    }
}

// MARK: - Errors

/// How a `DshError` should read on screen.
///
/// The wire codes are the contract's codes (CONTRACT §1/§2); everything else
/// falls back to the server's own message. Mapping lives in the UI layer so the
/// core never has to know about copy.
extension DshError {
    /// A short headline.
    var userTitle: String {
        switch code {
        case "PAIRING_CLOSED": return "配对已关闭"
        case "PAIRING_INVALID": return "配对码无效"
        case "RATE_LIMITED": return "尝试过于频繁"
        case "UNAUTHENTICATED": return "设备未授权"
        case "auth/session-expired": return "会话已过期"
        case "auth/forbidden": return "主机拒绝了请求"
        case "DEVICE_REVOKED": return "设备已被注销"
        case "DEVICE_UNKNOWN", "DEVICE_EXPIRED": return "设备凭据已失效"
        case "needs-pairing": return "需要重新配对"
        case "PEER_IDENTITY_MISMATCH": return "主机身份已变化"
        case "NOT_LOOPBACK": return "只能在主机本机操作"
        case "UPGRADE_NOT_ALLOWED": return "主机拒绝了该连接"
        case "gateway/invocation-unavailable", "endpoint_unavailable": return "主机不支持此操作"
        case "METHOD_NOT_ALLOWED": return "主机不支持此操作"
        case "UNREACHABLE", "TIMEOUT", "transition/offline", "transport/offline",
             "transport/unreachable", "transport/failed": return "无法连接主机"
        case "transport/timeout", "carrier/connect-timeout": return "请求超时"
        case "carrier/lost": return "连接已断开"
        case "carrier/ready-timeout": return "连接超时"
        case "protocol/invalid-response": return "主机响应异常"
        default: return "操作失败"
        }
    }

    /// A sentence of explanation, preferring the server's own words.
    var userMessage: String {
        if !message.isEmpty { return message }
        switch code {
        case "PAIRING_CLOSED": return "配对窗口已关闭或已过期，请在主机上重新生成二维码。"
        case "PAIRING_INVALID": return "配对码不正确或已被使用，请重新扫描。"
        case "RATE_LIMITED": return "短时间内尝试次数过多，请稍后再试。"
        case "UNAUTHENTICATED": return "本设备的令牌已失效，需要重新配对。"
        case "auth/session-expired": return "登录会话过期，正在自动续期；主机没回应时会重连。"
        case "DEVICE_REVOKED": return "这台主机已经注销了本机，需要重新配对。"
        case "DEVICE_UNKNOWN", "DEVICE_EXPIRED": return "主机不再认识本机的配对凭据，需要重新配对。"
        case "transport/timeout": return "连接主机超时，可能是主机休眠、网络切换，或防火墙丢弃了连接。"
        case "PEER_IDENTITY_MISMATCH": return "主机的实例标识与上次不同，请确认后重新配对。"
        default: return "请稍后重试。"
        }
    }

    /// What the user can do about it.
    var userRecovery: String? {
        switch code {
        case "PAIRING_CLOSED", "PAIRING_INVALID":
            return "在主机上打开配对面板，重新生成二维码后再扫一次。"
        case "RATE_LIMITED":
            return "等待一分钟后再试。"
        case "UNAUTHENTICATED", "PEER_IDENTITY_MISMATCH",
             "DEVICE_REVOKED", "DEVICE_UNKNOWN", "DEVICE_EXPIRED", "needs-pairing":
            return "在主机列表中删除该主机并重新配对。"
        case "UNREACHABLE", "TIMEOUT", "carrier/lost", "carrier/ready-timeout", "transport/offline",
             "transport/timeout", "transport/unreachable", "transport/failed", "carrier/connect-timeout":
            return "确认手机与主机在同一网络，且主机上的 DSH 正在运行。"
        default:
            return retryable ? "可以重试。" : nil
        }
    }
}

/// A one-line error surface with an optional retry button.
struct ErrorBanner: View {
    let error: DshError
    var onRetry: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: DshSpacing.s) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(DshColor.danger)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DshSpacing.xxs) {
                Text(error.userTitle)
                    .font(DshFont.subheadlineEmphasized)
                    .foregroundColor(DshColor.text)
                Text(error.userMessage)
                    .font(DshFont.footnote)
                    .foregroundColor(DshColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let recovery = error.userRecovery {
                    Text(recovery)
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if let onRetry {
                Button("重试", action: onRetry)
                    .font(DshFont.caption)
                    .buttonStyle(.borderless)
            }
            if let onDismiss {
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textTertiary)
                        .frame(width: DshMetrics.hitTarget, height: DshMetrics.hitTarget)
                }
                .accessibilityLabel("关闭提示")
            }
        }
        .padding(DshSpacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DshColor.dangerBackground)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous)
                .strokeBorder(DshColor.dangerBorder, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("错误：\(error.userTitle)。\(error.userMessage)")
    }
}

// MARK: - Small atoms

/// Online / offline / busy dot. Never the only signal: callers also print text.
struct StatusDot: View {
    var tone: Color
    var size: CGFloat = DshMetrics.dot

    var body: some View {
        Circle()
            .fill(tone)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A small capsule label ("已归档", "运行中", "配对", "高风险").
struct DshBadge: View {
    let text: String
    var tone: Color = DshColor.textSecondary
    var filled: Bool = false

    var body: some View {
        Text(text)
            .font(DshFont.caption2)
            .lineLimit(1)
            .padding(.horizontal, DshSpacing.s)
            .padding(.vertical, 3)
            // White on `systemOrange` is ~2:1 — unreadable. Black on the same
            // fill is ~8:1, and the accent fill stays above 4.5:1.
            .foregroundColor(filled ? Color.black.opacity(0.88) : tone)
            .background(filled ? tone : tone.opacity(0.14))
            .clipShape(Capsule())
    }
}

/// Count pill used for "12 个会话".
struct CountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(DshFont.monoCaption2)
            .monospacedDigit()
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundColor(DshColor.textSecondary)
            .background(DshColor.well)
            .clipShape(Capsule())
            .accessibilityLabel("\(count) 个会话")
    }
}

/// Section caption inside forms and lists.
struct SectionHeader: View {
    let title: String
    var detail: String? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DshSpacing.s) {
            Text(title)
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
                .textCase(.uppercase)
            Spacer(minLength: 0)
            if let detail {
                Text(detail)
                    .font(DshFont.caption)
                    .foregroundColor(DshColor.textTertiary)
            }
        }
        .padding(.horizontal, DshSpacing.xs)
        .padding(.top, DshSpacing.s)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Monospace text block with horizontal scrolling (long commands, paths, JSON).
///
/// `fixedSize(horizontal: true)` pins the width to the longest line, so a multi-MB
/// `tool/result` (a whole log or a base64 blob) makes layout stall on the main
/// thread for seconds. Below the cap the text wraps instead, trading horizontal
/// scroll for instant layout; the cap is a render budget, not a product limit.
struct MonoBlock: View {
    let text: String
    var showsDollar: Bool = false
    var maxHeight: CGFloat = 180

    /// Render budget, not a product limit: width follows the longest line, so a
    /// few MB of text would freeze layout on the main thread for seconds. Past
    /// the cap we lay out only the head and say so below the scroll area.
    private static let layoutCap = 20_000

    /// The head we actually lay out, and whether anything was dropped.
    private var layoutText: String {
        text.count > Self.layoutCap ? String(text.prefix(Self.layoutCap)) : text
    }

    private var isTruncated: Bool { text.count > Self.layoutCap }

    var body: some View {
        // Two-axis: the height cap is a viewport, not a clip. At large Dynamic
        // Type a multi-line command or JSON payload is taller than the cap, and a
        // horizontal-only scroll would hide the rest with no way to reach it.
        VStack(alignment: .leading, spacing: DshSpacing.xxs) {
            ScrollView([.horizontal, .vertical], showsIndicators: false) {
                HStack(alignment: .top, spacing: 0) {
                    if showsDollar {
                        Text("$ ")
                            .font(DshFont.monoFootnote)
                            .foregroundColor(DshColor.textTertiary)
                    }
                    Text(layoutText)
                        .font(DshFont.monoFootnote)
                        .foregroundColor(DshColor.codeText)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: !isTruncated, vertical: true)
                }
                .padding(.horizontal, DshSpacing.m)
                .padding(.vertical, DshSpacing.s)
            }
            if isTruncated {
                Text("内容过长，仅显示前 \(Self.layoutCap) 个字符")
                    .font(DshFont.caption2)
                    .foregroundColor(DshColor.textTertiary)
                    .padding(.horizontal, DshSpacing.m)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(maxHeight: maxHeight, alignment: .topLeading)
        .background(DshColor.codeBackground)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous)
                .strokeBorder(DshColor.codeBorder, lineWidth: DshMetrics.hairline)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(showsDollar ? "命令：\(text)" : "内容：\(text)")
    }
}

/// Label + value pair, used in settings and detail rows.
struct KeyValueRow: View {
    let label: String
    let value: String
    var monospaced: Bool = false
    var selectable: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.xxs) {
            Text(label)
                .font(DshFont.caption)
                .foregroundColor(DshColor.textSecondary)
            Group {
                if selectable {
                    Text(value).textSelection(.enabled)
                } else {
                    Text(value)
                }
            }
            .font(monospaced ? DshFont.monoFootnote : DshFont.body)
            .foregroundColor(DshColor.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, DshSpacing.xs)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Containers

/// Card with a leading symbol, a title and free content.
struct DshCard<Content: View>: View {
    let tone: DshTone
    let title: String
    var subtitle: String?
    @ViewBuilder let content: () -> Content

    init(
        tone: DshTone = .neutral,
        title: String,
        subtitle: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.tone = tone
        self.title = title
        self.subtitle = subtitle
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: DshSpacing.s) {
                Image(systemName: tone.symbol)
                    .font(DshFont.subheadline)
                    .foregroundColor(tone.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(DshFont.headline)
                        .foregroundColor(DshColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(DshFont.caption)
                            .foregroundColor(DshColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(DshSpacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tone.fill)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous)
                .strokeBorder(tone.border, lineWidth: 1)
        )
    }
}

// MARK: - Empty / error states

/// Empty state with an icon, copy and up to two actions.
struct EmptyStateView<Actions: View>: View {
    let systemImage: String
    let title: String
    let message: String
    @ViewBuilder let actions: () -> Actions

    init(
        systemImage: String,
        title: String,
        message: String,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: DshSpacing.m) {
            Image(systemName: systemImage)
                .font(.system(size: 44, weight: .light))
                .foregroundColor(DshColor.textTertiary)
                .accessibilityHidden(true)
            Text(title)
                .font(DshFont.title3)
                .foregroundColor(DshColor.text)
                .multilineTextAlignment(.center)
            Text(message)
                .font(DshFont.body)
                .foregroundColor(DshColor.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: DshSpacing.s) {
                actions()
            }
            .padding(.top, DshSpacing.xs)
        }
        .padding(DshSpacing.xl)
        .frame(maxWidth: DshMetrics.readableWidth)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }
}

extension EmptyStateView where Actions == EmptyView {
    init(systemImage: String, title: String, message: String) {
        self.init(systemImage: systemImage, title: title, message: message) { EmptyView() }
    }
}

/// Full-screen error state: a big banner plus retry.
struct ErrorStateView: View {
    let error: DshError
    var onRetry: (() -> Void)? = nil
    var onRePair: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: DshSpacing.m) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 40, weight: .light))
                .foregroundColor(DshColor.danger)
                .accessibilityHidden(true)
            Text(error.userTitle)
                .font(DshFont.title3)
                .multilineTextAlignment(.center)
            Text(error.userMessage)
                .font(DshFont.body)
                .foregroundColor(DshColor.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let recovery = error.userRecovery {
                Text(recovery)
                    .font(DshFont.footnote)
                    .foregroundColor(DshColor.textTertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: DshSpacing.s) {
                if let onRetry, error.retryable || error.code == "UNREACHABLE" {
                    Button("重试", action: onRetry)
                        .buttonStyle(.borderedProminent)
                }
                if let onRePair, error.needsPairing {
                    Button("重新配对", action: onRePair)
                        .buttonStyle(.bordered)
                }
            }
            .padding(.top, DshSpacing.xs)
        }
        .padding(DshSpacing.xl)
        .frame(maxWidth: DshMetrics.readableWidth)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }
}

/// Placeholder rows shown while a list loads for the first time.
struct SkeletonRow: View {
    var lines: Int = 2
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous)
                .fill(DshColor.well)
                .frame(height: 14)
                .frame(maxWidth: 180)
            ForEach(0..<max(0, lines - 1), id: \.self) { index in
                RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous)
                    .fill(DshColor.well)
                    .frame(height: 11)
                    .frame(maxWidth: index.isMultiple(of: 2) ? 260 : 200)
            }
        }
        .padding(.vertical, DshSpacing.s)
        .opacity(pulse ? 0.45 : 0.9)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
        .accessibilityElement()
        .accessibilityLabel("正在载入")
    }
}

// MARK: - Buttons

/// Button that shows a spinner instead of its label while busy (no layout jump).
struct BusyButtonLabel: View {
    let title: String
    let busy: Bool
    var busyText: String = "处理中"

    var body: some View {
        ZStack {
            if busy {
                HStack(spacing: DshSpacing.s) {
                    ProgressView()
                        .progressViewStyle(.circular)
                    Text(busyText)
                }
            } else {
                Text(title)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

/// Full-width prominent button with a busy state.
struct PrimaryActionButton: View {
    let title: String
    var busyTitle: String = "处理中"
    var busy: Bool = false
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            BusyButtonLabel(title: title, busy: busy, busyText: busyTitle)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(busy || !enabled)
    }
}

/// Row-sized tap target that looks like a list row (settings, menus).
struct ActionRow: View {
    let systemImage: String
    let title: String
    var subtitle: String?
    var tint: Color = DshColor.accent
    var destructive: Bool = false
    var showsChevron: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: DshSpacing.m) {
                Image(systemName: systemImage)
                    .font(DshFont.body)
                    .foregroundColor(destructive ? DshColor.danger : tint)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(DshFont.body)
                        .foregroundColor(destructive ? DshColor.danger : DshColor.text)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(DshFont.caption)
                            .foregroundColor(DshColor.textSecondary)
                    }
                }
                Spacer(minLength: 0)
                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(DshFont.caption)
                        .foregroundColor(DshColor.textTertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, DshSpacing.l)
            .padding(.vertical, DshSpacing.m)
            .frame(minHeight: DshMetrics.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Accessibility helpers

extension View {
    /// Merges children into one element with an explicit label — used on rows
    /// whose visual structure (dot + two lines + badge) would read as fragments.
    func dshAccessibilityRow(label: String, hint: String? = nil, value: String? = nil) -> some View {
        self
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(value ?? "")
            .accessibilityHint(hint ?? "")
    }

    /// A group of controls announced as one container.
    func dshAccessibilityGroup(_ label: String) -> some View {
        self
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
    }
}

// MARK: - Swipe actions

/// One swipe action (rename, delete, archive…).
struct SwipeAction: Identifiable {
    let id = UUID()
    let title: String
    let systemImage: String
    let tint: Color
    let action: () -> Void
}

/// A row that reveals trailing actions when swiped left.
///
/// `LazyVStack` has no built-in `swipeActions` (that is a `List` feature), and a
/// `List` fights the custom row chrome these screens need, so the gesture is
/// implemented here once. Every action is also exposed as a VoiceOver custom
/// action, because a swipe is not discoverable without sight.
struct SwipeActionsRow<Content: View>: View {
    let actions: [SwipeAction]
    @ViewBuilder let content: () -> Content

    @State private var offset: CGFloat = 0
    @State private var isOpen = false

    /// Narrow enough that four actions still fit a 320 pt row (4 × 72 = 288).
    private let buttonWidth: CGFloat = 72

    private var totalWidth: CGFloat {
        buttonWidth * CGFloat(actions.count)
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            if actions.isEmpty {
                content()
            } else {
                HStack(spacing: 0) {
                    ForEach(actions) { action in
                        Button {
                            close()
                            action.action()
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: action.systemImage)
                                    .font(DshFont.subheadline)
                                Text(action.title)
                                    .font(DshFont.caption2)
                                    .lineLimit(1)
                            }
                            .foregroundColor(.white)
                            .frame(width: buttonWidth)
                            .frame(maxHeight: .infinity)
                            .background(action.tint)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHidden(true)
                    }
                }
                .frame(maxHeight: .infinity)

                content()
                    .background(DshColor.canvas)
                    .offset(x: offset)
                    .highPriorityGesture(dragGesture)
            }
        }
        .clipped()
        .background(DshColor.canvas)
        .accessibilityActions {
            ForEach(actions) { action in
                Button(action.title) {
                    close()
                    action.action()
                }
            }
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 18)
            .onChanged { value in
                // Horizontal intent only; vertical drags belong to the scroll view.
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                let base = isOpen ? -totalWidth : 0
                let proposed = base + value.translation.width
                offset = min(0, max(-totalWidth - 16, proposed))
            }
            .onEnded { value in
                let base = isOpen ? -totalWidth : 0
                let projected = base + value.predictedEndTranslation.width
                let shouldOpen = projected < -totalWidth / 2
                withAnimation(.easeOut(duration: DshMotion.quick)) {
                    isOpen = shouldOpen
                    offset = shouldOpen ? -totalWidth : 0
                }
            }
    }

    private func close() {
        withAnimation(.easeOut(duration: DshMotion.quick)) {
            isOpen = false
            offset = 0
        }
    }
}

// MARK: - Keyboard

/// Ends editing wherever it is happening.
///
/// SwiftUI has no built-in "tap outside to dismiss": the composer's field keeps
/// first responder after a tap on the transcript, so the keyboard stayed up over
/// exactly the rows the tap was meant to reveal. Resigning the first responder is
/// what the field itself does when its focus clears, and it works without the
/// tapping view knowing which `@FocusState` owns the field.
enum DshKeyboard {
    static func dismiss() {
        #if canImport(UIKit)
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }
}

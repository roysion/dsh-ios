// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The approval card: the most prominent thing on screen, but not by shouting.
// Warning hairline + warning shield, the command in a monospace well, then the
// two primary answers side by side and the wider grants demoted to text buttons
// so they are harder to hit by accident.
//
// The card has no lifetime of its own: it is rendered from
// `ChatModel.pendingApprovals`, so when any client answers (or the turn is
// cancelled) the request disappears from the array and the card goes with it.

import SwiftUI

struct ApprovalCard: View {
    let request: ApprovalRequest
    let onDecision: (ApprovalDecision) async -> Void

    @State private var busy: ApprovalDecision?
    @State private var confirmingSessionAllow = false

    private var showsDollar: Bool {
        request.toolName == "bash" || request.toolName == "pwsh"
    }

    private var title: String {
        switch request.toolName {
        case "bash", "pwsh":
            return "允许运行这条命令？"
        case "write":
            return "允许写入文件？"
        case "edit", "str_replace_editor":
            return "允许修改文件？"
        case "web_fetch":
            return "允许访问网页？"
        case "web_search":
            return "允许联网搜索？"
        default:
            return "允许调用 \(request.toolName)？"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            header

            if let command = request.command?.trimmingCharacters(in: .whitespacesAndNewlines),
               !command.isEmpty {
                MonoBlock(text: command, showsDollar: showsDollar)
            }

            if let reason = request.reason?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reason.isEmpty {
                Text(reason)
                    .font(DshFont.footnote)
                    .foregroundColor(DshColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            actionButtons

            Text("在任意一个客户端作答，这张卡片都会消失。")
                .font(DshFont.caption2)
                .foregroundColor(DshColor.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DshSpacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DshColor.attentionBackground)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous)
                .strokeBorder(DshColor.attentionBorder, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .confirmationDialog("本会话全部允许？", isPresented: $confirmingSessionAllow, titleVisibility: .visible) {
            Button("全部允许", role: .destructive) {
                respond(.allowSession)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本会话之后的所有审批都会自动放行，包括删除文件和运行命令。只有在完全信任这一轮任务时才这样选。")
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: DshSpacing.s) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(DshFont.subheadline)
                .foregroundColor(DshColor.warning)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(DshFont.headline)
                    .foregroundColor(DshColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: DshSpacing.xs) {
                    Text(request.toolName)
                        .font(DshFont.monoCaption2)
                        .foregroundColor(DshColor.textTertiary)
                    if let risk = request.risk?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !risk.isEmpty {
                        DshBadge(text: risk, tone: DshColor.danger)
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("需要批准：\(title)")
        .accessibilityAddTraits(.isHeader)
    }

    private var actionButtons: some View {
        VStack(spacing: DshSpacing.s) {
            HStack(spacing: DshSpacing.m) {
                Button {
                    respond(.reject)
                } label: {
                    BusyButtonLabel(title: "拒绝", busy: busy == .reject, busyText: "拒绝中")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(busy != nil)
                .accessibilityHint("这次工具调用会失败，模型会收到拒绝")

                Button {
                    respond(.allowOnce)
                } label: {
                    BusyButtonLabel(title: "允许一次", busy: busy == .allowOnce, busyText: "允许中")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(busy != nil)
                .accessibilityHint("只放行这一次调用")
            }

            Button {
                respond(.allowSimilar)
            } label: {
                HStack(spacing: DshSpacing.xs) {
                    Image(systemName: "checkmark.circle")
                    Text("同类允许")
                    Spacer(minLength: 0)
                }
                .font(DshFont.subheadline)
                .foregroundColor(DshColor.text)
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(busy != nil)
            .accessibilityHint("本会话中同一个工具的后续同类调用都不再询问")

            Button {
                confirmingSessionAllow = true
            } label: {
                HStack(spacing: DshSpacing.xs) {
                    Image(systemName: "checkmark.shield")
                    Text("本会话全部允许")
                    Spacer(minLength: 0)
                }
                .font(DshFont.subheadline)
                .foregroundColor(DshColor.warning)
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(busy != nil)
            .accessibilityHint("本会话之后的所有审批都自动放行，会先让你确认")
        }
    }

    private func respond(_ decision: ApprovalDecision) {
        guard busy == nil else { return }
        busy = decision
        Task {
            await onDecision(decision)
            // The card usually disappears before this runs (the pending request
            // is removed by the core). If the answer failed, the request is still
            // pending and the buttons must become usable again.
            busy = nil
        }
    }
}

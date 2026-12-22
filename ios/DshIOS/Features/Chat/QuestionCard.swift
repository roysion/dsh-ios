// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The user-question card (`ask_user_question`): one block per question with
// single- or multi-select option rows, an optional free-text answer, and a
// submit/reject pair.
//
// Rules that matter:
// - an unanswered question is never hidden: the card is rendered from
//   `ChatModel.pendingQuestions` and only leaves when the host request settles;
// - submit is disabled until every question has an answer;
// - every control is a real button with a spoken selected state.

import SwiftUI

struct QuestionCard: View {
    let request: QuestionRequest
    let onAnswer: ([QuestionAnswer]) async -> Void
    let onReject: () async -> Void

    @State private var selections: [String: Set<String>] = [:]
    @State private var customTexts: [String: String] = [:]
    @State private var customOpen: [String: Bool] = [:]
    @State private var isSending = false
    @State private var isDeclining = false

    private var title: String {
        request.questions.count > 1 ? "\(request.questions.count) 个问题" : "需要你回答"
    }

    private var isComplete: Bool {
        request.questions.allSatisfy { question in
            let picked = selections[question.id] ?? []
            if !picked.isEmpty { return true }
            if question.allowsCustom,
               let text = customTexts[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                return true
            }
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.m) {
            header

            ForEach(request.questions.indices, id: \.self) { index in
                let question = request.questions[index]
                questionBlock(question, index: index, total: request.questions.count)
                if index < request.questions.count - 1 {
                    Divider().overlay(DshColor.hairline)
                }
            }

            actionButtons

            Text("未作答的问题会一直留在这里，直到在任意客户端作答。")
                .font(DshFont.caption2)
                .foregroundColor(DshColor.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DshSpacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DshColor.askBackground)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DshRadius.l, style: .continuous)
                .strokeBorder(DshColor.askBorder, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: DshSpacing.s) {
            Image(systemName: "questionmark.bubble.fill")
                .font(DshFont.subheadline)
                .foregroundColor(DshColor.info)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(DshFont.headline)
                    .foregroundColor(DshColor.text)
                if request.timed {
                    DshBadge(text: "主机正在等待", tone: DshColor.warning)
                }
            }

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("需要你回答：\(title)")
        .accessibilityAddTraits(.isHeader)
    }

    private func questionBlock(_ question: QuestionRequest.Question, index: Int, total: Int) -> some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            let labels = questionMeta(question, index: index, total: total)
            if !labels.isEmpty {
                Text(labels)
                    .font(DshFont.caption2)
                    .foregroundColor(DshColor.textTertiary)
                    .textCase(.uppercase)
            }

            Text(question.question)
                .font(DshFont.body)
                .foregroundColor(DshColor.text)
                .fixedSize(horizontal: false, vertical: true)

            if let detail = question.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
               !detail.isEmpty {
                MarkdownText(text: detail, isSelectable: false)
                    .font(DshFont.callout)
                    .opacity(0.9)
            }

            ForEach(question.options) { option in
                optionRow(question, option: option)
            }

            if question.allowsCustom && !question.options.isEmpty {
                Button {
                    let current = isCustomOpen(question)
                    customOpen[question.id] = !current
                } label: {
                    HStack(spacing: DshSpacing.xs) {
                        Image(systemName: isCustomOpen(question) ? "minus.circle" : "plus.circle")
                        Text(isCustomOpen(question) ? "收起自定义回答" : "自定义回答")
                    }
                    .font(DshFont.footnote)
                    .foregroundColor(DshColor.accent)
                    .frame(minHeight: 36)
                }
                .buttonStyle(.borderless)
                .disabled(isSending)
            }

            if isCustomOpen(question) {
                TextField("输入你的回答", text: customBinding(question), axis: .vertical)
                    .font(DshFont.body)
                    .lineLimit(1...4)
                    .padding(DshSpacing.s)
                    .background(DshColor.elevated)
                    .clipShape(RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous)
                            .strokeBorder(DshColor.hairline, lineWidth: 1)
                    )
                    .disabled(isSending)
                    .accessibilityLabel("自定义回答")
            }
        }
    }

    private func optionRow(_ question: QuestionRequest.Question, option: QuestionRequest.Option) -> some View {
        let selected = isSelected(question, option: option)
        let multi = question.multiSelect
        let symbol: String = {
            if multi {
                return selected ? "checkmark.square.fill" : "square"
            }
            return selected ? "largecircle.fill.circle" : "circle"
        }()

        return Button {
            toggle(question, option: option)
        } label: {
            HStack(alignment: .top, spacing: DshSpacing.s) {
                Image(systemName: symbol)
                    .font(DshFont.body)
                    .foregroundColor(selected ? DshColor.accent : DshColor.textSecondary)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                        .font(selected ? DshFont.bodyEmphasized : DshFont.body)
                        .foregroundColor(DshColor.text)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if let description = option.description?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !description.isEmpty {
                        Text(description)
                            .font(DshFont.caption)
                            .foregroundColor(DshColor.textSecondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(DshSpacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? DshColor.accent.opacity(0.12) : DshColor.elevated)
            .clipShape(RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DshRadius.m, style: .continuous)
                    .strokeBorder(selected ? DshColor.accent.opacity(0.5) : DshColor.hairline, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isSending)
        .accessibilityLabel(option.label)
        .accessibilityValue(selected ? "已选中" : "未选中")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint(multi ? "多选，可切换" : "单选")
    }

    private var actionButtons: some View {
        HStack(spacing: DshSpacing.m) {
            Button {
                decline()
            } label: {
                BusyButtonLabel(title: "不回答", busy: isDeclining, busyText: "提交中")
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(isSending)
            .accessibilityHint("明确放弃回答，这个请求会结束")

            Button {
                submit()
            } label: {
                BusyButtonLabel(title: "提交", busy: isSending && !isDeclining, busyText: "提交中")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(isSending || !isComplete)
            .accessibilityHint(isComplete ? "发送所有答案" : "每个问题都需要先选一个选项或填写回答")
        }
    }

    // MARK: State helpers

    private func questionMeta(_ question: QuestionRequest.Question, index: Int, total: Int) -> String {
        var parts: [String] = []
        if total > 1 {
            parts.append("第 \(index + 1) 题")
        }
        if let header = question.header?.trimmingCharacters(in: .whitespacesAndNewlines), !header.isEmpty {
            parts.append(header)
        }
        parts.append(question.multiSelect ? "多选" : "单选")
        return parts.joined(separator: " · ")
    }

    private func isSelected(_ question: QuestionRequest.Question, option: QuestionRequest.Option) -> Bool {
        selections[question.id]?.contains(option.label) == true
    }

    private func isCustomOpen(_ question: QuestionRequest.Question) -> Bool {
        customOpen[question.id] ?? question.options.isEmpty
    }

    private func toggle(_ question: QuestionRequest.Question, option: QuestionRequest.Option) {
        var picked = selections[question.id] ?? []
        if question.multiSelect {
            if picked.contains(option.label) {
                picked.remove(option.label)
            } else {
                picked.insert(option.label)
            }
        } else {
            picked = [option.label]
        }
        selections[question.id] = picked
    }

    private func customBinding(_ question: QuestionRequest.Question) -> Binding<String> {
        Binding(
            get: { customTexts[question.id] ?? "" },
            set: { customTexts[question.id] = $0 }
        )
    }

    private func buildAnswers() -> [QuestionAnswer] {
        request.questions.map { question in
            let picked = selections[question.id] ?? []
            // Keep the host's option order, not the tap order.
            let selected = question.options.map(\.label).filter { picked.contains($0) }
            var custom: String?
            if question.allowsCustom,
               let text = customTexts[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                custom = text
            }
            return QuestionAnswer(questionId: question.id, selected: selected, custom: custom)
        }
    }

    // MARK: Actions

    private func submit() {
        guard isComplete, !isSending else { return }
        isSending = true
        let answers = buildAnswers()
        Task {
            await onAnswer(answers)
            isSending = false
        }
    }

    private func decline() {
        guard !isSending else { return }
        isDeclining = true
        isSending = true
        Task {
            await onReject()
            isDeclining = false
            isSending = false
        }
    }
}

// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// A deliberately small Markdown renderer.
//
// The client must not pull a Markdown dependency, and assistant replies are
// mostly prose with a little inline emphasis plus the occasional fenced block,
// list or heading. So: split into blocks line by line, then let
// `AttributedString(markdown:)` handle *inline* syntax (bold / italic / code /
// links), overriding the fonts it leaves behind.
//
// Fenced code gets monospace + horizontal scrolling instead of wrapping, which
// keeps long commands and stack traces readable on a phone.

import Foundation
import SwiftUI
import UIKit

// MARK: - Memoisation

/// A tiny bounded memo for the two pure-but-expensive steps of this renderer.
///
/// SwiftUI asked `MarkdownText.body` for its blocks on *every* evaluation, and a
/// streaming reply re-evaluates the row many times per second: a long answer was
/// therefore re-parsed — and every inline run re-attributed — dozens of times a
/// second, on the main thread. With the memo, re-rendering unchanged text is a
/// dictionary lookup, and a finished message is parsed once.
final class MarkdownMemo<Value> {
    private let lock = NSLock()
    private var values: [String: Value] = [:]
    private var keys: [String] = []
    private let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    func value(for key: String, _ make: () -> Value) -> Value {
        lock.lock()
        if let hit = values[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        // Parse outside the lock: this is the slow part and it must not serialise
        // other cache hits behind it.
        let made = make()

        lock.lock()
        if values.updateValue(made, forKey: key) == nil {
            keys.append(key)
            if keys.count > limit {
                let evicted = keys.removeFirst()
                values.removeValue(forKey: evicted)
            }
        }
        lock.unlock()
        return made
    }
}

// MARK: - Blocks

enum MarkdownBlock: Equatable {
    case paragraph(String)
    case heading(level: Int, text: String)
    case list([MarkdownListItem])
    case codeBlock(language: String?, code: String)
    case quote(String)
    case divider
}

struct MarkdownListItem: Equatable {
    let marker: String
    let text: String
    let depth: Int
}

enum MarkdownParser {
    private static let memo = MarkdownMemo<[MarkdownBlock]>(limit: 48)

    static func blocks(_ text: String) -> [MarkdownBlock] {
        memo.value(for: text) { parse(text) }
    }

    private static func parse(_ text: String) -> [MarkdownBlock] {
        let lines = text.components(separatedBy: .newlines)
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var index = 0

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            paragraph.removeAll()
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code block: consume until the closing fence (or EOF).
            if trimmed.hasPrefix("```") {
                flushParagraph()
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                index += 1
                while index < lines.count,
                      !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[index])
                    index += 1
                }
                if index < lines.count {
                    index += 1
                }
                blocks.append(.codeBlock(language: language.isEmpty ? nil : language, code: code.joined(separator: "\n")))
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }

            if trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix(while: { $0 == "#" }).count
                if hashes <= 6 {
                    let content = trimmed.dropFirst(hashes).trimmingCharacters(in: .whitespaces)
                    if !content.isEmpty {
                        flushParagraph()
                        blocks.append(.heading(level: hashes, text: content))
                        index += 1
                        continue
                    }
                }
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quote: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix(">") else { break }
                    var content = String(candidate.dropFirst())
                    if content.hasPrefix(" ") {
                        content.removeFirst()
                    }
                    quote.append(content)
                    index += 1
                }
                blocks.append(.quote(quote.joined(separator: "\n")))
                continue
            }

            if line.trimmingCharacters(in: .whitespaces) == "---" || line.trimmingCharacters(in: .whitespaces) == "***" {
                flushParagraph()
                blocks.append(.divider)
                index += 1
                continue
            }

            if let first = listItem(line) {
                flushParagraph()
                var items: [MarkdownListItem] = [first]
                index += 1
                while index < lines.count, let next = listItem(lines[index]) {
                    items.append(next)
                    index += 1
                }
                blocks.append(.list(items))
                continue
            }

            paragraph.append(line)
            index += 1
        }

        flushParagraph()
        return blocks
    }

    /// "- x" / "* x" / "+ x" / "1. x" / "2) x", with two-space indentation depth.
    private static func listItem(_ line: String) -> MarkdownListItem? {
        let expanded = line.replacingOccurrences(of: "\t", with: "  ")
        let indent = expanded.prefix(while: { $0 == " " }).count
        let depth = max(0, indent / 2)
        let trimmed = expanded.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            let marker = String(trimmed.prefix(1))
            let text = String(trimmed.dropFirst(2))
            return MarkdownListItem(marker: marker, text: text, depth: depth)
        }

        var digits = ""
        var rest = Substring(trimmed)
        while let first = rest.first, first.isNumber {
            digits.append(first)
            rest = rest.dropFirst()
        }
        if !digits.isEmpty, rest.hasPrefix(". ") || rest.hasPrefix(") ") {
            return MarkdownListItem(marker: digits + ".", text: String(rest.dropFirst(2)), depth: depth)
        }
        return nil
    }
}

// MARK: - Inline styling

enum InlineMarkdown {
    private static let memo = MarkdownMemo<AttributedString>(limit: 512)

    static func attributed(_ text: String) -> AttributedString {
        memo.value(for: text) { build(text) }
    }

    private static func build(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        var attributed = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)

        // Collect first: mutating `attributed` while iterating `runs` is invalid.
        var plan: [(range: Range<AttributedString.Index>, intent: InlinePresentationIntent, link: URL?)] = []
        for run in attributed.runs {
            plan.append((run.range, run.inlinePresentationIntent ?? [], run.link))
        }

        for item in plan {
            let isCode = item.intent.contains(.code)
            let isStrong = item.intent.contains(.stronglyEmphasized)
            let isEmph = item.intent.contains(.emphasized)

            var font: Font
            switch (isCode, isStrong) {
            case (true, true):
                font = .system(.body, design: .monospaced, weight: .semibold)
            case (true, false):
                font = .system(.body, design: .monospaced)
            case (false, true):
                font = .system(.body, weight: .semibold)
            case (false, false):
                font = .system(.body)
            }
            if isEmph {
                font = font.italic()
            }

            attributed[item.range].font = font
            if isCode {
                attributed[item.range].backgroundColor = DshColor.codeBackground
            }
            if item.link != nil {
                attributed[item.range].foregroundColor = DshColor.accent
            }
        }
        return attributed
    }
}

// MARK: - View

struct MarkdownText: View {
    let text: String
    var isSelectable: Bool = true

    private var blocks: [MarkdownBlock] {
        MarkdownParser.blocks(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.s) {
            ForEach(blocks.indices, id: \.self) { index in
                view(for: blocks[index])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .paragraph(let text):
            inlineText(text, font: DshFont.body)
        case .heading(let level, let text):
            inlineText(text, font: headingFont(level))
        case .quote(let text):
            HStack(alignment: .top, spacing: DshSpacing.s) {
                Rectangle()
                    .fill(DshColor.separator)
                    .frame(width: 3)
                inlineText(text, font: DshFont.callout)
                    .foregroundColor(DshColor.textSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .list(let items):
            VStack(alignment: .leading, spacing: DshSpacing.xxs) {
                ForEach(items.indices, id: \.self) { index in
                    let item = items[index]
                    HStack(alignment: .firstTextBaseline, spacing: DshSpacing.s) {
                        Text(item.marker)
                            .font(DshFont.monoFootnote)
                            .foregroundColor(DshColor.textSecondary)
                            .frame(minWidth: 18, alignment: .trailing)
                        inlineText(item.text, font: DshFont.body)
                    }
                    .padding(.leading, CGFloat(item.depth) * DshSpacing.l)
                }
            }
        case .codeBlock(let language, let code):
            CodeBlockView(language: language, code: code)
        case .divider:
            Divider().overlay(DshColor.hairline)
        }
    }

    @ViewBuilder
    private func inlineText(_ text: String, font: Font) -> some View {
        let attributed = InlineMarkdown.attributed(text)
        if isSelectable {
            Text(attributed)
                .font(font)
                .foregroundColor(DshColor.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(attributed)
                .font(font)
                .foregroundColor(DshColor.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return DshFont.title2
        case 2: return DshFont.title3
        case 3: return DshFont.headline
        default: return DshFont.subheadlineEmphasized
        }
    }
}

/// Fenced code: monospace, one line per row, horizontal scroll, copy button.
///
/// `fixedSize(horizontal: true)` pins the width to the longest line, so a block
/// holding a few MB (a base64 blob or a full log) would freeze layout on the main
/// thread. Below the cap the text wraps instead; the cap is a render budget, not a
/// product limit, and the copy button still carries the full source.
struct CodeBlockView: View {
    let language: String?
    let code: String
    @State private var copied = false

    /// Render budget, not a product limit: width follows the longest line, so a few
    /// MB of text would freeze layout on the main thread. Past the cap we render the
    /// head and say so below the scroll area; copy still uses the full `code`.
    private static let layoutCap = 20_000

    /// The head we actually lay out, and whether anything was dropped.
    private var layoutText: String {
        code.count > Self.layoutCap ? String(code.prefix(Self.layoutCap)) : code
    }

    private var isTruncated: Bool { code.count > Self.layoutCap }

    var body: some View {
        VStack(alignment: .leading, spacing: DshSpacing.xs) {
            HStack(spacing: DshSpacing.s) {
                if let language, !language.isEmpty {
                    Text(language)
                        .font(DshFont.monoCaption2)
                        .foregroundColor(DshColor.textTertiary)
                }
                Spacer(minLength: 0)
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(DshFont.caption2)
                        .foregroundColor(DshColor.textSecondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(copied ? "已复制代码" : "复制代码")
            }

            ScrollView(.horizontal, showsIndicators: true) {
                Text(layoutText)
                    .font(DshFont.monoFootnote)
                    .foregroundColor(DshColor.codeText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: !isTruncated, vertical: false)
                    .padding(.bottom, 2)
            }

            if isTruncated {
                Text("内容过长，仅显示前 \(Self.layoutCap) 个字符")
                    .font(DshFont.caption2)
                    .foregroundColor(DshColor.textTertiary)
            }
        }
        .padding(DshSpacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DshColor.codeBackground)
        .clipShape(RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DshRadius.s, style: .continuous)
                .strokeBorder(DshColor.codeBorder, lineWidth: DshMetrics.hairline)
        )
    }
}

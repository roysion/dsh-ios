// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// A tiny in-memory log the Settings screen can export for bug reports.
//
// The bundle is *redacted by construction*: tokens, bearer headers and
// token-shaped strings are replaced before they are ever stored, and the export
// also redacts again in case a caller recorded a raw payload.
//
// The buffer is bounded (a log ring buffer, not a product limit). The bound is a
// property, so a caller can raise or lower it; nothing else in this app caps a
// list of hosts, sessions or items.

import Foundation

/// One recorded line.
struct DiagnosticsEntry: Identifiable, Equatable {
    let id: UUID
    let at: Date
    let category: String
    let message: String
}

@MainActor
final class DiagnosticsLog: ObservableObject {
    static let shared = DiagnosticsLog()

    /// Ring-buffer size. Not a product limit: raise it if a longer window is useful.
    var capacity: Int = 400

    @Published private(set) var entries: [DiagnosticsEntry] = []

    private init() {}

    func record(_ category: String, _ message: String) {
        let entry = DiagnosticsEntry(
            id: UUID(),
            at: Date(),
            category: category,
            message: Self.redact(message)
        )
        entries.append(entry)
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
    }

    func clear() {
        entries.removeAll()
    }

    /// A copy-pasteable report. `host`/`fingerprint` are optional so the bundle
    /// can be exported even when nothing is connected.
    func export(host: HostRef?, status: HostStatus?, fingerprint: String?, appVersion: String) -> String {
        var lines: [String] = []
        lines.append("DSH iOS diagnostics")
        lines.append("generated: \(RelativeTime.full(Date()))")
        lines.append("app: \(appVersion)")
        lines.append("")
        lines.append("## host")
        if let host {
            lines.append("kind: \(host.kind.rawValue)")
            lines.append("id: \(host.id)")
            lines.append("name: \(host.name ?? "-")")
        } else {
            lines.append("none selected")
        }
        if let status {
            lines.append("online: \(status.online)")
            lines.append("lastSeen: \(status.lastSeen.map { RelativeTime.full($0) } ?? "-")")
            lines.append("version: \(status.version ?? "-")")
            lines.append("keyChanged: \(status.keyChanged)")
            if let error = status.error {
                lines.append("error: \(error.code) \(error.message)")
            }
        }
        if let fingerprint {
            lines.append("fingerprint: \(fingerprint)")
        }
        lines.append("")
        lines.append("## log (\(entries.count) entries)")
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for entry in entries {
            lines.append("\(formatter.string(from: entry.at)) [\(entry.category)] \(entry.message)")
        }
        return Self.redact(lines.joined(separator: "\n"))
    }

    // MARK: - Redaction

    private static let tokenPatterns: [String] = [
        // dsh1.<instanceId>.<token> pairing keys
        #"dsh1\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+"#,
        // Bearer <token>
        #"(?i)bearer\s+[A-Za-z0-9_\-\.=]+"#,
        // JSON-ish "deviceToken":"…" / token fields
        #"(?i)"(deviceToken|sessionToken|token|authorization|pairingToken)"\s*:\s*"[^"]*""#,
        // base64url blobs of 32+ chars (device tokens are 43)
        #"\b[A-Za-z0-9_\-]{32,}\b"#
    ]

    private static let compiledPatterns: [NSRegularExpression] = tokenPatterns.compactMap {
        try? NSRegularExpression(pattern: $0, options: [])
    }

    static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        for pattern in compiledPatterns {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = pattern.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "<redacted>")
        }
        return result
    }
}

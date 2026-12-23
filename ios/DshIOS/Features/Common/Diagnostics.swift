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

    /// Last rendered report, keyed by everything that feeds it (see `export`).
    private var exportCache: (key: String, text: String)?

    /// The log is also appended to this file.
    ///
    /// The failures worth diagnosing end in a force-quit (a frozen screen cannot
    /// export anything), and an in-memory ring buffer dies with the process. On
    /// disk the history survives, so the report exported after the next launch
    /// still shows what happened before the freeze.
    /// Serial, off the main actor: appending must never be able to slow a frame.
    private let queue = DispatchQueue(label: "dev.dshios.diagnostics", qos: .utility)

    private init() {
        loadFromDisk()
    }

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
        appendToDisk(entry)
    }

    func clear() {
        entries.removeAll()
        queue.async { [fileURL] in
            guard let fileURL else { return }
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    // MARK: - On-disk history

    private var fileURL: URL? { DiagnosticsFile.url }

    private func appendToDisk(_ entry: DiagnosticsEntry) {
        let line = DiagnosticsFile.line(at: entry.at, category: entry.category, message: entry.message)
        queue.async { DiagnosticsFile.append(line) }
    }

    /// Replays the tail of the file into the in-memory ring at launch.
    private func loadFromDisk() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8) else { return }
        let lines = text.split(separator: "\n").suffix(capacity)
        for line in lines {
            // `<timestamp> [category] message`
            guard let open = line.firstIndex(of: "["),
                  let close = line.lastIndex(of: "]"),
                  close > open else { continue }
            let stamp = line[line.startIndex..<open].trimmingCharacters(in: .whitespaces)
            let category = line[line.index(after: open)..<close]
            let message = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            entries.append(DiagnosticsEntry(
                id: UUID(),
                at: DiagnosticsFile.formatter.date(from: stamp) ?? Date(),
                category: String(category),
                message: message
            ))
        }
    }

    /// A copy-pasteable report. `host`/`fingerprint` are optional so the bundle
    /// can be exported even when nothing is connected.
    func export(host: HostRef?, status: HostStatus?, fingerprint: String?, appVersion: String) -> String {
        // The Settings screen evaluates this several times per body pass (share
        // item, copy button, log row) and every evaluation redacts the whole ring
        // buffer with four regexes. Cache on everything that can change the text.
        let key = "\(entries.count)|\(host?.id ?? "-")|\(appVersion)|\(status?.state.rawValue ?? "-")|\(fingerprint ?? "-")"
        if let cache = exportCache, cache.key == key {
            return cache.text
        }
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
        let text = Self.redact(lines.joined(separator: "\n"))
        exportCache = (key: key, text: text)
        return text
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

// MARK: - File side

/// The on-disk half of `DiagnosticsLog`, deliberately outside the `@MainActor`
/// class: appends run on a background queue (and from the stall watchdog) and
/// must not touch actor state.
enum DiagnosticsFile {
    static let capBytes = 256 * 1024

    static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static var url: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let directory = base.appendingPathComponent("DshIOS", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory.appendingPathComponent("diagnostics.log")
    }

    static func line(at date: Date, category: String, message: String) -> String {
        "\(formatter.string(from: date)) [\(category)] \(message)"
    }

    /// Appends one already-formatted line, rotating when the file gets too big.
    static func append(_ line: String) {
        guard let url, let data = (line + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            if handle.offsetInFile > UInt64(capBytes) {
                rotate(url)
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Keeps the newest half of an oversized file, aligned to a line boundary.
    static func rotate(_ fileURL: URL) {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let keep = capBytes / 2
        guard data.count > keep else { return }
        var tail = data.suffix(keep)
        if let newline = tail.firstIndex(of: UInt8(ascii: "\n")) {
            tail = tail[tail.index(after: newline)...]
        }
        try? Data(tail).write(to: fileURL, options: .atomic)
    }
}

// MARK: - Stall watchdog

/// Notices when the main thread stops answering, from a background queue.
///
/// A freeze is the one failure this app cannot report on its own: there is no
/// error, no crash, and the export button lives on the frozen screen. The
/// heartbeat is a main-run-loop timer — a blocked main thread stops it — and the
/// sampler runs off-main, so it can still append to the persisted log. The report
/// exported after the next launch then says *when* the main thread died and for
/// how long, which is usually enough to name the phase.
///
/// The heartbeat and the sampler share one lock-protected `Date`; nothing here
/// allocates on the main thread's critical path.
final class MainThreadWatchdog {
    static let shared = MainThreadWatchdog()

    /// Seconds without a beat before it counts as a stall.
    private let threshold: TimeInterval = 5
    /// Seconds between "still stalled" reminders while a stall continues.
    private let reminder: TimeInterval = 15

    private let lock = NSLock()
    private var lastBeat = Date()
    private var stallBegan: Date?
    private var lastReminder = Date.distantPast
    private var sampler: DispatchSourceTimer?
    private var heartbeat: Timer?

    /// Starts the heartbeat and the sampler. Call on the main thread, once.
    func start() {
        guard sampler == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { _ in
            MainThreadWatchdog.shared.beat()
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer

        let source = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dev.dshios.watchdog"))
        source.schedule(deadline: .now() + 1, repeating: 1)
        source.setEventHandler { [weak self] in self?.sample() }
        source.resume()
        sampler = source
    }

    private func beat() {
        lock.lock()
        lastBeat = Date()
        lock.unlock()
    }

    private func sample() {
        let now = Date()
        lock.lock()
        let silence = now.timeIntervalSince(lastBeat)
        var line: String?
        if silence >= threshold {
            if stallBegan == nil {
                stallBegan = lastBeat
                lastReminder = now
                line = DiagnosticsFile.line(
                    at: now,
                    category: "stall",
                    message: "main thread unresponsive since \(DiagnosticsFile.formatter.string(from: lastBeat))")
            } else if now.timeIntervalSince(lastReminder) >= reminder {
                lastReminder = now
                line = DiagnosticsFile.line(
                    at: now,
                    category: "stall",
                    message: "main thread still unresponsive for \(Int(silence))s")
            }
        } else if let began = stallBegan {
            stallBegan = nil
            line = DiagnosticsFile.line(
                at: now,
                category: "stall",
                message: "main thread recovered after \(String(format: "%.1f", now.timeIntervalSince(began)))s")
        }
        lock.unlock()
        if let line {
            DiagnosticsFile.append(line)
        }
    }
}

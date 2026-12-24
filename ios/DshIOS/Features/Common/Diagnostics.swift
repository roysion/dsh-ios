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
    /// Bumped whenever the ring buffer changes.
    ///
    /// `entries.count` alone is not a cache key: once the ring is full every new
    /// line replaces an old one and the count never moves again, so the export
    /// would have kept returning the report it rendered minutes earlier.
    private var sequence = 0

    /// The log is also appended to this file.
    ///
    /// The failures worth diagnosing end in a force-quit (a frozen screen cannot
    /// export anything), and an in-memory ring buffer dies with the process. On
    /// disk the history survives, so the report exported after the next launch
    /// still shows what happened before the freeze.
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
        sequence += 1
        appendToDisk(entry)
    }

    func clear() {
        entries.removeAll()
        sequence += 1
        DiagnosticsFile.clear()
    }

    // MARK: - On-disk history

    private var fileURL: URL? { DiagnosticsFile.url }

    private func appendToDisk(_ entry: DiagnosticsEntry) {
        let line = DiagnosticsFile.line(at: entry.at, category: entry.category, message: entry.message)
        DiagnosticsFile.append(line)
    }

    /// Replays the tail of the file into the in-memory ring at launch.
    private func loadFromDisk() {
        // Only the tail is replayed: the file is capped at 256 KB and the ring
        // keeps the newest `capacity` lines anyway, so reading all of it bought
        // nothing and cost a quarter-megabyte read on the startup path.
        guard let text = DiagnosticsFile.readTail(maxBytes: 64 * 1024) else { return }
        for line in text.split(separator: "\n").suffix(capacity) {
            // `<timestamp> [category] message`. A category never contains "]", so
            // the first "] " closes it. Searching for the *last* "]" cut a message
            // that itself contains brackets into the category.
            guard let open = line.firstIndex(of: "["),
                  let close = line.range(
                    of: "] ", range: line.index(after: open)..<line.endIndex)?.lowerBound
            else { continue }
            let stamp = line[line.startIndex..<open].trimmingCharacters(in: .whitespaces)
            let category = line[line.index(after: open)..<close]
            let message = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
            entries.append(DiagnosticsEntry(
                id: UUID(),
                at: DiagnosticsFile.date(from: stamp) ?? Date(),
                category: String(category),
                message: message
            ))
        }
        sequence += 1
    }

    /// A copy-pasteable report. `host`/`fingerprint` are optional so the bundle
    /// can be exported even when nothing is connected.
    func export(host: HostRef?, status: HostStatus?, fingerprint: String?, appVersion: String) -> String {
        // The Settings screen evaluates this several times per body pass (share
        // item, copy button, log row) and every evaluation redacts the whole ring
        // buffer with four regexes. Cache on everything that can change the text.
        let key = "\(sequence)|\(entries.count)|\(host?.id ?? "-")|\(appVersion)|\(status?.state.rawValue ?? "-")|\(fingerprint ?? "-")"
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
        for entry in entries {
            lines.append("\(DiagnosticsFile.formatted(entry.at)) [\(entry.category)] \(entry.message)")
        }
        let text = Self.redact(lines.joined(separator: "\n"))
        exportCache = (key: key, text: text)
        return text
    }

    // MARK: - Redaction

    /// Writes the report next to a `.txt` name and hands back the file.
    ///
    /// `ShareLink(item: String)` gives the sheet a bare string, and what lands is up
    /// to the destination: Files saved it without an extension and AirDrop peers saw
    /// a generic text item, which is useless for a bug report that has to be read
    /// later. A named `.txt` file also copies to iCloud Drive / Files as a document.
    /// @param host - the selected host, for the header.
    /// @param status - its last status, for the header.
    /// @param fingerprint - the pinned key fingerprint, when known.
    /// @param appVersion - `0.1.13 (25)`.
    /// @returns the file URL, or `nil` when the temporary directory cannot be written.
    func exportFile(
        host: HostRef?,
        status: HostStatus?,
        fingerprint: String?,
        appVersion: String,
        now: Date = Date()
    ) -> URL? {
        let text = export(host: host, status: status, fingerprint: fingerprint, appVersion: appVersion)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dsh-ios-diagnostics-\(Self.fileStamp(now)).txt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    /// `20261224-195233`: sortable, readable, and unique enough for a share target.
    /// @param date - the moment the report was produced.
    /// @returns the stamp used in the file name.
    static func fileStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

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

    /// The one queue that touches the file.
    ///
    /// Appends arrive from the main actor (`DiagnosticsLog`) *and* from the stall
    /// watchdog's own queue. Two producers opened the same `FileHandle`, seeked to
    /// the end and wrote independently, so lines could interleave or vanish —
    /// exactly the records that matter after a freeze.
    private static let queue = DispatchQueue(label: "dev.dshios.diagnostics.file", qos: .utility)

    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// `ISO8601DateFormatter` is not thread-safe, and formatting happens on the
    /// main actor and on the watchdog queue.
    private static let formatterLock = NSLock()

    /// The timestamp shape used on every line.
    static func formatted(_ date: Date) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return formatter.string(from: date)
    }

    /// Parses a timestamp written by ``formatted(_:)``.
    static func date(from text: String) -> Date? {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        return formatter.date(from: text)
    }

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
        "\(formatted(date)) [\(category)] \(message)"
    }

    /// Appends one already-formatted line, rotating when the file gets too big.
    static func append(_ line: String) {
        queue.async { write(line) }
    }

    /// Deletes the file (serialised with the appends).
    static func clear() {
        queue.async {
            guard let fileURL = url else { return }
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    /// The last `maxBytes` of the file, decoded and trimmed to a whole line.
    ///
    /// Called once at launch. Bounded on purpose: the caller replays it into a
    /// ring buffer with a fixed capacity, so the rest of the file could never be
    /// shown, and the read runs on whatever queue the caller is on.
    static func readTail(maxBytes: Int) -> String? {
        guard let fileURL = url,
              let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        do {
            try handle.seek(toOffset: start)
        } catch {
            return nil
        }
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return nil }
        var text = String(decoding: data, as: UTF8.self)
        if start > 0, let newline = text.firstIndex(of: "\n") {
            // The window almost always starts mid-line; that fragment is not a
            // record and would parse into a category named after half a message.
            text = String(text[text.index(after: newline)...])
        }
        return text
    }

    /// The actual append; only ever runs on ``queue``.
    private static func write(_ line: String) {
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

    /// Forgets the current silence window, without logging anything.
    ///
    /// A suspended app, a backgrounded app or a debugger pause is not a freeze.
    /// Without this the first tick after the app came back saw hours of "silence"
    /// and wrote a phantom multi-hour stall into the log, which is exactly the
    /// entry that would bury a real one in the next export.
    func reset() {
        lock.lock()
        lastBeat = Date()
        stallBegan = nil
        lastReminder = Date.distantPast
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
                    message: "main thread unresponsive since \(DiagnosticsFile.formatted(lastBeat))")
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

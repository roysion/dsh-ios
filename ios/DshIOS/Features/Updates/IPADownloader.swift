// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Fetches the new `.ipa` with byte-level progress and puts it somewhere stable.
//
// The file is written to `Caches/Updates/DshIOS-<version>.ipa`: it is a
// re-downloadable artifact, not user data, so caches is the honest location
// (iOS may reclaim it, and then the user simply taps 更新 again).
//
// Two rules the transfer must respect:
// * the delegate's temporary file is deleted as soon as `didFinishDownloadingTo`
//   returns, so it is moved to a staged path *synchronously inside that
//   callback* and installed into its final name afterwards;
// * the final name only ever appears complete — `install` moves/replaces
//   atomically, so nothing can share a half-written IPA.

import Combine
import Foundation

// MARK: - Progress

/// One progress sample. Plain values so the UI can format them without knowing
/// anything about URLSession.
struct DownloadProgress: Equatable, Sendable {
    var bytesReceived: Int64
    var bytesExpected: Int64
    /// Recent throughput in bytes/second; `0` until the first meaningful sample.
    var bytesPerSecond: Double

    static let zero = DownloadProgress(bytesReceived: 0, bytesExpected: 0, bytesPerSecond: 0)

    /// 0…1, or `0` when the server did not send `Content-Length`.
    var fraction: Double {
        guard bytesExpected > 0 else { return 0 }
        let value = Double(bytesReceived) / Double(bytesExpected)
        return min(1, max(0, value))
    }

    var isIndeterminate: Bool { bytesExpected <= 0 }

    var percentText: String {
        isIndeterminate ? "—" : "\(Int((fraction * 100).rounded()))%"
    }

    /// `"12.4 MB / 38.1 MB"`. Expected is unknown → just the received side.
    var byteCountText: String {
        guard bytesExpected > 0 else { return DownloadProgress.byteText(bytesReceived) }
        return "\(DownloadProgress.byteText(bytesReceived)) / \(DownloadProgress.byteText(bytesExpected))"
    }

    var speedText: String {
        guard bytesPerSecond > 1024 else { return "—" }
        return "\(DownloadProgress.byteText(Int64(bytesPerSecond)))/s"
    }

    /// Remaining time at the current rate, or `nil` when it cannot be estimated.
    var remainingText: String? {
        guard bytesPerSecond > 1024, bytesExpected > bytesReceived else { return nil }
        let seconds = Double(bytesExpected - bytesReceived) / bytesPerSecond
        guard seconds.isFinite, seconds > 0, seconds < 60 * 60 else { return nil }
        return "约 \(Int(seconds.rounded(.up))) 秒"
    }

    static func byteText(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        return formatter.string(fromByteCount: max(0, bytes))
    }
}

// MARK: - Files

/// Where downloads live and how they are moved into place. A plain enum with
/// static helpers so both the main-actor downloader and the (nonisolated)
/// URLSession delegate callbacks can use it.
enum UpdateFileStore {
    /// `Caches/Updates/` — re-downloadable artifacts, not user data.
    static var updatesDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Updates", isDirectory: true)
    }

    /// `Documents/` — the only directory `UIFileSharingEnabled` exposes to the
    /// Files app, used by "在文件中显示".
    static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    /// `DshIOS-<version>.ipa`, e.g. `DshIOS-1.2.3.ipa`.
    static func fileName(for version: AppVersion) -> String {
        "DshIOS-\(version.description).ipa"
    }

    static func destinationURL(for version: AppVersion) throws -> URL {
        let directory = updatesDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(fileName(for: version), isDirectory: false)
    }

    static func existingFile(for version: AppVersion) -> URL? {
        let url = updatesDirectory.appendingPathComponent(fileName(for: version))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Where a transfer's bytes are staged before the checksum gate accepts them.
    /// @param identifier - URLSession task identifier.
    /// @returns the staging path (the file may not exist yet).
    static func stagedURL(for identifier: Int) -> URL {
        updatesDirectory.appendingPathComponent("\(identifier)-download.staging.ipa")
    }

    /// Moves URLSession's temporary file to a staged path. Must run synchronously
    /// inside `didFinishDownloadingTo`, before iOS deletes the temporary file.
    static func stage(_ location: URL, identifier: Int) throws -> URL {
        let directory = updatesDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = stagedURL(for: identifier)
        try? FileManager.default.removeItem(at: staged)
        try FileManager.default.moveItem(at: location, to: staged)
        return staged
    }

    /// Atomically installs a staged file under its final name.
    static func install(staged: URL, at destination: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if manager.fileExists(atPath: destination.path) {
            do {
                _ = try manager.replaceItemAt(destination, withItemAt: staged, backupItemName: nil, options: [])
                return
            } catch {
                // Fall through to a plain move; `replaceItemAt` is stricter than
                // the file systems an iPhone can present.
                try? manager.removeItem(at: destination)
            }
        }
        try manager.moveItem(at: staged, to: destination)
    }

    /// Deletes every other downloaded IPA (and any leftover staging file) so the
    /// cache holds exactly the build the user is about to install.
    static func prune(keeping destination: URL) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: updatesDirectory.path) else {
            return
        }
        let keep = destination.lastPathComponent
        for name in names where name != keep {
            let lowercased = name.lowercased()
            guard lowercased.hasSuffix(".ipa") || lowercased.hasSuffix(".zip")
                || lowercased.hasSuffix(".part") else { continue }
            try? manager.removeItem(at: updatesDirectory.appendingPathComponent(name))
        }
    }

    static func removeDownloadedFile(for version: AppVersion) {
        let url = updatesDirectory.appendingPathComponent(fileName(for: version))
        try? FileManager.default.removeItem(at: url)
    }

    static func discard(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Copies the finished IPA into `Documents/Updates/` so it stays browsable in
    /// the Files app (that is what `UIFileSharingEnabled` exposes) after the
    /// share sheet is dismissed.
    static func exportToDocuments(_ url: URL) throws -> URL {
        let manager = FileManager.default
        let directory = documentsDirectory.appendingPathComponent("Updates", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(url.lastPathComponent)
        if manager.fileExists(atPath: destination.path) {
            try? manager.removeItem(at: destination)
        }
        try manager.copyItem(at: url, to: destination)
        return destination
    }
}

// MARK: - Downloader

/// `URLSessionDownloadDelegate`-based downloader with cancel and byte progress.
///
/// The class is `@MainActor` for its published state; the delegate callbacks are
/// `nonisolated` (URLSession calls them on its own queue) and hop back to the
/// main actor before touching any state.
///
/// The session keeps a strong reference to this delegate, and the app creates
/// exactly one downloader for its lifetime, so the cycle is intentional.
@MainActor
final class IPADownloader: NSObject, ObservableObject {

    @Published private(set) var progress: DownloadProgress = .zero
    @Published private(set) var isDownloading: Bool = false

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 15 * 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        // A download is a one-shot transfer; keep it off the shared session so a
        // cancelled task cannot disturb any other request in this app.
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    private var task: URLSessionDownloadTask?
    private var currentTaskIdentifier: Int?
    private var destinationURL: URL?
    private var expectedBytes: Int64 = 0
    private var startedAt: Date?
    private var continuation: CheckedContinuation<URL, Error>?
    private var cancelRequested = false
    /// Timestamp of the last published progress sample, used to coalesce the
    /// delegate's per-chunk callbacks down to a UI-friendly rate.
    private var lastProgressAt: Date?

    /// The IPA already on disk for `version`, if the previous download survived.
    func existingFile(for version: AppVersion) -> URL? {
        UpdateFileStore.existingFile(for: version)
    }

    /// Downloads the release's IPA, installs it under
    /// `Caches/Updates/DshIOS-<version>.ipa` and returns that URL.
    ///
    /// Only returns once the file is complete and in place; throws `UpdateError`
    /// for cancellation, transport, and file-system failures.
    func download(_ release: UpdateRelease) async throws -> URL {
        cancel()
        cancelRequested = false

        let destination = try UpdateFileStore.destinationURL(for: release.version)
        destinationURL = destination
        expectedBytes = release.ipa.size ?? 0
        progress = DownloadProgress(bytesReceived: 0, bytesExpected: expectedBytes, bytesPerSecond: 0)
        // Fresh throttle window per transfer; the first callback always lands.
        lastProgressAt = nil
        startedAt = Date()
        isDownloading = true

        var request = URLRequest(url: release.ipa.url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("DshIOS/\(release.versionText)", forHTTPHeaderField: "User-Agent")

        let task = session.downloadTask(with: request)
        self.task = task
        currentTaskIdentifier = task.taskIdentifier
        task.resume()

        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                if cancelRequested {
                    continuation.resume(throwing: UpdateError.cancelled)
                } else {
                    self.continuation = continuation
                }
            }
        }, onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        })
    }

    /// Stops the transfer. The awaiting `download(_:)` call throws
    /// `UpdateError.cancelled`; a no-op when nothing is running.
    func cancel() {
        cancelRequested = true
        if let identifier = currentTaskIdentifier {
            // A partial file would otherwise sit in Documents/Updates until the
            // next successful install prunes it.
            UpdateFileStore.discard(UpdateFileStore.stagedURL(for: identifier))
        }
        task?.cancel()
        task = nil
        currentTaskIdentifier = nil
        isDownloading = false
        let pending = continuation
        continuation = nil
        pending?.resume(throwing: UpdateError.cancelled)
    }

    // MARK: Main-actor continuation handling

    /// Coalesces progress publishes to ~10 Hz. A fast network can fire the
    /// delegate's `didWriteData` dozens of times a second; republishing
    /// `@Published progress` that often repaints the whole update screen for no
    /// visible gain. The final, 100% sample always lands — callers depend on it —
    /// so the throttle only skips in-flight samples.
    private static let progressInterval: TimeInterval = 0.1

    private func handleProgress(totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        // Not yet complete and inside the throttle window: drop this sample. The
        // last write still reaches us because the completion check exempts it.
        let finished = totalBytesExpectedToWrite > 0
            && totalBytesWritten >= totalBytesExpectedToWrite
        if !finished, let last = lastProgressAt,
           Date().timeIntervalSince(last) < Self.progressInterval {
            return
        }
        lastProgressAt = Date()
        let expected = max(expectedBytes, totalBytesExpectedToWrite)
        let elapsed = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        let speed = elapsed > 0.4 ? Double(totalBytesWritten) / elapsed : 0
        progress = DownloadProgress(
            bytesReceived: totalBytesWritten,
            bytesExpected: expected,
            bytesPerSecond: speed
        )
    }

    private func completeSuccessfully(identifier: Int, staged: URL) {
        guard identifier == currentTaskIdentifier else {
            // A cancelled transfer finished late: never install it.
            UpdateFileStore.discard(staged)
            return
        }
        guard let destination = destinationURL else {
            UpdateFileStore.discard(staged)
            finish(throwing: UpdateError.file("下载目录不可用，无法保存安装包。"))
            return
        }
        do {
            try UpdateFileStore.install(staged: staged, at: destination)
        } catch {
            UpdateFileStore.discard(staged)
            finish(throwing: UpdateError.file("无法保存下载的安装包：\(error.localizedDescription)"))
            return
        }
        UpdateFileStore.prune(keeping: destination)
        let finalBytes = progress.bytesExpected > 0 ? progress.bytesExpected : progress.bytesReceived
        progress = DownloadProgress(bytesReceived: finalBytes, bytesExpected: finalBytes, bytesPerSecond: 0)
        finish(with: destination)
    }

    private func completeWithFailure(identifier: Int, message: String, cancelled: Bool) {
        guard identifier == currentTaskIdentifier else { return }
        if cancelled {
            finish(throwing: UpdateError.cancelled)
        } else {
            finish(throwing: UpdateError.network("下载失败：\(message)"))
        }
    }

    private func finish(with url: URL) {
        isDownloading = false
        task = nil
        currentTaskIdentifier = nil
        let pending = continuation
        continuation = nil
        pending?.resume(returning: url)
    }

    private func finish(throwing error: Error) {
        isDownloading = false
        task = nil
        currentTaskIdentifier = nil
        let pending = continuation
        continuation = nil
        pending?.resume(throwing: error)
    }
}

// MARK: - URLSession delegate

extension IPADownloader: URLSessionDownloadDelegate {

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let identifier = downloadTask.taskIdentifier
        Task { @MainActor [weak self] in
            guard let self, identifier == self.currentTaskIdentifier else { return }
            self.handleProgress(
                totalBytesWritten: totalBytesWritten,
                totalBytesExpectedToWrite: totalBytesExpectedToWrite
            )
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let identifier = downloadTask.taskIdentifier
        // URLSession hands the body to this delegate even for a 404 page. Without
        // this check an error page is installed as the IPA and only the checksum
        // gate notices — or, on a release with no published checksum, nothing does.
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode
        if let status, !(200..<300).contains(status) {
            Task { @MainActor [weak self] in
                guard let self, identifier == self.currentTaskIdentifier else { return }
                self.finish(throwing: UpdateError.http(status))
            }
            return
        }
        do {
            // Synchronous: `location` is deleted as soon as this method returns.
            let staged = try UpdateFileStore.stage(location, identifier: identifier)
            Task { @MainActor [weak self] in
                self?.completeSuccessfully(identifier: identifier, staged: staged)
            }
        } catch {
            let message = error.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, identifier == self.currentTaskIdentifier else { return }
                self.finish(throwing: UpdateError.file("无法暂存下载的文件：\(message)"))
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let identifier = task.taskIdentifier
        // Success is finished from `didFinishDownloadingTo`; here only failures
        // (including cancellation) need an answer.
        guard let error else { return }
        let message = error.localizedDescription
        let cancelled = (error as? URLError)?.code == .cancelled
        Task { @MainActor [weak self] in
            self?.completeWithFailure(identifier: identifier, message: message, cancelled: cancelled)
        }
    }
}

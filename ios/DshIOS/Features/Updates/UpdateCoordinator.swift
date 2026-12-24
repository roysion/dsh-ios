// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The one object the update UI talks to.
//
// It owns the checker, the downloader and the presentation state (share sheet,
// banner visibility, alert copy), and it sequences the flow the user asked for:
//
//   1. `checkOnLaunch()` — one throttled GitHub poll per launch;
//   2. `startDownload()` — download with byte progress, then verify SHA-256;
//   3. on success the file is already installed atomically, so `shareItem` is set
//      and SwiftUI opens the system share sheet by itself.
//
// Everything happens on the main actor: `shareItem` must never be set while a
// partial file is still being written, and the share sheet must be presented
// after the file is fully in place.

import Combine
import Foundation

@MainActor
final class UpdateCoordinator: ObservableObject {

    /// The shape the banner should take; a small enum so the view can animate on
    /// transitions without diffing whole `UpdateRelease` values.
    enum BannerKind: Equatable {
        case hidden
        case available
        case downloading
        case ready
        case failed
    }

    /// The app-wide instance. `DshIOSApp` holds it with `@StateObject`, and
    /// `UpdateSettingsSection()` falls back to it when no coordinator is injected,
    /// so the settings screen and the banner always share one state machine.
    static let shared = UpdateCoordinator()

    let checker: UpdateChecker
    let downloader: IPADownloader

    /// Non-nil while the system share sheet should be on screen.
    @Published var shareItem: ShareItem?
    /// Copy for the failure alert (download or checksum problems).
    @Published var alertMessage: String?
    /// The user chose 稍后 / 跳过 for this release: keep the state, hide the banner.
    @Published private(set) var bannerDismissed = false
    /// True once the launch check was scheduled, so a scene change cannot repeat it.
    @Published private(set) var didCheckOnLaunch = false

    private var subscriptions: Set<AnyCancellable> = []
    /// The release the banner was last shown for, so a dismissal only hides that
    /// one version and a newer tag re-opens the card.
    private var lastOfferedVersion: String?
    /// Set when the user cancelled after the bytes had landed but before the
    /// checksum gate answered.
    private var cancelAfterDownload = false

    init(checker: UpdateChecker? = nil, downloader: IPADownloader? = nil) {
        self.checker = checker ?? UpdateChecker()
        self.downloader = downloader ?? IPADownloader()
        observe()
    }

    // MARK: Observation

    /// `UpdateChecker` and `IPADownloader` are separate `ObservableObject`s, and
    /// SwiftUI only observes the object it was handed. Forward both so a view that
    /// holds the coordinator re-renders for every phase/progress change.
    private func observe() {
        checker.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    // A different release on offer must be visible again even if
                    // the user dismissed the previous one.
                    let offered = self.checker.availableRelease?.versionText
                    if offered != self.lastOfferedVersion {
                        self.lastOfferedVersion = offered
                        if offered != nil { self.bannerDismissed = false }
                    }
                    self.objectWillChange.send()
                }
            }
            .store(in: &subscriptions)

        downloader.$progress
            .sink { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.checker.isDownloading else { return }
                    self.checker.markDownloading(progress)
                }
            }
            .store(in: &subscriptions)
    }

    // MARK: Derived state

    var phase: UpdatePhase { checker.phase }
    /// The newest release the feed knows about (also when it was skipped).
    var release: UpdateRelease? { checker.latestRelease }
    /// The release that should be offered for download right now.
    var availableRelease: UpdateRelease? { checker.availableRelease }
    var progress: DownloadProgress { downloader.progress }
    var currentVersionText: String { checker.currentVersionText }
    var lastChecked: Date? { checker.lastChecked }
    var skippedVersion: String? { checker.skippedVersion }
    var isChecking: Bool { checker.isChecking }
    var isDownloading: Bool { downloader.isDownloading }
    var failureMessage: String? { checker.failureMessage }
    var nextAllowedCheck: Date? { checker.nextAllowedCheck }
    /// The URL of the verified download, when there is one.
    var readyURL: URL? { checker.readyURL }

    var verification: UpdateChecker.Verification { checker.lastVerification }

    var bannerKind: BannerKind {
        switch checker.phase {
        case .available:
            return .available
        case .downloading:
            return .downloading
        case .ready:
            return .ready
        case .failed:
            return .failed
        case .idle, .checking:
            return .hidden
        }
    }

    var isBannerVisible: Bool {
        guard !bannerDismissed else { return false }
        return bannerKind != .hidden
    }

    // MARK: Intents

    /// Called from the app's first `.task`/`.onAppear`. At most once per launch;
    /// the persisted 30-minute throttle decides whether a request actually goes
    /// out.
    func checkOnLaunch() {
        guard !didCheckOnLaunch else { return }
        didCheckOnLaunch = true
        Task { await checker.check(force: false) }
    }

    /// Called whenever the app comes back to the foreground.
    ///
    /// A launch-only check means a release published while the app sits in the
    /// background is never offered until the next cold start; the checker's own
    /// 30-minute throttle still decides whether a request actually goes out.
    func checkOnForeground() {
        Task { await checker.check(force: false) }
    }

    /// The settings row's 检查更新 button: always asks the network, regardless of
    /// the throttle or a previous 跳过此版本.
    func checkNow() async {
        bannerDismissed = false
        await checker.check(force: true, respectingSkip: false)
    }

    /// Downloads the offered release, verifies it and opens the share sheet.
    func startDownload() async {
        guard case .available(let release) = checker.phase else { return }
        bannerDismissed = false
        alertMessage = nil
        checker.markDownloading(.zero)
        DiagnosticsLog.shared.record("updates", "download \(release.assetName) (\(release.versionText))")

        cancelAfterDownload = false
        do {
            let url = try await downloader.download(release)
            if cancelAfterDownload {
                // The user cancelled while the bytes were already on disk; the
                // checksum pass must not turn that into a "ready" card.
                cancelAfterDownload = false
                UpdateFileStore.discard(url)
                checker.restoreAvailable()
                DiagnosticsLog.shared.record("updates", "cancel honoured after transfer")
                return
            }
            // The file is installed and complete at this point; only now may the
            // checksum be verified and the share sheet opened.
            checker.markDownloading(downloader.progress)
            try await checker.verifyDownloadedAsset(at: url, release: release)
            if cancelAfterDownload {
                // 取消 can land during the checksum pass (seconds, for a 2 MB IPA):
                // the button looked dead because nothing checked again after the
                // verify, and the card turned into "ready" the user had asked to stop.
                cancelAfterDownload = false
                UpdateFileStore.discard(url)
                checker.restoreAvailable()
                DiagnosticsLog.shared.record("updates", "cancel honoured after verify")
                return
            }
            checker.markReady(at: url)
            shareItem = ShareItem(url: url, title: "DshIOS \(release.versionText)")
        } catch {
            handleFailure(error, release: release)
        }
    }

    /// Cancels an in-flight download (the card's 取消 button).
    ///
    /// The transfer can already be finished while the SHA-256 pass still runs;
    /// that window used to make the button do nothing at all.
    func cancel() {
        guard case .downloading = checker.phase else { return }
        DiagnosticsLog.shared.record("updates", "cancel requested")
        if downloader.isDownloading {
            cancelAfterDownload = true
            downloader.cancel()
            return
        }
        cancelAfterDownload = true
    }

    /// Re-opens the share sheet for the verified file (banner or settings row).
    func share() {
        guard case .ready(let url) = checker.phase else { return }
        // The verified file lives in Caches, which iOS may purge while the app is
        // backgrounded; a share sheet pointing at a deleted file fails silently in
        // AirDrop/SideStore.
        guard FileManager.default.fileExists(atPath: url.path) else {
            alertMessage = "安装包已经被系统清理了，重新下载一次即可。"
            checker.restoreAvailable()
            return
        }
        shareItem = ShareItem(url: url, title: release.map { "DshIOS \($0.versionText)" })
    }

    /// Hides the banner. A `.ready` file stays on disk, so the settings row can
    /// still offer it.
    func dismiss() {
        // Progress cannot be dismissed away; the user cancels instead.
        if case .downloading = checker.phase { return }
        if case .failed = checker.phase {
            checker.reset()
            alertMessage = nil
        }
        bannerDismissed = true
    }

    /// 跳过此版本: persisted, and launch checks stop offering it. The settings row
    /// keeps a 取消跳过 affordance.
    func skipThisVersion() {
        guard let release = checker.availableRelease ?? checker.latestRelease else { return }
        checker.skip(release)
        bannerDismissed = true
    }

    /// The settings row's 取消跳过: forget the skip and offer the release again.
    func clearSkip() {
        checker.clearSkip()
        bannerDismissed = false
    }

    /// After a failed download: offer the same release again without re-polling.
    func retry() {
        alertMessage = nil
        checker.restoreAvailable()
        bannerDismissed = false
    }

    /// Bring the banner back after 稍后 (used by the settings row).
    func reopenBanner() {
        bannerDismissed = false
    }

    func dismissAlert() {
        alertMessage = nil
    }

    // MARK: Failure handling

    private func handleFailure(_ error: Error, release: UpdateRelease) {
        let typed = UpdateCoordinator.updateError(from: error)
        switch typed {
        case .cancelled:
            UpdateFileStore.removeDownloadedFile(for: release.version)
            checker.restoreAvailable()
            DiagnosticsLog.shared.record("updates", "download cancelled")
        case .checksumMismatch:
            // Hard failure: the bytes are not the published build. Delete them so
            // nothing can hand a bad file to a signing tool.
            UpdateFileStore.removeDownloadedFile(for: release.version)
            checker.markFailed(typed.userMessage)
            alertMessage = typed.userMessage
            DiagnosticsLog.shared.record("updates", "checksum mismatch")
        default:
            checker.markFailed(typed.userMessage)
            alertMessage = typed.userMessage
            DiagnosticsLog.shared.record("updates", "download failed: \(typed.userMessage)")
        }
    }

    private static func updateError(from error: Error) -> UpdateError {
        if let typed = error as? UpdateError { return typed }
        if let urlError = error as? URLError, urlError.code == .cancelled { return .cancelled }
        return .network("下载失败：\(error.localizedDescription)")
    }
}

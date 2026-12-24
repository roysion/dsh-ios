// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// "Is there a newer build than the one I am running?"
//
// The client is sideloaded: `.github/workflows/ios-ipa.yml` attaches an
// UNSIGNED `DshIOS-unsigned.ipa` plus `SHA256SUMS` to a `v*` tag release, and
// `MARKETING_VERSION` is the tag with the leading `v` stripped
// (`${GITHUB_REF_NAME#v}`). There is no App Store auto-update, so the release
// feed is the only update channel and this file consumes it directly.
//
// Contract notes (docs/CONTRACT.md §0): repository `roysion/dsh-ios`, bundle id
// `dev.dshios.client`.
//
// Deliberately conservative: iOS 16, Foundation + CryptoKit only, no
// third-party dependency. No error escapes to the caller as a thrown value from
// `check` — every network failure (offline, rate limited, draft, no asset) ends
// up in `phase` as a readable Chinese sentence, because an update prompt is a
// convenience and must never feel like a broken app.

import Combine
import CryptoKit
import Foundation

// MARK: - Version

/// A dotted numeric version with an optional SemVer-style prerelease and build
/// suffix, which is what release tags actually look like: `v1.2.3`, `1.2.3`,
/// `1.2.3-beta.1`, `1.2.3+7`.
///
/// Comparison rules (the ones the release pipeline needs):
/// * a leading `v`/`V` is ignored, so tag `v1.2.3` equals marketing `1.2.3`;
/// * numeric components compare as numbers, so `1.10.0` is newer than `1.9.9`;
/// * a prerelease is *older* than the same core version (`1.2.3-beta.1` <
///   `1.2.3`), and prerelease identifiers compare numerically when they are
///   numbers (`beta.2` > `beta.10` is false, `beta.10` > `beta.2` is true);
/// * missing trailing components count as zero (`1.2` == `1.2.0`).
struct AppVersion: Equatable, Comparable, Sendable, CustomStringConvertible {
    /// Numeric components: `[1, 2, 3]` for `1.2.3`.
    let numbers: [Int]
    /// Dot-separated prerelease identifiers, empty for a release version.
    let prerelease: [String]
    /// Dot-separated build metadata (`1.2.3+45` → `["45"]`). Ignored except as
    /// a tiebreaker between otherwise equal versions.
    let build: [String]

    init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        guard !text.isEmpty else { return nil }

        var buildParts: [String] = []
        if let plus = text.firstIndex(of: "+") {
            buildParts = AppVersion.parts(String(text[text.index(after: plus)...]))
            text = String(text[..<plus])
        }

        var prereleaseParts: [String] = []
        if let dash = text.firstIndex(of: "-") {
            prereleaseParts = AppVersion.parts(String(text[text.index(after: dash)...]))
            text = String(text[..<dash])
        }

        let core = AppVersion.parts(text)
        guard !core.isEmpty else { return nil }

        var numbers: [Int] = []
        for part in core {
            // Tolerate a stray suffix on a numeric component ("3b" in a
            // hand-written tag) by reading its leading digits.
            guard let value = AppVersion.leadingInt(part) else { return nil }
            numbers.append(value)
        }

        self.numbers = numbers
        self.prerelease = prereleaseParts
        self.build = buildParts
    }

    private static func parts(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        return text.split(separator: ".", omittingEmptySubsequences: true).map(String.init)
    }

    private static func leadingInt(_ text: String) -> Int? {
        let digits = text.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return Int(digits)
    }

    var description: String {
        var text = numbers.map(String.init).joined(separator: ".")
        if !prerelease.isEmpty {
            text += "-" + prerelease.joined(separator: ".")
        }
        if !build.isEmpty {
            text += "+" + build.joined(separator: ".")
        }
        return text
    }

    static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        compare(lhs, rhs) == 0
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        compare(lhs, rhs) < 0
    }

    /// Negative when `lhs` is older, zero when they are the same version.
    static func compare(_ lhs: AppVersion, _ rhs: AppVersion) -> Int {
        let count = max(lhs.numbers.count, rhs.numbers.count)
        for index in 0..<count {
            let left = index < lhs.numbers.count ? lhs.numbers[index] : 0
            let right = index < rhs.numbers.count ? rhs.numbers[index] : 0
            if left != right { return left < right ? -1 : 1 }
        }

        switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
        case (true, true):
            break
        case (true, false):
            // A release outranks any prerelease of the same core version.
            return 1
        case (false, true):
            return -1
        case (false, false):
            let order = compareIdentifiers(lhs.prerelease, rhs.prerelease)
            if order != 0 { return order }
        }

        // SemVer ignores build metadata; here it is the only tiebreaker for a
        // re-release of the same marketing version, so use it when both sides
        // carry one.
        if !lhs.build.isEmpty && !rhs.build.isEmpty {
            return compareIdentifiers(lhs.build, rhs.build)
        }
        return 0
    }

    /// SemVer 11 rule set: numeric identifiers compare numerically and sort
    /// below alphanumeric ones, shorter identifier lists sort first.
    private static func compareIdentifiers(_ lhs: [String], _ rhs: [String]) -> Int {
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            if index >= lhs.count { return -1 }
            if index >= rhs.count { return 1 }
            let left = lhs[index]
            let right = rhs[index]
            let leftNumber = Int(left)
            let rightNumber = Int(right)
            switch (leftNumber, rightNumber) {
            case let (leftValue?, rightValue?):
                if leftValue != rightValue { return leftValue < rightValue ? -1 : 1 }
            case (_?, nil):
                return -1
            case (nil, _?):
                return 1
            default:
                if left != right { return left < right ? -1 : 1 }
            }
        }
        return 0
    }
}

// MARK: - Running version

/// The version baked into this binary (`CFBundleShortVersionString` +
/// `CFBundleVersion`). Injectable so tests do not depend on the test bundle.
struct RunningVersion: Equatable, Sendable {
    let short: String
    let build: String

    var parsed: AppVersion? { AppVersion(short) }

    /// `"0.1.0 (1)"`, or just the marketing version when there is no build.
    var displayText: String {
        build.trimmingCharacters(in: .whitespaces).isEmpty ? short : "\(short) (\(build))"
    }

    static let current: RunningVersion = {
        let info = Bundle.main.infoDictionary
        let short = (info?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
        let build = (info?["CFBundleVersion"] as? String) ?? ""
        return RunningVersion(short: short, build: build)
    }()
}

// MARK: - Release model

/// Feed constants. Kept at file scope so they are not main-actor isolated and can
/// be used in default arguments (tests inject their own endpoint anyway).
enum UpdateFeed {
    /// `GET /repos/roysion/dsh-ios/releases/latest` (CONTRACT §0: repo id).
    static let endpoint = URL(string: "https://api.github.com/repos/roysion/dsh-ios/releases/latest")!
    /// `GET /repos/roysion/dsh-ios/releases` — the fallback feed.
    ///
    /// The repository publishes two lines of releases: the app (`v1.2.3`) and the
    /// access plugin (`plugin-v0.2.3`). GitHub's `latest` is the newest release of
    /// the *repository*, so a plugin release published after an app release made
    /// `latest` point at a tarball and the card reported "该版本没有附带可安装的 ipa
    /// 文件" for something the phone can never install. When `latest` is not an app
    /// release, the list is scanned for the newest one that is.
    static let listEndpoint = URL(string: "https://api.github.com/repos/roysion/dsh-ios/releases?per_page=20")!
    /// Whether a tag names an app release rather than a plugin one.
    /// @param tag - the release tag.
    /// @returns true for `v<digits and dots>` only.
    static func isAppTag(_ tag: String) -> Bool {
        guard tag.hasPrefix("v") else { return false }
        let rest = tag.dropFirst()
        guard rest.first?.isNumber == true else { return false }
        return rest.allSatisfy { $0.isNumber || $0 == "." }
    }
    /// GitHub asks API clients to be gentle; one poll per half hour is plenty for
    /// a manually installed app, and it keeps the anonymous hourly quota free.
    static let minimumCheckInterval: TimeInterval = 30 * 60
    /// `UserDefaults` keys owned by this feature.
    enum DefaultsKey {
        static let lastChecked = "updates.lastChecked"
        static let etag = "updates.etag"
        static let skippedVersion = "updates.skippedVersion"
    }
}

/// What the UI should show. Equatable so views can animate on transitions.
///
/// The download states live here too: the banner and the settings row are two
/// views of one state machine, and `UpdateCoordinator` drives the parts that
/// belong to the downloader.
enum UpdatePhase: Equatable {
    case idle
    case checking
    case available(UpdateRelease)
    case downloading(DownloadProgress)
    case ready(URL)
    case failed(String)
}

/// One downloadable release asset.
struct ReleaseAsset: Equatable, Sendable {
    let name: String
    let url: URL
    let size: Int64?
    let contentType: String?
    /// GitHub's own `digest` (`"sha256:<hex>"`) when the API provides it.
    let digest: String?
}

/// A published release that has something installable.
struct UpdateRelease: Identifiable, Equatable, Sendable {
    /// The raw tag, e.g. `v1.2.3`.
    let tag: String
    /// The parsed tag; `description` is the canonical `1.2.3` form.
    let version: AppVersion
    let title: String?
    let notes: String?
    let pageURL: URL?
    let publishedAt: Date?
    let ipa: ReleaseAsset
    let checksums: ReleaseAsset?
    let isPrerelease: Bool

    var id: String { tag }
    var versionText: String { version.description }
    var assetName: String { ipa.name }
}

/// Which asset to download. The workflow publishes `DshIOS-unsigned.ipa` and
/// `SHA256SUMS`; an archived `.ipa.zip` is accepted as a fallback so an older or
/// future packaging change does not wedge the client.
enum ReleaseAssetSelector {
    static func ipaAsset(in assets: [ReleaseAsset]) -> ReleaseAsset? {
        if let direct = assets.first(where: { $0.name.lowercased().hasSuffix(".ipa") }) {
            return direct
        }
        return assets.first(where: { $0.name.lowercased().hasSuffix(".ipa.zip") })
    }

    static func checksumsAsset(in assets: [ReleaseAsset]) -> ReleaseAsset? {
        assets.first { asset in
            let name = asset.name.uppercased()
            return name == "SHA256SUMS" || name.hasSuffix("SHA256SUMS") || name == "SHA256SUMS.TXT"
        }
    }
}

// MARK: - Errors

/// Every failure this feature can produce, with the sentence the UI shows.
enum UpdateError: LocalizedError, Equatable {
    case network(String)
    case rateLimited(String)
    case http(Int)
    case decoding(String)
    case noInstallableAsset
    case checksumMismatch(expected: String, actual: String)
    case file(String)
    case cancelled

    var errorDescription: String? { userMessage }

    var userMessage: String {
        switch self {
        case .network(let message):
            return message
        case .rateLimited(let message):
            return message
        case .http(let status):
            return "GitHub 返回了 HTTP \(status)，暂时无法检查更新。"
        case .decoding(let message):
            return message
        case .noInstallableAsset:
            return "该版本没有附带可安装的 .ipa 文件。"
        case .checksumMismatch(let expected, let actual):
            let expectedHead = expected.prefix(12)
            let actualHead = actual.prefix(12)
            return "安装包校验不通过（期望 \(expectedHead)…，实际 \(actualHead)…）。文件已删除，请重新下载。"
        case .file(let message):
            return message
        case .cancelled:
            return "下载已取消。"
        }
    }
}

// MARK: - Checksums

/// SHA-256 helpers. The IPA is tens of megabytes, so it is hashed in chunks
/// instead of being read into one `Data`.
enum SHA256Digest {
    static func hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hexString(hasher.finalize())
    }

    static func hex(of data: Data) -> String {
        hexString(SHA256.hash(data: data))
    }

    private static func hexString<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", Int($0)) }.joined()
    }
}

/// `SHA256SUMS` parsing (`shasum -a 256` output). File scope so it is testable
/// without hopping to the main actor.
enum SHA256Sums {
    /// Parses a `SHA256SUMS` document (`"<64 hex>  <name>"`), also tolerating the
    /// binary-mode `*name` form and path-prefixed names.
    static func parse(_ text: String) -> [String: String] {
        var sums: [String: String] = [:]
        for line in text.split(whereSeparator: { $0.isNewline }) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2 else { continue }
            let digest = parts[0].lowercased()
            guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) else { continue }
            var name = parts.dropFirst().joined(separator: " ")
            if name.hasPrefix("*") { name.removeFirst() }
            name = name.trimmingCharacters(in: .whitespaces)
            if let slash = name.lastIndex(of: "/") {
                name = String(name[name.index(after: slash)...])
            }
            guard !name.isEmpty else { continue }
            sums[name] = digest
        }
        return sums
    }
}

// MARK: - Transport

/// The one network capability the checker needs, so tests can inject a fake
/// instead of reaching GitHub.
protocol UpdateHTTPTransport: AnyObject {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

/// `URLSession` wrapper. Deliberately not `extension URLSession:
/// UpdateHTTPTransport`: the modern `data(for:delegate:)` has a defaulted
/// parameter, which is not a witness for a one-argument requirement.
final class URLSessionTransport: UpdateHTTPTransport {
    private let session: URLSession

    init(session: URLSession = URLSessionTransport.makeSession()) {
        self.session = session
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

// MARK: - GitHub payloads

/// The subset of `GET /repos/{owner}/{repo}/releases/latest` this client reads.
///
/// Fields depended on: `tag_name`, `name`, `body`, `html_url`, `draft`,
/// `prerelease`, `published_at`, `assets[].name`, `assets[].browser_download_url`,
/// `assets[].size`, `assets[].content_type`, `assets[].digest`. Everything else
/// (uploader, tarball URLs, reactions) is ignored on purpose.
struct GitHubReleasePayload: Decodable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: String?
    let draft: Bool?
    let prerelease: Bool?
    let publishedAt: String?
    let assets: [GitHubAssetPayload]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case draft
        case prerelease
        case assets
        case htmlURL = "html_url"
        case publishedAt = "published_at"
    }
}

struct GitHubAssetPayload: Decodable {
    let name: String
    let browserDownloadURL: String
    let size: Int64?
    let contentType: String?
    let digest: String?

    enum CodingKeys: String, CodingKey {
        case name
        case size
        case digest
        case browserDownloadURL = "browser_download_url"
        case contentType = "content_type"
    }

    var releaseAsset: ReleaseAsset? {
        guard let url = URL(string: browserDownloadURL) else { return nil }
        return ReleaseAsset(name: name, url: url, size: size, contentType: contentType, digest: digest)
    }
}

// MARK: - Checker

/// Owns the "is there a newer IPA?" question: one throttled GitHub request, one
/// published `phase`, plus the persisted skip list and ETag.
///
/// `phase` is also where the *download* states live (`.downloading`, `.ready`),
/// because the banner and the settings row are two views of one state machine.
/// `UpdateCoordinator` drives those transitions; the checker itself only ever
/// produces `.idle` / `.checking` / `.available` / `.failed`.
@MainActor
final class UpdateChecker: ObservableObject {

    /// Nested spelling for callers that prefer `UpdateChecker.Phase`.
    typealias Phase = UpdatePhase

    // MARK: Published state

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastChecked: Date?
    /// The version the user chose to skip (`1.2.3`). Persisted.
    @Published private(set) var skippedVersion: String?
    /// Set by `verifyDownloadedAsset`; the ready card reads it.
    @Published private(set) var lastVerification: Verification = .unverified
    /// The newest release the feed reported, even when it is newer than the
    /// running build but skipped. `nil` when the feed has nothing newer.
    @Published private(set) var latestRelease: UpdateRelease?

    // MARK: Constants and dependencies

    let version: RunningVersion
    private let transport: UpdateHTTPTransport
    private let defaults: UserDefaults
    private let endpoint: URL
    private let listEndpoint: URL
    private let now: () -> Date
    private var etag: String?

    init(
        transport: UpdateHTTPTransport = URLSessionTransport(),
        defaults: UserDefaults = .standard,
        version: RunningVersion = .current,
        endpoint: URL = UpdateFeed.endpoint,
        listEndpoint: URL = UpdateFeed.listEndpoint,
        now: @escaping () -> Date = { Date() }
    ) {
        self.transport = transport
        self.defaults = defaults
        self.version = version
        self.endpoint = endpoint
        self.listEndpoint = listEndpoint
        self.now = now
        self.lastChecked = defaults.object(forKey: UpdateFeed.DefaultsKey.lastChecked) as? Date
        self.etag = defaults.string(forKey: UpdateFeed.DefaultsKey.etag)
        self.skippedVersion = defaults.string(forKey: UpdateFeed.DefaultsKey.skippedVersion)
    }

    // MARK: Derived state

    var currentVersionText: String { version.displayText }
    var isChecking: Bool { if case .checking = phase { return true }; return false }
    var isDownloading: Bool { if case .downloading = phase { return true }; return false }
    var availableRelease: UpdateRelease? {
        if case .available(let release) = phase { return release }
        return nil
    }
    var readyURL: URL? {
        if case .ready(let url) = phase { return url }
        return nil
    }
    var failureMessage: String? {
        if case .failed(let message) = phase { return message }
        return nil
    }
    /// True while the persisted throttle would short-circuit a non-forced check.
    var isThrottled: Bool {
        guard let lastChecked else { return false }
        return now().timeIntervalSince(lastChecked) < UpdateFeed.minimumCheckInterval
    }
    var nextAllowedCheck: Date? {
        lastChecked?.addingTimeInterval(UpdateFeed.minimumCheckInterval)
    }

    func isSkipped(_ release: UpdateRelease) -> Bool {
        guard let skippedVersion else { return false }
        return release.versionText == skippedVersion
    }

    // MARK: Checking

    /// Fetches the latest release and publishes `.available` when it is newer
    /// than the running build.
    ///
    /// - Parameters:
    ///   - force: bypass the 30-minute throttle (used by the settings button).
    ///   - respectingSkip: honour the persisted "skip this version" choice. The
    ///     manual check passes `false` so a deliberate tap always re-surfaces the
    ///     release, while launch checks stay quiet.
    /// - Returns: the newer release when one was found and surfaced, else `nil`.
    @discardableResult
    func check(force: Bool = false, respectingSkip: Bool = true) async -> UpdateRelease? {
        switch phase {
        case .checking:
            // A poll is already in flight. Two overlapping requests let the slower
            // one land last, and a 304/404 arriving after a 200 replaced
            // `.available` with `.idle`: the "有新版本" card appeared and vanished.
            return availableRelease
        case .downloading, .ready:
            // A transfer in flight, or a verified file already on disk: polling
            // the feed now would only flicker the banner.
            return availableRelease ?? latestRelease
        default:
            break
        }

        if !force, let lastChecked, now().timeIntervalSince(lastChecked) < UpdateFeed.minimumCheckInterval {
            // Still surface what an earlier check already found, so relaunching
            // does not hide an update detected ten minutes ago.
            if let release = latestRelease, !isSkipped(release) {
                phase = .available(release)
            }
            return nil
        }

        let previousPhase = phase
        phase = .checking
        do {
            var request = URLRequest(url: endpoint)
            request.httpMethod = "GET"
            request.timeoutInterval = 20
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
            request.setValue("DshIOS/\(version.displayText)", forHTTPHeaderField: "User-Agent")
            if let etag, !etag.isEmpty {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }

            let (data, response) = try await transport.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw UpdateError.network("GitHub 返回了无法识别的响应。")
            }
            // Any answer proves the device could reach the API, so the throttle
            // restarts even when the answer is an error.
            markChecked()

            switch http.statusCode {
            case 200:
                break
            case 304:
                DiagnosticsLog.shared.record("updates", "feed unchanged (304)")
                // "Nothing changed" must not hide a card the last 200 opened: a
                // settings-screen check would otherwise make the offer disappear.
                switch previousPhase {
                case .available, .downloading, .ready:
                    phase = previousPhase
                case .idle, .checking, .failed:
                    phase = .idle
                }
                return availableRelease
            case 403 where http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0":
                throw UpdateError.rateLimited(Self.rateLimitMessage(http))
            case 429:
                throw UpdateError.rateLimited(Self.rateLimitMessage(http))
            case 404:
                // No release published yet: an empty feed, not a failure.
                DiagnosticsLog.shared.record("updates", "no release published (404)")
                phase = .idle
                return nil
            default:
                throw UpdateError.http(http.statusCode)
            }

            if let responseETag = http.value(forHTTPHeaderField: "ETag"), !responseETag.isEmpty {
                etag = responseETag
                defaults.set(responseETag, forKey: UpdateFeed.DefaultsKey.etag)
            }

            let payload: GitHubReleasePayload
            do {
                payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
            } catch {
                throw UpdateError.decoding("GitHub 的更新信息无法解析。")
            }
            // `latest` answered with a release this client cannot install (the plugin
            // line): ask for the list and take the newest app release instead of
            // telling the user their update has no IPA.
            if !Self.isInstallableAppRelease(payload), let fallback = await newestAppRelease() {
                return apply(fallback, respectingSkip: respectingSkip)
            }
            return apply(payload, respectingSkip: respectingSkip)
        } catch let error as UpdateError {
            DiagnosticsLog.shared.record("updates", "check failed: \(error.userMessage)")
            phase = .failed(error.userMessage)
            return nil
        } catch {
            let wrapped = UpdateError.network(Self.networkMessage(error))
            DiagnosticsLog.shared.record("updates", "check failed: \(wrapped.userMessage)")
            phase = .failed(wrapped.userMessage)
            return nil
        }
    }

    /// Whether one release is an app release this client can install.
    /// @param payload - one release payload.
    /// @returns true for a non-draft `v*` release carrying an `.ipa` asset.
    static func isInstallableAppRelease(_ payload: GitHubReleasePayload) -> Bool {
        guard payload.draft != true, UpdateFeed.isAppTag(payload.tagName) else { return false }
        return payload.assets.contains { $0.name.lowercased().hasSuffix(".ipa") }
    }

    /// Reads the newest installable app release out of the release list.
    /// @returns the release, or `nil` when the list cannot be read or holds none.
    private func newestAppRelease() async -> GitHubReleasePayload? {
        var request = URLRequest(url: listEndpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("DshIOS/\(version.displayText)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await transport.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              let payloads = try? JSONDecoder().decode([GitHubReleasePayload].self, from: data) else {
            DiagnosticsLog.shared.record("updates", "release list unreadable")
            return nil
        }
        // The API returns releases newest first, so the first match is the newest.
        guard let release = payloads.first(where: { Self.isInstallableAppRelease($0) }) else {
            DiagnosticsLog.shared.record("updates", "release list holds no installable app release")
            return nil
        }
        DiagnosticsLog.shared.record("updates", "latest is not an app release; using \(release.tagName)")
        return release
    }

    /// Turns a decoded payload into a `.available` phase (or `.idle`).
    private func apply(_ payload: GitHubReleasePayload, respectingSkip: Bool) -> UpdateRelease? {
        guard payload.draft != true else {
            phase = .idle
            return nil
        }
        let assets = payload.assets.compactMap { $0.releaseAsset }
        guard let ipa = ReleaseAssetSelector.ipaAsset(in: assets) else {
            fail(UpdateError.noInstallableAsset)
            return nil
        }
        guard let remote = AppVersion(payload.tagName) else {
            fail(UpdateError.decoding("无法解析版本号 \(payload.tagName)。"))
            return nil
        }

        let release = UpdateRelease(
            tag: payload.tagName,
            version: remote,
            title: payload.name,
            notes: payload.body,
            pageURL: payload.htmlURL.flatMap(URL.init(string:)),
            publishedAt: payload.publishedAt.flatMap(Self.isoDate),
            ipa: ipa,
            checksums: ReleaseAssetSelector.checksumsAsset(in: assets),
            isPrerelease: payload.prerelease == true
        )

        let isNewer: Bool
        if let local = version.parsed {
            isNewer = remote > local
        } else {
            // An unparsable marketing version (hand-edited build) must not lock
            // the user out of updates, so any published tag counts as newer.
            isNewer = true
        }

        guard isNewer else {
            latestRelease = nil
            DiagnosticsLog.shared.record("updates", "up to date (\(version.displayText))")
            phase = .idle
            return nil
        }

        latestRelease = release
        if respectingSkip, isSkipped(release) {
            DiagnosticsLog.shared.record("updates", "skipped \(release.versionText)")
            phase = .idle
            return release
        }

        DiagnosticsLog.shared.record("updates", "update available: \(release.versionText) (\(release.assetName))")
        phase = .available(release)
        return release
    }

    /// Records a decoding/asset failure through the same `.failed` phase the UI
    /// reads, while letting `apply` stay a plain function.
    private func fail(_ error: UpdateError) {
        DiagnosticsLog.shared.record("updates", error.userMessage)
        phase = .failed(error.userMessage)
    }

    // MARK: Skip list

    func skip(_ release: UpdateRelease) {
        skippedVersion = release.versionText
        defaults.set(release.versionText, forKey: UpdateFeed.DefaultsKey.skippedVersion)
        if case .available = phase { phase = .idle }
        DiagnosticsLog.shared.record("updates", "skip \(release.versionText)")
    }

    func clearSkip() {
        skippedVersion = nil
        defaults.removeObject(forKey: UpdateFeed.DefaultsKey.skippedVersion)
        // Never step on a transfer or a verified file.
        if case .downloading = phase { return }
        if case .ready = phase { return }
        guard let release = latestRelease, !isSkipped(release) else { return }
        phase = .available(release)
    }

    // MARK: Download-phase transitions (driven by `UpdateCoordinator`)

    func markDownloading(_ progress: DownloadProgress) {
        phase = .downloading(progress)
    }

    func markReady(at url: URL) {
        phase = .ready(url)
    }

    func markFailed(_ message: String) {
        phase = .failed(message)
    }

    func reset() {
        phase = .idle
    }

    /// Back to `.available` for the newest known release — used after a cancelled
    /// or failed transfer so the banner offers the download again.
    func restoreAvailable() {
        if let release = latestRelease, !isSkipped(release) {
            phase = .available(release)
        } else {
            phase = .idle
        }
    }

    // MARK: Release verification

    /// The digest the release publishes for its IPA: `SHA256SUMS` wins, GitHub's
    /// own per-asset `digest` is the fallback, and `nil` means "nothing to check
    /// against" (older releases without a checksum file).
    func expectedDigest(for release: UpdateRelease) async throws -> String? {
        if release.checksums != nil {
            let sums = try await checksums(for: release)
            if let digest = sums[release.assetName] {
                return digest
            }
            DiagnosticsLog.shared.record("updates", "SHA256SUMS has no entry for \(release.assetName)")
        }
        if let digest = release.ipa.digest {
            return Self.normalizeDigest(digest)
        }
        return nil
    }

    /// Downloads the small `SHA256SUMS` asset from the same release.
    func checksums(for release: UpdateRelease) async throws -> [String: String] {
        guard let asset = release.checksums else { return [:] }
        var request = URLRequest(url: asset.url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("DshIOS/\(version.displayText)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw UpdateError.http(http.statusCode)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw UpdateError.decoding("校验文件不是文本。")
        }
        return SHA256Sums.parse(text)
    }

    /// Verifies a downloaded IPA. A missing checksum is not an error (the release
    /// may not publish one); a mismatch is a hard failure and the caller deletes
    /// the file.
    func verifyDownloadedAsset(at fileURL: URL, release: UpdateRelease) async throws {
        guard let expected = try await expectedDigest(for: release) else {
            // A release can publish a `SHA256SUMS` that does not name this asset, or
            // a digest GitHub cannot parse. That used to look exactly like a
            // verified download, so the card offered an unverified file to a signing
            // tool. Record it as unverified instead of guessing.
            lastVerification = .unverified
            DiagnosticsLog.shared.record("updates", "no checksum published for \(release.assetName)")
            return
        }
        let actual = try SHA256Digest.hex(ofFileAt: fileURL)
        guard actual == expected else {
            DiagnosticsLog.shared.record("updates", "checksum mismatch for \(release.assetName)")
            throw UpdateError.checksumMismatch(expected: expected, actual: actual)
        }
        lastVerification = .matched(actual)
        DiagnosticsLog.shared.record("updates", "checksum ok for \(release.assetName)")
    }

    /// What the last download was actually checked against.
    enum Verification: Equatable, Sendable {
        /// Nothing was compared (no published checksum).
        case unverified
        /// The file matched this digest.
        case matched(String)
    }

    static func normalizeDigest(_ raw: String) -> String? {
        var text = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("sha256:") {
            text.removeFirst("sha256:".count)
        }
        guard text.count == 64, text.allSatisfy({ $0.isHexDigit }) else { return nil }
        return text
    }

    // MARK: Bookkeeping

    private func markChecked() {
        let moment = now()
        lastChecked = moment
        defaults.set(moment, forKey: UpdateFeed.DefaultsKey.lastChecked)
    }

    private static func isoDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    private static func rateLimitMessage(_ response: HTTPURLResponse) -> String {
        if let resetText = response.value(forHTTPHeaderField: "X-RateLimit-Reset"),
           let reset = TimeInterval(resetText) {
            let formatter = DateFormatter()
            formatter.dateStyle = .none
            formatter.timeStyle = .short
            return "GitHub 接口的匿名调用次数已用尽，\(formatter.string(from: Date(timeIntervalSince1970: reset))) 之后才能再试。"
        }
        if let retry = response.value(forHTTPHeaderField: "Retry-After"), !retry.isEmpty {
            return "GitHub 要求稍后再试（Retry-After: \(retry)）。"
        }
        return "GitHub 接口的调用次数已达上限，请稍后再试（通常一小时内恢复）。"
    }

    private static func networkMessage(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
                return "当前没有网络连接，无法检查更新。"
            case .timedOut:
                return "连接 GitHub 超时，请稍后再试。"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "无法连接 GitHub，请检查网络或代理设置。"
            case .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed:
                return "与 GitHub 的安全连接失败。"
            default:
                return "检查更新失败：\(urlError.localizedDescription)"
            }
        }
        return "检查更新失败：\(error.localizedDescription)"
    }
}

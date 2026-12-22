// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Unit tests for the update flow's pure and near-pure pieces: the version
// comparison the release tags rely on, asset selection, `SHA256SUMS` parsing and
// the checksum gate (with a fake transport, so nothing here reaches GitHub).
//
// The tests are the reason `UpdateChecker` takes an injectable transport,
// `UserDefaults` suite, running version and clock.

import CryptoKit
import XCTest

@testable import DshIOS

// MARK: - Fake transport

/// Canned GitHub responses keyed by URL. Nothing in this file touches the
/// network.
final class FakeTransport: UpdateHTTPTransport {
    struct Response {
        var status: Int = 200
        var body: Data
        var headers: [String: String] = [:]
    }

    var responses: [String: Response] = [:]
    /// Thrown before any response is considered, to simulate "no network".
    var error: Error?
    private(set) var requests: [URLRequest] = []

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        if let error {
            throw error
        }
        guard let url = request.url,
              let response = responses[url.absoluteString],
              let http = HTTPURLResponse(
                  url: url,
                  statusCode: response.status,
                  httpVersion: "HTTP/1.1",
                  headerFields: response.headers
              )
        else {
            throw URLError(.unsupportedURL)
        }
        return (response.body, http)
    }
}

// MARK: - Tests

final class VersionCompareTests: XCTestCase {

    private var suites: [String] = []

    override func tearDown() {
        for suite in suites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        suites.removeAll()
        super.tearDown()
    }

    // MARK: Version parsing

    func testTagPrefixIsIgnored() {
        XCTAssertEqual(AppVersion("v1.2.3"), AppVersion("1.2.3"))
        XCTAssertEqual(AppVersion("V1.2.3"), AppVersion("1.2.3"))
        XCTAssertEqual(AppVersion("1.2.3")?.description, "1.2.3")
        XCTAssertFalse(AppVersion("1.2.3")! < AppVersion("v1.2.3")!)
    }

    func testComparisonIsNumericNotLexicographic() {
        XCTAssertGreaterThan(AppVersion("1.10.0")!, AppVersion("1.9.9")!)
        XCTAssertLessThan(AppVersion("1.9.9")!, AppVersion("1.10.0")!)
        XCTAssertGreaterThan(AppVersion("2.0")!, AppVersion("1.99.99")!)
        // Missing components count as zero.
        XCTAssertEqual(AppVersion("1.2"), AppVersion("1.2.0"))
    }

    func testPrereleaseSortsBeforeRelease() {
        XCTAssertLessThan(AppVersion("1.2.3-beta.1")!, AppVersion("1.2.3")!)
        XCTAssertGreaterThan(AppVersion("1.2.3")!, AppVersion("1.2.3-beta.1")!)
        XCTAssertLessThan(AppVersion("1.2.3-beta.1")!, AppVersion("1.2.3-beta.2")!)
        XCTAssertLessThan(AppVersion("1.2.3-beta.2")!, AppVersion("1.2.3-beta.10")!)
        XCTAssertLessThan(AppVersion("1.2.3-alpha")!, AppVersion("1.2.3-beta")!)
        XCTAssertLessThan(AppVersion("1.2.4-beta.1")!, AppVersion("1.2.4")!)
        XCTAssertLessThan(AppVersion("v1.2.3-rc.1")!, AppVersion("1.2.3")!)
    }

    func testEqualVersions() {
        XCTAssertEqual(AppVersion("1.2.3"), AppVersion("v1.2.3"))
        XCTAssertEqual(AppVersion("0.1.0"), AppVersion("0.1.0"))
        XCTAssertFalse(AppVersion("1.2.3")! < AppVersion("1.2.3")!)
        XCTAssertFalse(AppVersion("1.2.3")! > AppVersion("1.2.3")!)
    }

    func testUnparsableVersionsAreRejected() {
        XCTAssertNil(AppVersion(""))
        XCTAssertNil(AppVersion("v"))
        XCTAssertNil(AppVersion("nightly"))
        XCTAssertNil(AppVersion("-beta.1"))
    }

    // MARK: Asset selection

    func testAssetSelectionPrefersTheDirectIPA() {
        let assets = [
            makeAsset("SHA256SUMS"),
            makeAsset("source.tar.gz"),
            makeAsset("DshIOS-unsigned.ipa"),
        ]
        XCTAssertEqual(ReleaseAssetSelector.ipaAsset(in: assets)?.name, "DshIOS-unsigned.ipa")
        XCTAssertEqual(ReleaseAssetSelector.checksumsAsset(in: assets)?.name, "SHA256SUMS")
    }

    func testAssetSelectionFallsBackToArchivedIPA() {
        let assets = [
            makeAsset("SHA256SUMS"),
            makeAsset("DshIOS-unsigned.ipa.zip"),
        ]
        XCTAssertEqual(ReleaseAssetSelector.ipaAsset(in: assets)?.name, "DshIOS-unsigned.ipa.zip")
    }

    func testAssetSelectionReturnsNilWithoutIPA() {
        XCTAssertNil(ReleaseAssetSelector.ipaAsset(in: [makeAsset("SHA256SUMS"), makeAsset("notes.txt")]))
        XCTAssertNil(ReleaseAssetSelector.checksumsAsset(in: [makeAsset("DshIOS-unsigned.ipa")]))
    }

    // MARK: Checksums

    func testChecksumParsing() {
        let digest = String(repeating: "a", count: 64)
        let other = String(repeating: "b", count: 64)
        let text = """
        \(digest)  DshIOS-unsigned.ipa
        \(other) *payload/SHA256SUMS.txt
        # a comment line
        not-a-digest  ignored.bin
        """

        let sums = SHA256Sums.parse(text)
        XCTAssertEqual(sums["DshIOS-unsigned.ipa"], digest)
        XCTAssertEqual(sums["SHA256SUMS.txt"], other)
        XCTAssertNil(sums["ignored.bin"])
        XCTAssertEqual(sums.count, 2)
    }

    @MainActor
    func testChecksumMismatchIsAHardFailure() async throws {
        let release = makeRelease(tag: "v1.2.3")
        let sumsAsset = try XCTUnwrap(release.checksums)
        let wrongDigest = String(repeating: "0", count: 64)
        let transport = FakeTransport()
        transport.responses[sumsAsset.url.absoluteString] = FakeTransport.Response(
            body: Data("\(wrongDigest)  DshIOS-unsigned.ipa\n".utf8)
        )

        let fileURL = try writeTemporaryFile(Data("hello".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let checker = makeChecker(transport: transport)
        do {
            try await checker.verifyDownloadedAsset(at: fileURL, release: release)
            XCTFail("a wrong digest must not pass verification")
        } catch let error as UpdateError {
            guard case .checksumMismatch = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    @MainActor
    func testChecksumMatchPasses() async throws {
        let release = makeRelease(tag: "v1.2.3")
        let sumsAsset = try XCTUnwrap(release.checksums)
        let payload = Data("hello".utf8)
        let digest = SHA256Digest.hex(of: payload)
        let transport = FakeTransport()
        transport.responses[sumsAsset.url.absoluteString] = FakeTransport.Response(
            body: Data("\(digest)  DshIOS-unsigned.ipa\n".utf8)
        )

        let fileURL = try writeTemporaryFile(payload)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let checker = makeChecker(transport: transport)
        try await checker.verifyDownloadedAsset(at: fileURL, release: release)
    }

    @MainActor
    func testMissingChecksumIsNotAnError() async throws {
        // A release that publishes no `SHA256SUMS` cannot be verified; that is
        // "unknown", not "corrupt".
        let release = makeRelease(tag: "v1.2.3", sumsName: nil)
        let fileURL = try writeTemporaryFile(Data("hello".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let checker = makeChecker(transport: FakeTransport())
        try await checker.verifyDownloadedAsset(at: fileURL, release: release)
    }

    // MARK: Release feed

    @MainActor
    func testNewerReleaseBecomesAvailable() async throws {
        let transport = FakeTransport()
        transport.responses[UpdateFeed.endpoint.absoluteString] = FakeTransport.Response(
            body: Data(releaseJSON(tag: "v1.2.3").utf8),
            headers: ["ETag": "\"etag-1\""]
        )

        let checker = makeChecker(transport: transport, short: "1.0.0")
        let release = await checker.check(force: true)

        XCTAssertEqual(release?.versionText, "1.2.3")
        XCTAssertEqual(checker.availableRelease?.assetName, "DshIOS-unsigned.ipa")
        XCTAssertEqual(checker.availableRelease?.checksums?.name, "SHA256SUMS")
        XCTAssertEqual(checker.latestRelease?.tag, "v1.2.3")

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
    }

    @MainActor
    func testSameVersionIsNotAnUpdate() async throws {
        let transport = FakeTransport()
        transport.responses[UpdateFeed.endpoint.absoluteString] = FakeTransport.Response(
            body: Data(releaseJSON(tag: "v1.0.0").utf8)
        )

        let checker = makeChecker(transport: transport, short: "1.0.0")
        let release = await checker.check(force: true)

        XCTAssertNil(release)
        XCTAssertNil(checker.availableRelease)
        guard case .idle = checker.phase else {
            return XCTFail("expected idle, got \(checker.phase)")
        }
    }

    @MainActor
    func testETagIsReusedAnd304StaysQuiet() async throws {
        let key = UpdateFeed.endpoint.absoluteString
        let transport = FakeTransport()
        transport.responses[key] = FakeTransport.Response(
            body: Data(releaseJSON(tag: "v1.2.3").utf8),
            headers: ["ETag": "\"etag-1\""]
        )

        let checker = makeChecker(transport: transport, short: "1.0.0")
        _ = await checker.check(force: true)
        XCTAssertEqual(checker.availableRelease?.versionText, "1.2.3")

        transport.responses[key] = FakeTransport.Response(status: 304, body: Data())
        checker.reset()
        let second = await checker.check(force: true)

        XCTAssertNil(second)
        XCTAssertEqual(transport.requests.last?.value(forHTTPHeaderField: "If-None-Match"), "\"etag-1\"")
        guard case .idle = checker.phase else {
            return XCTFail("a 304 must not surface anything")
        }
    }

    @MainActor
    func testThirtyMinuteThrottleSkipsTheSecondRequest() async {
        let transport = FakeTransport()
        transport.responses[UpdateFeed.endpoint.absoluteString] = FakeTransport.Response(
            body: Data(releaseJSON(tag: "v1.2.3").utf8)
        )
        let clock = Date(timeIntervalSince1970: 1_700_000_000)
        let checker = makeChecker(transport: transport, short: "1.0.0", now: { clock })

        _ = await checker.check()
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertTrue(checker.isThrottled)

        // Within the window: no request, and the known release is still offered.
        _ = await checker.check()
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(checker.availableRelease?.versionText, "1.2.3")

        // A forced check always goes out.
        _ = await checker.check(force: true)
        XCTAssertEqual(transport.requests.count, 2)
    }

    @MainActor
    func testSkippedVersionIsRememberedButHidden() async throws {
        let transport = FakeTransport()
        transport.responses[UpdateFeed.endpoint.absoluteString] = FakeTransport.Response(
            body: Data(releaseJSON(tag: "v1.2.3").utf8)
        )
        let checker = makeChecker(transport: transport, short: "1.0.0")

        let first = await checker.check(force: true)
        let release = try XCTUnwrap(first)
        checker.skip(release)

        XCTAssertEqual(checker.skippedVersion, "1.2.3")
        guard case .idle = checker.phase else {
            return XCTFail("a skipped release must not be offered")
        }

        // A later launch check still respects the skip…
        let again = await checker.check(force: true)
        XCTAssertNotNil(again)
        guard case .idle = checker.phase else {
            return XCTFail("a skipped release must stay hidden")
        }

        // …while the settings "检查更新" path may bypass it.
        _ = await checker.check(force: true, respectingSkip: false)
        XCTAssertEqual(checker.availableRelease?.versionText, "1.2.3")
    }

    @MainActor
    func testRateLimitProducesAReadableMessage() async {
        let transport = FakeTransport()
        transport.responses[UpdateFeed.endpoint.absoluteString] = FakeTransport.Response(
            status: 403,
            body: Data(),
            headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1700000000"]
        )

        let checker = makeChecker(transport: transport, short: "0.1.0")
        _ = await checker.check(force: true)

        let message = checker.failureMessage ?? ""
        XCTAssertTrue(message.contains("GitHub"), "unexpected message: \(message)")
        XCTAssertTrue(message.contains("调用"), "unexpected message: \(message)")
    }

    @MainActor
    func testOfflineFailureIsReadable() async {
        let transport = FakeTransport()
        transport.error = URLError(.notConnectedToInternet)

        let checker = makeChecker(transport: transport, short: "0.1.0")
        _ = await checker.check(force: true)

        XCTAssertEqual(checker.failureMessage, "当前没有网络连接，无法检查更新。")
    }

    @MainActor
    func testReleaseWithoutIPAIsAFailure() async {
        let transport = FakeTransport()
        transport.responses[UpdateFeed.endpoint.absoluteString] = FakeTransport.Response(
            body: Data(releaseJSON(tag: "v2.0.0", includeIPA: false).utf8)
        )

        let checker = makeChecker(transport: transport, short: "1.0.0")
        _ = await checker.check(force: true)

        XCTAssertNotNil(checker.failureMessage)
        XCTAssertNil(checker.availableRelease)
    }

    // MARK: Helpers

    private func makeAsset(_ name: String) -> ReleaseAsset {
        ReleaseAsset(
            name: name,
            url: URL(string: "https://github.com/roysion/dsh-ios/releases/download/v1.2.3/\(name)")!,
            size: 1024,
            contentType: nil,
            digest: nil
        )
    }

    private func makeRelease(tag: String, sumsName: String? = "SHA256SUMS") -> UpdateRelease {
        let version = AppVersion(tag) ?? AppVersion("0.0.0")!
        let ipa = ReleaseAsset(
            name: "DshIOS-unsigned.ipa",
            url: URL(string: "https://github.com/roysion/dsh-ios/releases/download/\(tag)/DshIOS-unsigned.ipa")!,
            size: 6_000_000,
            contentType: "application/octet-stream",
            digest: nil
        )
        let sums = sumsName.map { name in
            ReleaseAsset(
                name: name,
                url: URL(string: "https://github.com/roysion/dsh-ios/releases/download/\(tag)/\(name)")!,
                size: 96,
                contentType: "text/plain",
                digest: nil
            )
        }
        return UpdateRelease(
            tag: tag,
            version: version,
            title: "Release \(tag)",
            notes: "notes",
            pageURL: URL(string: "https://github.com/roysion/dsh-ios/releases/tag/\(tag)"),
            publishedAt: nil,
            ipa: ipa,
            checksums: sums,
            isPrerelease: false
        )
    }

    /// Minimal `releases/latest` payload with the asset names the workflow
    /// publishes.
    private func releaseJSON(tag: String, includeIPA: Bool = true) -> String {
        let base = "https://github.com/roysion/dsh-ios/releases/download/\(tag)"
        var assets: [String] = [
            """
            {"name":"SHA256SUMS","browser_download_url":"\(base)/SHA256SUMS","size":96,"content_type":"text/plain"}
            """
        ]
        if includeIPA {
            assets.append(
                """
                {"name":"DshIOS-unsigned.ipa","browser_download_url":"\(base)/DshIOS-unsigned.ipa","size":6000000,"content_type":"application/octet-stream"}
                """
            )
        }
        return """
        {
          "tag_name": "\(tag)",
          "name": "DshIOS \(tag)",
          "body": "See docs/INSTALL.md.",
          "html_url": "https://github.com/roysion/dsh-ios/releases/tag/\(tag)",
          "draft": false,
          "prerelease": false,
          "published_at": "2026-01-02T03:04:05Z",
          "assets": [\(assets.joined(separator: ","))]
        }
        """
    }

    @MainActor
    private func makeChecker(
        transport: FakeTransport,
        short: String = "1.0.0",
        build: String = "1",
        now: @escaping () -> Date = { Date() }
    ) -> UpdateChecker {
        let suite = "dsh.tests.updates.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite) ?? UserDefaults.standard
        return UpdateChecker(
            transport: transport,
            defaults: defaults,
            version: RunningVersion(short: short, build: build),
            endpoint: UpdateFeed.endpoint,
            now: now
        )
    }

    private func writeTemporaryFile(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("dsh-update-test-\(UUID().uuidString).ipa")
        try data.write(to: url)
        return url
    }
}

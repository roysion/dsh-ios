import XCTest

@testable import DshIOS

/// The update feed of a repository that publishes two product lines: the app
/// (`v*`) and the access plugin (`plugin-v*`). GitHub's `latest` is the newest
/// release of the *repository*, so a plugin release landing after an app release
/// used to make the card report that the update had no installable IPA.
@MainActor
final class UpdateCheckerTests: XCTestCase {
    /// Answers by URL suffix and remembers what was asked.
    private final class FakeTransport: UpdateHTTPTransport {
        private let latest: (Int, String)
        private let list: (Int, String)
        private(set) var requested: [String] = []

        init(latest: (Int, String), list: (Int, String)) {
            self.latest = latest
            self.list = list
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let url = request.url?.absoluteString ?? ""
            requested.append(url)
            let (status, body) = url.contains("per_page=20") ? list : latest
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    private func makeChecker(_ transport: FakeTransport) -> UpdateChecker {
        let suite = UserDefaults(suiteName: "UpdateCheckerTests-\(UUID().uuidString)") ?? .standard
        return UpdateChecker(
            transport: transport,
            defaults: suite,
            version: RunningVersion(short: "0.1.11", build: "23"),
            endpoint: URL(string: "https://example.invalid/releases/latest")!,
            listEndpoint: URL(string: "https://example.invalid/releases?per_page=20")!)
    }

    private static let pluginRelease = """
    {"tag_name":"plugin-v0.2.3","name":"plugin-v0.2.3","draft":false,"prerelease":true,"assets":[
      {"name":"dsh-ios-access-0.2.3.tgz","browser_download_url":"https://example.invalid/a.tgz","size":75149}]}
    """

    private static let appRelease = """
    {"tag_name":"v0.1.12","name":"v0.1.12","draft":false,"prerelease":false,"published_at":"2026-12-24T08:30:00Z",
     "assets":[
       {"name":"DshIOS-unsigned.ipa","browser_download_url":"https://example.invalid/a.ipa","size":2135327},
       {"name":"SHA256SUMS","browser_download_url":"https://example.invalid/sums.txt"}]}
    """

    func testAPluginReleaseInTheLatestSlotFallsBackToTheAppRelease() async {
        let transport = FakeTransport(
            latest: (200, Self.pluginRelease),
            list: (200, "[\(Self.pluginRelease),\(Self.appRelease)]"))
        let checker = makeChecker(transport)

        let release = await checker.check(force: true)

        XCTAssertEqual(release?.versionText, "0.1.12")
        XCTAssertEqual(checker.availableRelease?.tag, "v0.1.12")
        XCTAssertEqual(transport.requested.count, 2, "the list is read only when latest is not installable")
        XCTAssertEqual(transport.requested.last?.contains("per_page=20"), true)
    }

    func testAnInstallableLatestNeedsNoListRequest() async {
        let transport = FakeTransport(latest: (200, Self.appRelease), list: (200, "[]"))
        let checker = makeChecker(transport)

        let release = await checker.check(force: true)

        XCTAssertEqual(release?.versionText, "0.1.12")
        XCTAssertEqual(transport.requested.count, 1, "a usable latest must not cost a second request")
    }

    func testTagsSeparateTheTwoProductLines() {
        XCTAssertTrue(UpdateFeed.isAppTag("v0.1.12"))
        XCTAssertTrue(UpdateFeed.isAppTag("v1.0"))
        XCTAssertFalse(UpdateFeed.isAppTag("plugin-v0.2.3"))
        XCTAssertFalse(UpdateFeed.isAppTag("v"))
        XCTAssertFalse(UpdateFeed.isAppTag("vNext"))
    }
}

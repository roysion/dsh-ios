import XCTest

@testable import DshIOS

/// CONTRACT §1 pairing link: `dshios://pair?o=<b64url(origin)>&i=<instance>&k=dsh1.<instance>.<token>`.
final class PairingLinkTests: XCTestCase {
    private let origin = URL(string: "http://192.168.1.5:3445")!
    private let instanceId = "0123456789abcdef"
    private let token = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ"

    func testRoundTrip() throws {
        let link = PairingLink(origin: origin, instanceId: instanceId, token: token)
        let reparsed = try PairingLink.parse(link.url.absoluteString)

        XCTAssertEqual(reparsed.origin, origin)
        XCTAssertEqual(reparsed.instanceId, instanceId)
        XCTAssertEqual(reparsed.token, token)
        XCTAssertEqual(reparsed.key, "dsh1.\(instanceId).\(token)")
        XCTAssertEqual(reparsed, link)
    }

    func testOriginIsBase64URLEncoded() throws {
        let link = PairingLink(origin: origin, instanceId: instanceId, token: token)
        let text = link.url.absoluteString
        XCTAssertTrue(text.hasPrefix("dshios://pair?"))
        // `o` is base64url so the origin's `:` and `/` survive without a second
        // percent-encoding pass.
        XCTAssertFalse(text.contains("%3A"))
        XCTAssertFalse(text.contains("%2F"))
        XCTAssertTrue(text.contains("i=\(instanceId)"))
        XCTAssertTrue(text.contains("k=dsh1.\(instanceId).\(token)"))
    }

    func testURLInitializer() throws {
        let link = PairingLink(origin: origin, instanceId: instanceId, token: token)
        XCTAssertEqual(PairingLink(url: link.url), link)
        XCTAssertNil(PairingLink(url: URL(string: "https://example.com/pair?o=a&i=b&k=c")!))
    }

    func testInvalidLinks() {
        XCTAssertNil(PairingLink(string: ""))
        XCTAssertNil(PairingLink(string: "not a link"))
        XCTAssertNil(PairingLink(string: "https://example.com/pair?o=a&i=b&k=dsh1.b.c"))
        XCTAssertNil(PairingLink(string: "dshios://other?o=a&i=b&k=dsh1.b.c"))
        // Missing origin.
        XCTAssertNil(PairingLink(string: "dshios://pair?i=\(instanceId)&k=dsh1.\(instanceId).\(token)"))
        // Missing key.
        XCTAssertNil(PairingLink(string: "dshios://pair?o=abc&i=\(instanceId)"))
        // Key instance disagrees with `i`.
        XCTAssertNil(PairingLink(string: "dshios://pair?o=abc&i=\(instanceId)&k=dsh1.deadbeef.\(token)"))
        // Key is not dsh1.
        XCTAssertNil(PairingLink(string: "dshios://pair?o=abc&i=\(instanceId)&k=dsh2.\(instanceId).\(token)"))
    }

    func testFragmentCompatibilityForm() throws {
        // Some QR renderers put the key in the fragment; the parser accepts it.
        let link = PairingLink(origin: origin, instanceId: instanceId, token: token)
        let originPart = Base64URL.encode(Data(origin.absoluteString.utf8))
        let text = "dshios://pair?o=\(originPart)&i=\(instanceId)#k=dsh1.\(instanceId).\(token)"
        let parsed = try PairingLink.parse(text)
        XCTAssertEqual(parsed.origin, origin)
        XCTAssertEqual(parsed.token, token)
        XCTAssertEqual(parsed, link)
    }

    func testOriginParsing() {
        XCTAssertEqual(OriginKey.parse("192.168.1.5:3445")?.absoluteString, "http://192.168.1.5:3445")
        XCTAssertEqual(OriginKey.parse("http://Host:3445/")?.absoluteString, "http://host:3445")
        XCTAssertNil(OriginKey.parse(""))
        XCTAssertNil(OriginKey.parse("ftp://host"))
    }

    func testBase64URLRoundTrip() {
        let data = Data("http://192.168.1.5:3445".utf8)
        let encoded = Base64URL.encode(data)
        XCTAssertFalse(encoded.contains("+"))
        XCTAssertFalse(encoded.contains("/"))
        XCTAssertFalse(encoded.contains("="))
        XCTAssertEqual(Base64URL.decode(encoded), data)
    }
}

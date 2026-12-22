import XCTest

@testable import DshIOS

/// In-memory `CredentialStoring` so the host-list tests never touch the Keychain.
final class MemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: HostCredential] = [:]

    func save(_ credential: HostCredential) throws {
        lock.lock()
        items[credential.originKey] = credential
        lock.unlock()
    }

    func load(origin: URL) throws -> HostCredential? {
        lock.lock()
        defer { lock.unlock() }
        return items[OriginKey.normalized(origin)]
    }

    func delete(origin: URL) throws {
        lock.lock()
        items.removeValue(forKey: OriginKey.normalized(origin))
        lock.unlock()
    }

    func loadAll() throws -> [HostCredential] {
        lock.lock()
        defer { lock.unlock() }
        return Array(items.values)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return items.count
    }
}

/// The no-cap guarantee of the host list: fifty hosts are fifty hosts, before
/// and after a reload, and nothing silently truncates.
final class HostStoreTests: XCTestCase {
    private static let suiteName = "dev.dshios.tests.hoststore"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: HostStoreTests.suiteName)
        defaults.removePersistentDomain(forName: HostStoreTests.suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: HostStoreTests.suiteName)
        defaults = nil
        super.tearDown()
    }

    @MainActor
    private func makeStore(credentials: CredentialStoring = MemoryCredentialStore()) -> HostStore {
        HostStore(
            credentials: credentials,
            defaults: defaults,
            probe: { _ in
                HostHealth(
                    ok: true,
                    protocolVersion: "1",
                    instanceId: "instance-1",
                    name: "Test host",
                    version: "0.3.0")
            })
    }

    @MainActor
    func testFiftyHostsAreNeverDropped() async throws {
        let store = makeStore()
        for index in 0..<50 {
            _ = try await store.addManual(
                origin: URL(string: "http://10.0.0.\(index):3445")!,
                label: "Host \(index)")
        }
        XCTAssertEqual(store.hosts.count, 50)
        XCTAssertEqual(Set(store.hosts.map(\.id)).count, 50)

        // The list survives a store reload (JSON in UserDefaults).
        let reopened = makeStore()
        XCTAssertEqual(reopened.hosts.count, 50)
        XCTAssertEqual(Set(reopened.hosts.map(\.id)).count, 50)
    }

    @MainActor
    func testRefreshAllKeepsEveryHost() async throws {
        let store = makeStore()
        for index in 0..<50 {
            _ = try await store.addManual(
                origin: URL(string: "http://10.0.1.\(index):3445")!,
                label: "Host \(index)")
        }
        await store.refreshAll()
        XCTAssertEqual(store.hosts.count, 50)
        XCTAssertFalse(store.isBusy)
    }

    @MainActor
    func testRenameAndRemove() async throws {
        let credentials = MemoryCredentialStore()
        let store = makeStore(credentials: credentials)
        let host = try await store.addManual(
            origin: URL(string: "http://10.0.0.7:3445")!,
            label: "Desk")

        try await store.rename(host, to: "Desktop")
        XCTAssertEqual(store.hosts.first?.name, "Desktop")

        try await store.remove(host)
        XCTAssertTrue(store.hosts.isEmpty)
        XCTAssertNil(store.credential(for: host))
        XCTAssertEqual(credentials.count, 0)
    }

    @MainActor
    func testUnpairedHostNeedsPairing() async throws {
        let store = makeStore()
        let host = try await store.addManual(
            origin: URL(string: "http://10.0.0.8:3445")!,
            label: "Desk")
        XCTAssertEqual(host.kind, .manual)
        XCTAssertEqual(store.status(for: host).state, .unauthorized)

        // A manual host is still listed and removable without any credential.
        try await store.remove(host)
        XCTAssertTrue(store.hosts.isEmpty)
    }

    @MainActor
    func testKeychainCredentialsBecomePairedHosts() throws {
        let credentials = MemoryCredentialStore()
        let origin = URL(string: "http://10.0.0.9:3445")!
        try credentials.save(HostCredential(
            origin: origin,
            instanceId: "instance-9",
            deviceId: "device-9",
            deviceToken: "token-9",
            label: "iPhone"))

        let store = makeStore(credentials: credentials)
        XCTAssertEqual(store.hosts.count, 1)
        XCTAssertEqual(store.hosts.first?.kind, .paired)
        XCTAssertEqual(store.instanceId(for: store.hosts[0]), "instance-9")
        XCTAssertEqual(store.deviceId(for: store.hosts[0]), "device-9")
        XCTAssertNotNil(store.fingerprint(for: store.hosts[0]))
        XCTAssertEqual(store.status(for: store.hosts[0]).state, .idle)
    }

    @MainActor
    func testActiveHostSwitching() async throws {
        let store = makeStore()
        let first = try await store.addManual(origin: URL(string: "http://10.0.0.10:3445")!, label: "A")
        let second = try await store.addManual(origin: URL(string: "http://10.0.0.11:3445")!, label: "B")
        XCTAssertEqual(store.activeHost?.id, second.id)
        store.setActiveHost(first)
        XCTAssertEqual(store.activeHost?.id, first.id)
    }

    @MainActor
    func testSameOriginIsUpsertedNotDuplicated() async throws {
        let store = makeStore()
        _ = try await store.addManual(origin: URL(string: "http://10.0.0.12:3445")!, label: "A")
        _ = try await store.addManual(origin: URL(string: "http://10.0.0.12:3445/")!, label: "A again")
        XCTAssertEqual(store.hosts.count, 1)
    }

    @MainActor
    func testChatModelsAreReusedPerSession() async throws {
        let store = makeStore()
        let host = try await store.addManual(origin: URL(string: "http://10.0.0.13:3445")!, label: "A")
        let first = store.chatModel(host: host, sessionId: "s1")
        let second = store.chatModel(host: host, sessionId: "s1")
        let other = store.chatModel(host: host, sessionId: "s2")
        XCTAssertTrue(first === second)
        XCTAssertFalse(first === other)
        XCTAssertTrue(store.session(for: host) === store.session(for: host))
    }
}

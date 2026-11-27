@testable import Muxa
import XCTest

private actor MemorySecretStore: SecretStoring {
    private var values = [SecretReference: Data]()

    func store(_ value: Data, for reference: SecretReference) {
        values[reference] = value
    }

    func retrieve(_ reference: SecretReference) -> Data? {
        values[reference]
    }

    func delete(_ reference: SecretReference) {
        values.removeValue(forKey: reference)
    }

    func deleteAll(hostID: String) {
        values = values.filter { $0.key.hostID != hostID }
    }

    func deleteAllSecrets() {
        values.removeAll()
    }
}

final class DomainPortsTests: XCTestCase {
    func testSecretReferencesIsolateCredentialKindsAndHosts() async throws {
        let store = MemorySecretStore()
        let password = SecretReference(hostID: "host-a", kind: .password)
        let key = SecretReference(hostID: "host-a", kind: .privateKey)
        let other = SecretReference(hostID: "host-b", kind: .password)
        try await store.store(Data("password".utf8), for: password)
        try await store.store(Data("key".utf8), for: key)
        try await store.store(Data("other".utf8), for: other)

        try await store.deleteAll(hostID: "host-a")

        let removedPassword = try await store.retrieve(password)
        let removedKey = try await store.retrieve(key)
        let retainedOther = try await store.retrieve(other)
        XCTAssertNil(removedPassword)
        XCTAssertNil(removedKey)
        XCTAssertEqual(retainedOther, Data("other".utf8))
    }

    func testTmuxAttachTargetAndTerminalGeometryAreValueContracts() throws {
        let target = TmuxAttachTarget(hostID: "host", socketPath: "/tmp/tmux/default", sessionName: "work")
        let geometry = TerminalGeometry(columns: 120, rows: 40, pixelWidth: 1200, pixelHeight: 800)

        XCTAssertEqual(target.sessionName, "work")
        XCTAssertEqual(try JSONDecoder().decode(TerminalGeometry.self, from: JSONEncoder().encode(geometry)), geometry)
    }
}

@MainActor
final class RemoteTerminalSessionBackgroundTests: XCTestCase {
    private let host = Host(id: "bg-host", alias: "BG", hostname: "example.invalid", username: "root")
    private let target = TmuxAttachTarget(hostID: "bg-host", socketPath: nil, sessionName: "work")

    func testBackgroundKeepsThePTYAndAShortTripDoesNotReconnect() async throws {
        let factory = FixturePersistentTransportFactory()
        let session = makeSession(factory)
        await session.start()

        await session.scenePhaseChanged(.background)
        await session.scenePhaseChanged(.active)

        let transports = await factory.transports
        let transport = try XCTUnwrap(transports.first)
        let freezes = await transport.freezeCount
        let reconnects = await transport.reconnectCount
        let probes = await transport.aliveChecks
        XCTAssertEqual(freezes, 0)
        XCTAssertEqual(reconnects, 0)
        XCTAssertEqual(probes, 0)
        XCTAssertEqual(session.transportState, .connected(.ssh))
        await session.close()
    }

    func testReturnAfterALongTripReconnectsOnlyWhenTheLinkIsDead() async throws {
        let factory = FixturePersistentTransportFactory()
        let session = makeSession(factory)
        session.foregroundCheckAfter = 0
        await session.start()
        let transports = await factory.transports
        let transport = try XCTUnwrap(transports.first)

        await session.scenePhaseChanged(.background)
        await session.scenePhaseChanged(.active)
        var reconnects = await transport.reconnectCount
        XCTAssertEqual(reconnects, 0)
        XCTAssertEqual(session.lastDiagnostic, "Link kept")

        await transport.setAlive(false)
        await session.scenePhaseChanged(.background)
        await session.scenePhaseChanged(.active)
        reconnects = await transport.reconnectCount
        let probes = await transport.aliveChecks
        XCTAssertEqual(probes, 2)
        XCTAssertEqual(reconnects, 1)
        XCTAssertEqual(session.lastDiagnostic, "Reconnected")
        XCTAssertNil(session.errorMessage)
        await session.close()
    }

    private func makeSession(_ factory: FixturePersistentTransportFactory) -> RemoteTerminalSession {
        RemoteTerminalSession(
            host: host,
            target: target,
            preference: .ssh,
            initialSnapshot: nil,
            transportFactory: factory,
            secretStore: CheckpointSecretStore()
        )
    }
}

private actor CheckpointSecretStore: SecretStoring {
    private var values = [SecretReference: Data]()

    func store(_ value: Data, for reference: SecretReference) {
        values[reference] = value
    }

    func retrieve(_ reference: SecretReference) -> Data? {
        values[reference]
    }

    func delete(_ reference: SecretReference) {
        values.removeValue(forKey: reference)
    }

    func deleteAll(hostID: String) {
        values = values.filter { $0.key.hostID != hostID }
    }

    func deleteAllSecrets() {
        values.removeAll()
    }
}

private actor FixturePersistentTransportFactory: InteractiveTransportFactory {
    private(set) var transports = [FixturePersistentTransport]()

    func makeTransport(for _: TransportPreference) -> any InteractiveTransport {
        let transport = FixturePersistentTransport()
        transports.append(transport)
        return transport
    }
}

private actor FixturePersistentTransport: InteractiveTransport {
    private let eventStream: AsyncStream<InteractiveTransportEvent>
    private var eventContinuation: AsyncStream<InteractiveTransportEvent>.Continuation?
    private(set) var startRequest: InteractiveTransportRequest?
    private(set) var freezeCount = 0
    private(set) var reconnectCount = 0
    private(set) var aliveChecks = 0
    private var alive = true
    private var currentState: InteractiveTransportState = .idle

    init() {
        let (stream, continuation) = AsyncStream<InteractiveTransportEvent>.makeStream()
        eventStream = stream
        eventContinuation = continuation
    }

    func setAlive(_ value: Bool) {
        alive = value
    }

    func events() -> AsyncStream<InteractiveTransportEvent> {
        eventStream
    }

    func state() -> InteractiveTransportState {
        currentState
    }

    func start(_ request: InteractiveTransportRequest) {
        startRequest = request
        currentState = .connected(.ssh)
        eventContinuation?.yield(.stateChanged(currentState))
    }

    func send(_: Data) {}
    func resize(to _: TerminalGeometry) {}

    func freeze() -> InteractiveTransportCheckpoint? {
        freezeCount += 1
        currentState = .frozen
        eventContinuation?.yield(.stateChanged(currentState))
        return nil
    }

    func resume(from _: InteractiveTransportCheckpoint?) {
        currentState = .connected(.ssh)
        eventContinuation?.yield(.stateChanged(currentState))
    }

    func checkAlive(timeout _: Duration) -> Bool {
        aliveChecks += 1
        return alive
    }

    func reconnect() {
        reconnectCount += 1
        alive = true
        currentState = .connected(.ssh)
        eventContinuation?.yield(.stateChanged(currentState))
    }

    func close() {
        currentState = .closed
        eventContinuation?.finish()
    }
}

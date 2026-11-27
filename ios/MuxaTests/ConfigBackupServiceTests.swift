@testable import Muxa
import XCTest

final class ConfigBackupServiceTests: XCTestCase {
    func testExportOmitsPrivateKeysUnlessRequestedAndImportRestoresHosts() async throws {
        let database = try MuxaDatabase(inMemory: true)
        let hosts = GRDBHostRepository(database: database)
        let snippets = GRDBSnippetRepository(database: database)
        let secrets = MemoryBackupSecretStore()
        let host = Host(
            id: "host-1",
            alias: "Lab",
            hostname: "lab.invalid",
            username: "dev",
            hasPrivateKey: true
        )
        try await hosts.save(host)
        try await secrets.store(Data("SECRET-KEY".utf8), for: SecretReference(hostID: host.id, kind: .privateKey))
        try await snippets.save(Snippet(id: "snip-1", name: "List", body: "ls -la {{host}}", tags: ["shell"]))
        let service = ConfigBackupService(hostRepository: hosts, snippetRepository: snippets, secretStore: secrets)

        let withoutKeys = try await service.exportDocument(includeSecrets: false)
        XCTAssertEqual(withoutKeys.app, "muxa")
        XCTAssertNil(withoutKeys.hosts.first?.privateKeyPem)

        let withKeys = try await service.exportDocument(includeSecrets: true)
        XCTAssertEqual(withKeys.hosts.first?.privateKeyPem, "SECRET-KEY")

        let archive = try await service.exportArchive(password: "test-pass", includeSecrets: false)
        try await hosts.delete(id: host.id)
        let imported = try await service.importArchive(archive, password: "test-pass")
        XCTAssertEqual(imported.hosts, 1)
        XCTAssertEqual(imported.snippets, 1)
        let importedHost = try await hosts.fetch(id: host.id)
        XCTAssertEqual(importedHost?.alias, "Lab")
    }

    func testImportMergesAndKeepsSavedCredentialsWhenTheFileHasNone() async throws {
        let database = try MuxaDatabase(inMemory: true)
        let hosts = GRDBHostRepository(database: database)
        let snippets = GRDBSnippetRepository(database: database)
        let secrets = MemoryBackupSecretStore()
        let host = Host(id: "h", alias: "Old", hostname: "old.invalid", username: "dev", hasPrivateKey: true)
        try await hosts.save(host)
        try await secrets.store(Data("KEY".utf8), for: SecretReference(hostID: "h", kind: .privateKey))
        let service = ConfigBackupService(hostRepository: hosts, snippetRepository: snippets, secretStore: secrets)

        var renamed = host
        renamed.alias = "New"
        try await hosts.save(renamed)
        let archive = try await service.exportArchive(password: "long-enough", includeSecrets: false)
        try await hosts.save(host)
        _ = try await service.importArchive(archive, password: "long-enough")

        let merged = try await hosts.fetch(id: "h")
        XCTAssertEqual(merged?.alias, "New")
        XCTAssertEqual(merged?.hasPrivateKey, true)
        let key = await secrets.retrieve(SecretReference(hostID: "h", kind: .privateKey))
        XCTAssertEqual(key, Data("KEY".utf8))
    }

    func testSecretsRoundTripAndShortOrWrongPasswordsAreRejected() async throws {
        let database = try MuxaDatabase(inMemory: true)
        let hosts = GRDBHostRepository(database: database)
        let snippets = GRDBSnippetRepository(database: database)
        let secrets = MemoryBackupSecretStore()
        try await hosts.save(Host(id: "p", alias: "Pw", hostname: "pw.invalid", username: "u", hasPassword: true))
        try await secrets.store(Data("hunter22".utf8), for: SecretReference(hostID: "p", kind: .password))
        let service = ConfigBackupService(hostRepository: hosts, snippetRepository: snippets, secretStore: secrets)

        do {
            _ = try await service.exportArchive(password: "short", includeSecrets: true)
            XCTFail("A short password must be rejected")
        } catch {
            XCTAssertEqual(error as? ConfigBackupError, .passwordTooShort)
        }

        let archive = try await service.exportArchive(password: "correct horse", includeSecrets: true)
        do {
            _ = try await service.importArchive(archive, password: "wrong password")
            XCTFail("A wrong password must be rejected")
        } catch {
            XCTAssertEqual(error as? AndroidConfigArchiveError, .authenticationFailed)
        }

        try await hosts.delete(id: "p")
        await secrets.deleteAll(hostID: "p")
        _ = try await service.importArchive(archive, password: "correct horse")
        let restored = try await hosts.fetch(id: "p")
        XCTAssertEqual(restored?.hasPassword, true)
        let saved = await secrets.retrieve(SecretReference(hostID: "p", kind: .password))
        XCTAssertEqual(saved, Data("hunter22".utf8))
    }

    func testReadsAndroidVersion2HostSecrets() throws {
        let json = """
        {"version":2,"app":"muxa","hosts":[{"id":"a","alias":"A","hostname":"a.invalid","port":2222,
        "username":"root","transport":"AUTO","password":"pw","keyPassphrase":"pp"}],
        "snippets":[{"name":"ls","body":"ls -la"}]}
        """
        let document = try JSONDecoder().decode(AndroidConfigDocument.self, from: Data(json.utf8))
        XCTAssertEqual(document.hosts.first?.password, "pw")
        XCTAssertEqual(document.hosts.first?.port, 2222)
        XCTAssertNil(document.hosts.first?.privateKeyPem)
        XCTAssertEqual(document.snippets.first?.runOnSelect, false)
        XCTAssertFalse(document.snippets.first?.id.isEmpty ?? true)
    }
}

private actor MemoryBackupSecretStore: SecretStoring {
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

import Foundation

enum ConfigBackupError: Error, Equatable, Sendable {
    case emptyPassword
    case passwordTooShort
    case noHostsImported
}

actor ConfigBackupService {
    /// Same minimum as Android `ConfigExport.MIN_PASSWORD_LENGTH`.
    static let minimumPasswordLength = 8

    private let hostRepository: any HostRepository
    private let snippetRepository: any SnippetRepository
    private let secretStore: any SecretStoring

    init(
        hostRepository: any HostRepository,
        snippetRepository: any SnippetRepository,
        secretStore: any SecretStoring
    ) {
        self.hostRepository = hostRepository
        self.snippetRepository = snippetRepository
        self.secretStore = secretStore
    }

    /// Saved passwords, private keys and key passphrases are included only when
    /// `includeSecrets` is set; the whole file is encrypted either way.
    func exportDocument(includeSecrets: Bool) async throws -> AndroidConfigDocument {
        let hosts = try await hostRepository.fetchAll()
        let snippets = try await snippetRepository.fetchAll()
        var exportedHosts = [AndroidConfigHost]()
        for host in hosts {
            var exported = AndroidConfigHost(
                id: host.id,
                alias: host.alias,
                hostname: host.hostname,
                port: Int(host.port),
                username: host.username,
                transport: host.transport.rawValue
            )
            if includeSecrets {
                if host.hasPassword {
                    exported.password = try await secret(host.id, .password)
                }
                if host.hasPrivateKey {
                    exported.privateKeyPem = try await secret(host.id, .privateKey)
                    exported.keyPassphrase = try await secret(host.id, .privateKeyPassphrase)
                }
            }
            exportedHosts.append(exported)
        }
        return AndroidConfigDocument(
            version: 2,
            app: "muxa",
            hosts: exportedHosts,
            snippets: snippets.map {
                AndroidConfigSnippet(
                    id: $0.id,
                    name: $0.name,
                    body: $0.body,
                    tags: $0.tags.joined(separator: ","),
                    runOnSelect: $0.runOnSelect
                )
            }
        )
    }

    func exportArchive(password: String, includeSecrets: Bool) async throws -> Data {
        guard !password.isEmpty else { throw ConfigBackupError.emptyPassword }
        guard password.count >= Self.minimumPasswordLength else { throw ConfigBackupError.passwordTooShort }
        return try await AndroidConfigArchive.encrypt(
            document: exportDocument(includeSecrets: includeSecrets),
            password: password
        )
    }

    /// Merges into saved hosts: an existing host keeps its saved password and
    /// key unless the file carries new ones. Throws
    /// `AndroidConfigArchiveError.authenticationFailed` for a wrong password.
    func importArchive(_ data: Data, password: String) async throws -> (hosts: Int, snippets: Int) {
        guard !password.isEmpty else { throw ConfigBackupError.emptyPassword }
        let document = try Self.decrypt(data, password: password)
        for entry in document.hosts {
            var host = try await hostRepository.fetch(id: entry.id) ?? Host(
                id: entry.id,
                alias: entry.alias,
                hostname: entry.hostname,
                username: entry.username
            )
            host.alias = entry.alias
            host.hostname = entry.hostname
            host.port = UInt16(clamping: entry.port)
            host.username = entry.username
            if let value = entry.password {
                try await store(value, host.id, .password)
                host.hasPassword = true
            }
            if let value = entry.privateKeyPem {
                try await store(value, host.id, .privateKey)
                host.hasPrivateKey = true
                if let passphrase = entry.keyPassphrase {
                    try await store(passphrase, host.id, .privateKeyPassphrase)
                } else {
                    try await secretStore.delete(SecretReference(hostID: host.id, kind: .privateKeyPassphrase))
                }
            }
            try await hostRepository.save(host)
        }
        for snippet in document.snippets {
            try await snippetRepository.save(
                Snippet(
                    id: snippet.id,
                    name: snippet.name,
                    body: snippet.body,
                    tags: snippet.tags.split(separator: ",").map {
                        $0.trimmingCharacters(in: .whitespaces)
                    }.filter { !$0.isEmpty },
                    runOnSelect: snippet.runOnSelect
                )
            )
        }
        return (document.hosts.count, document.snippets.count)
    }

    /// Older iOS builds trimmed the password; try that form too so their files still open.
    private static func decrypt(_ data: Data, password: String) throws -> AndroidConfigDocument {
        do {
            return try AndroidConfigArchive.decrypt(document: data, password: password)
        } catch AndroidConfigArchiveError.authenticationFailed {
            let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != password, !trimmed.isEmpty else {
                throw AndroidConfigArchiveError.authenticationFailed
            }
            return try AndroidConfigArchive.decrypt(document: data, password: trimmed)
        }
    }

    private func secret(_ hostID: String, _ kind: SecretKind) async throws -> String? {
        try await secretStore.retrieve(SecretReference(hostID: hostID, kind: kind))
            .flatMap { String(data: $0, encoding: .utf8) }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    private func store(_ value: String, _ hostID: String, _ kind: SecretKind) async throws {
        try await secretStore.store(Data(value.utf8), for: SecretReference(hostID: hostID, kind: kind))
    }
}

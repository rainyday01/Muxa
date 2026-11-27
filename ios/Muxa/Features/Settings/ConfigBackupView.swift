import SwiftUI
import UniformTypeIdentifiers

struct ConfigBackupView: View {
    let service: ConfigBackupService
    @State private var password = ""
    @State private var confirmation = ""
    @State private var includeSecrets = false
    @State private var confirmIncludeSecrets = false
    @State private var isWorking = false
    @State private var isExporting = false
    @State private var isImporting = false
    @State private var exportDocument = BackupFileDocument(data: Data())
    @State private var message: String?

    private var passwordIsLongEnough: Bool {
        password.count >= ConfigBackupService.minimumPasswordLength
    }

    private var canExport: Bool {
        passwordIsLongEnough && password == confirmation && !isWorking
    }

    var body: some View {
        Form {
            Section {
                SecureField("Archive password", text: $password)
                    .textContentType(.newPassword)
                    .accessibilityIdentifier("backup.password")
                SecureField("Repeat password (export)", text: $confirmation)
                    .textContentType(.newPassword)
                    .accessibilityIdentifier("backup.password-confirm")
            } header: {
                Text("Password")
            } footer: {
                Text(passwordHint)
            }
            Section("Export") {
                Toggle("Include saved passwords and keys", isOn: $includeSecrets)
                    .accessibilityIdentifier("backup.include-keys")
                    .onChange(of: includeSecrets) { _, enabled in
                        if enabled {
                            confirmIncludeSecrets = true
                        }
                    }
                Button("Export encrypted archive") {
                    Task { await exportArchive() }
                }
                .disabled(!canExport)
                .accessibilityIdentifier("backup.export")
            }
            Section("Import") {
                Button("Import archive") {
                    isImporting = true
                }
                .disabled(password.isEmpty || isWorking)
                .accessibilityIdentifier("backup.import")
                Text("Hosts that already exist are updated and keep their saved passwords and keys.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Backup")
        .overlay {
            if isWorking {
                ProgressView()
            }
        }
        .fileExporter(
            isPresented: $isExporting,
            document: exportDocument,
            contentType: .json,
            defaultFilename: "muxa-config"
        ) { result in
            switch result {
            case .success:
                message = "Archive saved."
            case .failure:
                message = "The archive could not be saved."
            }
        }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.json, .data, .plainText],
            allowsMultipleSelection: false
        ) { result in
            guard case let .success(urls) = result, let url = urls.first else { return }
            Task { await importArchive(from: url) }
        }
        .confirmationDialog(
            "Include saved passwords and keys?",
            isPresented: $confirmIncludeSecrets,
            titleVisibility: .visible
        ) {
            Button("Include") { includeSecrets = true }
            Button("Leave out", role: .cancel) { includeSecrets = false }
        } message: {
            Text("They stay in the encrypted file. Anyone with the file and its password can read them.")
        }
        .alert("Backup", isPresented: Binding(
            get: { message != nil },
            set: {
                if !$0 {
                    message = nil
                }
            }
        )) {
            Button("OK") { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private var passwordHint: String {
        if !password.isEmpty, !passwordIsLongEnough {
            return "Use at least 8 characters to export."
        }
        if !confirmation.isEmpty, password != confirmation {
            return "The passwords do not match."
        }
        return "Uses the Muxa archive format, so Android and iPhone can exchange hosts and snippets."
    }

    private func exportArchive() async {
        isWorking = true
        defer { isWorking = false }
        do {
            exportDocument = try await BackupFileDocument(
                data: service.exportArchive(password: password, includeSecrets: includeSecrets)
            )
            isExporting = true
        } catch ConfigBackupError.passwordTooShort {
            message = "Use at least 8 characters."
        } catch {
            message = "The configuration could not be exported."
        }
    }

    private func importArchive(from url: URL) async {
        isWorking = true
        defer { isWorking = false }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        do {
            let data = try Data(contentsOf: url)
            let result = try await service.importArchive(data, password: password)
            message = "Imported \(result.hosts) hosts and \(result.snippets) snippets."
        } catch AndroidConfigArchiveError.authenticationFailed {
            message = "Wrong password, or the file is damaged."
        } catch {
            message = "This file is not a Muxa archive."
        }
    }
}

private struct BackupFileDocument: FileDocument {
    static let readableContentTypes = [UTType.json]
    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration _: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

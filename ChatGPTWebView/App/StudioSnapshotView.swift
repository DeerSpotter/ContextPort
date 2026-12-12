import SwiftUI
import UniformTypeIdentifiers

// Portable authoring data only. No conversation, credentials, share grants,
// command reports, automatic authorization, or execution approvals.
struct StudioSnapshot: Codable {
    let schemaVersion: Int
    let extensions: ExtensionLibrary
    let legacyTools: LocalTools
    let providerRules: ProviderRuleStore
    let workspace: WorkspaceConfigurationStore
    static let maxBytes = 32 * 1024 * 1024

    static func capture() throws -> Self {
        Self(schemaVersion: 1, extensions: try ExtensionLibrary.load(), legacyTools: try LocalTools.load(),
             providerRules: try ProviderRuleStore.load(), workspace: try WorkspaceConfigurationStore.load())
    }
    func validate() throws {
        guard schemaVersion == 1 else { throw ExtensionFailure("Unsupported Studio snapshot schema.") }
        _ = try extensions.encoded()
        try providerRules.active.validate()
        try providerRules.previous?.validate()
        try workspace.active.validate()
        try workspace.previous?.validate()
        guard (0..<Int.max).contains(workspace.revision),
              legacyTools.active.count <= 64, legacyTools.previous.count <= 64 else {
            throw ExtensionFailure("Invalid workspace revision or tool count.")
        }
        for (name, code) in Array(legacyTools.active) + Array(legacyTools.previous) {
            guard name.range(of: #"^[A-Za-z0-9_-]{1,100}\.py$"#, options: .regularExpression) != nil,
                  !code.isEmpty, ExtensionPackage.bounded(code, 524288) else {
                throw ExtensionFailure("Invalid legacy Python file in snapshot.")
            }
        }
    }
    func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(self)
        guard data.count <= Self.maxBytes else { throw ExtensionFailure("Studio snapshot exceeds 32 MiB.") }
        return data
    }
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxBytes else { throw ExtensionFailure("Studio snapshot exceeds 32 MiB.") }
        let snapshot = try JSONDecoder().decode(Self.self, from: data)
        try snapshot.validate()
        return snapshot
    }
    static func recoveryURL() throws -> URL {
        try ExtensionLibrary.location().deletingLastPathComponent().appendingPathComponent("StudioSnapshot-before-restore.json")
    }
    // Each store is replaced atomically. Before changing any store save a
    // portable recovery snapshot; roll back every changed file on failure.
    // If iOS terminates mid-restore, the recovery snapshot remains exportable.
    @MainActor
    func apply() throws {
        try validate()
        let before = try Self.capture()
        try before.encoded().write(to: Self.recoveryURL(), options: .atomic)
        let encoder = JSONEncoder()
        let writes: [(URL, Data)] = [
            (try ExtensionLibrary.location(), try extensions.encoded()),
            (try LocalTools.location(), try encoder.encode(legacyTools)),
            (try ProviderRuleStore.location(), try encoder.encode(providerRules)),
            (try WorkspaceConfigurationStore.location(), try encoder.encode(workspace))
        ]
        let originals = try writes.map { (url, _) in
            (url, FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil)
        }
        // Never import approvals with source; invalidate both package and
        // individual legacy version approvals before applying replacement.
        CustomToolRegistry.shared.revokeAllApprovals()
        var changed = 0
        do {
            for (url, data) in writes {
                try data.write(to: url, options: .atomic)
                changed += 1
            }
        } catch {
            let originalError = error.localizedDescription
            var rollbackErrors: [String] = []
            for (url, bytes) in originals.prefix(changed).reversed() {
                do {
                    if let bytes { try bytes.write(to: url, options: .atomic) }
                    else { try FileManager.default.removeItem(at: url) }
                } catch { rollbackErrors.append(url.lastPathComponent + ": " + error.localizedDescription) }
            }
            throw ExtensionFailure("Restore failed: " + originalError +
                (rollbackErrors.isEmpty ? ". Previous stores restored; approvals need re-enabling." :
                    ". Rollback failures: " + rollbackErrors.joined(separator: "; ") + ". Export the recovery snapshot."))
        }
    }
}

@MainActor
struct StudioSnapshotView: View {
    @ObservedObject private var engine = ExtensionEngine.shared
    @State private var staged: StudioSnapshot?
    @State private var status = ""
    @State private var importing = false
    @State private var exporting = false
    @State private var confirming = false
    @State private var busy = false
    @State private var document: LocalToolBackupDocument?

    var body: some View {
        Form {
            Section("Portable Studio snapshot") {
                Text("Includes packages, their state, legacy source and previous versions, provider rules and workspace layout. Does not include chats, credentials, share grants, command reports or execution approvals. Package state and source may contain private data; store exports securely.")
                Button("Export current Studio snapshot") { export(recovery: false) }
                Button("Export pre-restore recovery snapshot") { export(recovery: true) }
                Button("Import Studio snapshot") { importing = true }
                    .disabled(busy || engine.busy || !ExtensionSafety.permitsPython)
            }
            if let staged {
                Section("Review imported source") {
                    Text("\(staged.extensions.active.count) packages, \(staged.legacyTools.active.count) legacy files. Provider and workspace configuration will also be replaced.")
                    ForEach(staged.extensions.active.values.sorted { $0.id < $1.id }) { package in
                        DisclosureGroup(package.id + " " + package.version) {
                            Text(verbatim: package.source).font(.caption.monospaced()).textSelection(.enabled)
                            ForEach(package.dependencies.keys.sorted(), id: \.self) { name in
                                Text(name).font(.headline)
                                Text(verbatim: package.dependencies[name] ?? "").font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                    }
                    ForEach(staged.legacyTools.active.keys.sorted(), id: \.self) { name in
                        DisclosureGroup(name) {
                            Text(verbatim: staged.legacyTools.active[name] ?? "").font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    Button("Review and restore all Studio data", role: .destructive) { confirming = true }
                        .disabled(busy || engine.busy || !ExtensionSafety.permitsPython)
                }
            }
            if busy { ProgressView("Validating sources…") }
            if !status.isEmpty { Text(verbatim: status).textSelection(.enabled) }
        }
        .navigationTitle("Studio Backup")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                staged = try StudioSnapshot.decode(try handle.read(upToCount: StudioSnapshot.maxBytes + 1) ?? Data())
                status = "Snapshot validated. Review the source before restoring."
            } catch { status = error.localizedDescription }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .json,
                      defaultFilename: "ContextPort-StudioSnapshot-v1.json") { result in
            switch result {
            case .success: status = "Snapshot exported."
            case .failure(let error): status = error.localizedDescription
            }
        }
        .confirmationDialog("Trust and replace Studio data?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Validate source and restore", role: .destructive) {
                if let staged { Task { await restore(staged) } }
            }
        } message: {
            Text("The current snapshot is backed up first. Restored code does not run automatically. Re-enable exact versions individually. A legacy companion override takes effect only after restart.")
        }
    }

    private func export(recovery: Bool) {
        do {
            let data = try recovery ? Data(contentsOf: StudioSnapshot.recoveryURL()) : StudioSnapshot.capture().encoded()
            document = LocalToolBackupDocument(data: data)
            exporting = true
        } catch { status = error.localizedDescription }
    }
    private func restore(_ snapshot: StudioSnapshot) async {
        guard !busy, !engine.busy, ExtensionSafety.permitsPython else { return }
        busy = true
        defer { busy = false }
        do {
            for package in Array(snapshot.extensions.active.values) + Array(snapshot.extensions.previous.values) {
                try await engine.validate(package)
            }
            for (name, source) in Array(snapshot.legacyTools.active) + Array(snapshot.legacyTools.previous) {
                try await engine.validateLegacy(source, service: name == "file_service.py")
            }
            guard ExtensionSafety.permitsPython, !engine.busy else { throw ExtensionFailure("Permission or runtime state changed before restore.") }
            try snapshot.apply()
            staged = nil
            status = "Studio data restored. Previous snapshot retained. Review and re-enable exact code versions."
        } catch { status = error.localizedDescription }
    }
}

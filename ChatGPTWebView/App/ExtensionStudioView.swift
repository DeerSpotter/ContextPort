import SwiftUI
import UniformTypeIdentifiers
import CryptoKit
import UIKit

private final class PackageDownloadDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Only the exact user-approved URL is fetched. No cookies or redirects.
        completionHandler(nil)
    }
}

enum ExtensionIntake {
    static func download(_ address: String, sha256: String) async throws -> Data {
        guard let url = URL(string: address), url.scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.fragment == nil,
              sha256.range(of: #"^[0-9a-fA-F]{64}$"#, options: .regularExpression) != nil else {
            throw ExtensionFailure("Enter a direct HTTPS package URL and its 64-character SHA-256.")
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: PackageDownloadDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url else {
            throw ExtensionFailure("Package fetch failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)). Use a direct download URL.")
        }
        guard response.expectedContentLength <= Int64(ExtensionPackage.maxBytes) else {
            throw ExtensionFailure("Remote package exceeds 2 MiB.")
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < ExtensionPackage.maxBytes else { throw ExtensionFailure("Remote package exceeds 2 MiB.") }
            data.append(byte)
        }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard actual == sha256.lowercased() else { throw ExtensionFailure("Package checksum mismatch. Expected \(sha256); received \(actual). Nothing installed.") }
        return data
    }
}

@MainActor
struct ExtensionStudioView: View {
    @ObservedObject private var engine = ExtensionEngine.shared
    @ObservedObject private var registry = CustomToolRegistry.shared
    @AppStorage("device.extensionSafeMode") private var safeMode = false
    @State private var library = ExtensionLibrary()
    @State private var loaded = false
    @State private var status = ""
    @State private var source = ""
    @State private var address = ""
    @State private var hash = ""
    @State private var staged: ExtensionPackage?
    @State private var stagedLibrary: ExtensionLibrary?
    @State private var fetching = false
    @State private var importing = false
    @State private var exporting = false
    @State private var backup = false
    @State private var document: LocalToolBackupDocument?
    @State private var confirm = false
    @State private var restoring = false
    @State private var enableAfterInstall = false
    init(prefillURL: String = "", prefillDigest: String = "") {
        _address = State(initialValue: prefillURL)
        _hash = State(initialValue: prefillDigest)
    }

    var body: some View {
        Form {
            Section("Extension library") {
                Text("Install and replace versioned .cpx packages without rebuilding ContextPort. A package can define a workflow, input form, output view, bundled Python modules and tests. Trusted Python has the app's actual permissions; it is not sandboxed.")
                if safeMode { Text("Safe mode is active. Execution and installation are disabled; backups and recovery remain available.").foregroundColor(.orange) }
                ForEach(library.active.values.sorted { $0.id < $1.id }) { package in
                    NavigationLink {
                        ExtensionRunnerView(package: package)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(package.title)
                            Text(package.id + " · " + package.version).font(.caption)
                        }
                    }
                    Button("Edit " + package.id) { edit(package) }
                    if library.previous[package.id] != nil {
                        Button("Review previous " + package.id) {
                            if let prior = library.previous[package.id] { stage(prior) }
                        }.disabled(safeMode)
                    }
                }
                Button("Create example package") { edit(.example) }
                Button("Reload library") { reload() }
            }
            Section("Download package into ContextPort") {
                TextField("Direct HTTPS .cpx URL", text: $address)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                TextField("Expected SHA-256", text: $hash)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Download and inspect") {
                    Task { await download() }
                }.disabled(fetching || safeMode || engine.busy || address.isEmpty || hash.isEmpty)
                Text("Downloads are staged in app memory, checksum-verified and reviewed before installation. The app chooses its own storage location; no arbitrary destination or automatic execution. A package link tapped in chat pre-fills these fields.")
            }
            Section("Package editor") {
                Button("Paste package JSON for review") {
                    if let pasted = UIPasteboard.general.string, pasted.utf8.count <= ExtensionPackage.maxBytes {
                        source = pasted; staged = nil; enableAfterInstall = false
                        status = "Pasted source. Validate and review before installation."
                    } else { status = "Clipboard has no package text within 2 MiB." }
                }.disabled(safeMode)
                TextEditor(text: $source).font(.system(.footnote, design: .monospaced))
                    .frame(minHeight: 220).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("Validate and preview package") {
                    do { stage(try ExtensionPackage.decode(Data(source.utf8))) }
                    catch { status = error.localizedDescription }
                }.disabled(source.isEmpty || fetching || safeMode)
                Button("Import package from Files") { backup = false; importing = true }.disabled(safeMode)
            }
            if let package = staged {
                Section("Staged package · \(package.title)") {
                    Text("ID: \(package.id) · Version: \(package.version) · API: \(package.apiVersion)")
                    Text(package.notes)
                    Text(package.workflow.map(\.detail).joined(separator: " → ")).font(.caption)
                    DisclosureGroup("Review Python and bundled modules") {
                        Text(verbatim: package.source).font(.caption.monospaced()).textSelection(.enabled)
                        ForEach(package.dependencies.keys.sorted(), id: \.self) { name in
                            Text(name).font(.headline)
                            Text(verbatim: package.dependencies[name] ?? "").font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    Button("Run reviewed functional fixtures") {
                        Task {
                            do { status = try await engine.test(package) }
                            catch { status = error.localizedDescription }
                        }
                    }.disabled(safeMode || engine.busy)
                    Text("Tests execute trusted Python with app permissions, but native package state is disposable during tests.")
                        .font(.caption)
                    Toggle("Enable this exact version for chat requests after install", isOn: $enableAfterInstall)
                    Button("Review and install or replace") { confirm = true }
                        .disabled(!loaded || safeMode || engine.busy)
                }
            }
            Section("Persistent backup and recovery") {
                NavigationLink("Unified Studio backup and restore") { StudioSnapshotView() }
                Button("Export complete extension library") {
                    do {
                        document = LocalToolBackupDocument(data: try ExtensionLibrary.load().encoded())
                        exporting = true
                    } catch { status = error.localizedDescription }
                }.disabled(!loaded)
                Button("Import extension library backup") { backup = true; importing = true }
                    .disabled(safeMode || engine.busy)
                if let restored = stagedLibrary {
                    Text("Backup: \(restored.active.count) active packages, \(restored.previous.count) previous versions. Restoring also replaces package state.")
                    ForEach(restored.active.values.sorted { $0.id < $1.id }) { package in
                        DisclosureGroup(package.id + " " + package.version) {
                            Text(verbatim: package.source).font(.caption.monospaced()).textSelection(.enabled)
                            ForEach(package.dependencies.keys.sorted(), id: \.self) { name in
                                Text(name).font(.headline)
                                Text(verbatim: package.dependencies[name] ?? "").font(.caption.monospaced())
                            }
                        }
                    }
                    Button("Review and restore library") { restoring = true; confirm = true }.disabled(safeMode || engine.busy)
                }
                NavigationLink("Independent extension recovery") { ExtensionRecoveryView() }
                NavigationLink("Existing Python tools") { LocalToolsView() }
            }
            Section("Online monitoring") {
                NavigationLink("Cloud Watches") { CloudWatchView() }
            }
            Section("Native capability registry · API 2") {
                ForEach(ExtensionPackage.Step.allCases, id: \.rawValue) { step in
                    LabeledContent(step.rawValue, value: step.detail).font(.caption)
                }
                Text("No arbitrary native selectors, remote code execution, or filesystem destinations are exposed by this registry.")
            }
            if fetching || engine.busy { ProgressView(engine.busy ? engine.status : "Downloading…") }
            if !status.isEmpty { Text(verbatim: status).font(.footnote).textSelection(.enabled) }
        }
        .navigationTitle("Extension Studio")
        .onAppear(perform: reload)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let limit = backup ? ExtensionLibrary.maxBytes : ExtensionPackage.maxBytes
                let bytes = try handle.read(upToCount: limit + 1) ?? Data()
                if backup { stagedLibrary = try ExtensionLibrary.decode(bytes); status = "Review backup before restoring." }
                else { stage(try ExtensionPackage.decode(bytes)) }
            } catch { status = error.localizedDescription }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .json,
                      defaultFilename: "ContextPort-ExtensionLibrary-v1.json") { result in
            switch result {
            case .success: status = "Library backup exported."
            case .failure(let error): status = error.localizedDescription
            }
        }
        .confirmationDialog(restoring ? "Trust and replace the entire extension library?" : "Trust and install this package?",
                            isPresented: $confirm, titleVisibility: .visible) {
            Button(restoring ? "Validate and restore" : "Validate and install") {
                if restoring, let restored = stagedLibrary { Task { await restore(restored) } }
                else if let staged { let enable = enableAfterInstall; Task { await install(staged, enable: enable) } }
                restoring = false
            }
            Button("Cancel", role: .cancel) { restoring = false }
        } message: {
            Text("Installed Python has app-level permissions. No package runs automatically on installation. Chat tool execution remains separately approved.")
        }
    }

    private func reload() {
        do { library = try ExtensionLibrary.load(); loaded = true }
        catch { loaded = false; status = error.localizedDescription }
    }
    private func edit(_ package: ExtensionPackage) {
        do { source = String(decoding: try package.encoded(), as: UTF8.self); status = "Edit the package JSON, then validate and preview." }
        catch { status = error.localizedDescription }
    }
    private func stage(_ package: ExtensionPackage) {
        enableAfterInstall = false
        staged = package
        stagedLibrary = nil
        edit(package)
        status = "Package structurally validated. Review source and install when ready."
    }
    private func download() async {
        guard !fetching, !safeMode else { return }
        fetching = true
        defer { fetching = false }
        do {
            let bytes = try await ExtensionIntake.download(address, sha256: hash)
            stage(try ExtensionPackage.decode(bytes))
            status = "Downloaded and SHA-256 verified. Review staged package."
        } catch { status = error.localizedDescription }
    }
    private func install(_ package: ExtensionPackage, enable: Bool) async {
        guard ExtensionSafety.permitsPython, !engine.busy else { return }
        do {
            try await engine.validate(package)
            guard ExtensionSafety.permitsPython else { throw ExtensionFailure("Extension permission changed.") }
            var current = try ExtensionLibrary.load()
            try current.replace(package)
            try current.save()
            registry.setPackageEnabled(enable, package: package)
            library = current
            status = "Installed \(package.id) \(package.version) into Application Support. Previous version retained. No IPA rebuild."
        } catch { status = error.localizedDescription }
    }
    private func restore(_ restored: ExtensionLibrary) async {
        guard ExtensionSafety.permitsPython, !engine.busy else { return }
        do {
            for package in Array(restored.active.values) + Array(restored.previous.values) {
                try await engine.validate(package)
            }
            guard ExtensionSafety.permitsPython else { throw ExtensionFailure("Extension permission changed.") }
            let url = try ExtensionLibrary.location()
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.copyItem(at: url, to: url.deletingLastPathComponent()
                    .appendingPathComponent("ExtensionLibrary-before-restore-" + UUID().uuidString + ".json"))
            }
            try restored.save(to: url)
            registry.revokePackageApprovals()
            library = restored
            loaded = true
            stagedLibrary = nil
            status = "Library restored; review and enable exact package versions again."
        } catch { status = error.localizedDescription }
    }
}

@MainActor
struct ExtensionRunnerView: View {
    let package: ExtensionPackage
    @ObservedObject private var engine = ExtensionEngine.shared
    @ObservedObject private var registry = CustomToolRegistry.shared
    @AppStorage("device.extensionSafeMode") private var safeMode = false
    @State private var values: [String: String] = [:]
    @State private var input = ""
    @State private var output = ""
    @State private var status = ""
    @State private var confirm = false

    var body: some View {
        Form {
            Section(package.title) {
                Text(package.notes)
                Text("Version \(package.version)")
                Toggle("Allow chat to request this exact package", isOn: Binding(
                    get: { registry.packageEnabled(package) },
                    set: { registry.setPackageEnabled($0, package: package) }
                )).disabled(safeMode)
                Text("Chat requests require local approval. You may approve execution and returning its output together, or review the result separately.").font(.caption)
            }
            Section("Input") {
                if package.fields.isEmpty {
                    TextEditor(text: $input).frame(minHeight: 100)
                } else {
                    ForEach(package.fields) { field in
                        if field.kind == .toggle {
                            Toggle(field.label, isOn: Binding(
                                get: { values[field.id] == "true" },
                                set: { values[field.id] = $0 ? "true" : "false" }))
                        } else {
                            TextField(field.label, text: Binding(
                                get: { values[field.id] ?? field.initial },
                                set: { values[field.id] = $0 }))
                                .keyboardType(field.kind == .number ? .numbersAndPunctuation : .default)
                        }
                    }
                }
                Button(engine.busy ? "Queue reviewed workflow" : "Run reviewed workflow") { confirm = true }
                    .disabled(safeMode || engine.queuedCount >= 16)
                if engine.busy {
                    ProgressView(engine.status)
                    Text("\(engine.queuedCount) jobs waiting").font(.caption)
                    Button("Cancel waiting jobs", role: .destructive) { engine.cancelQueued() }.disabled(engine.queuedCount == 0)
                }
            }
            if !output.isEmpty {
                Section("Result") {
                    ExtensionOutputView(package: package, output: output)
                    ShareLink("Export result as text", item: output)
                }
            }
            if !status.isEmpty { Text(verbatim: status).textSelection(.enabled) }
        }
        .navigationTitle(package.title)
        .onAppear { values = Dictionary(uniqueKeysWithValues: package.fields.map { ($0.id, $0.initial) }) }
        .confirmationDialog("Run this trusted local workflow?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Approve execution") {
                Task {
                    do {
                        let value = package.fields.isEmpty ? input : String(decoding: try JSONEncoder().encode(values), as: UTF8.self)
                        output = try await engine.run(package, input: value)
                        status = "Completed"
                    } catch { status = error.localizedDescription }
                }
            }
        }
    }
}

struct ExtensionOutputView: View {
    let package: ExtensionPackage
    let output: String
    var body: some View {
        if package.output == .table,
           let rows = try? JSONDecoder().decode([[String]].self, from: Data(output.utf8)) {
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { row in
                        HStack(alignment: .top) {
                            ForEach(Array(row.element.enumerated()), id: \.offset) { cell in
                                Text(verbatim: cell.element).frame(width: 120, alignment: .leading).font(.footnote)
                            }
                        }
                        Divider()
                    }
                }
            }
        } else if package.output == .chart,
                  let points = try? JSONDecoder().decode([ExtensionPackage.ChartPoint].self, from: Data(output.utf8)) {
            let maximum = max(1, points.map { abs($0.value) }.max() ?? 1)
            ForEach(Array(points.enumerated()), id: \.offset) { item in
                VStack(alignment: .leading) {
                    Text("\(item.element.label): \(item.element.value)")
                    ProgressView(value: abs(item.element.value) / maximum)
                }
            }
        } else { Text(verbatim: output).textSelection(.enabled) }
    }
}

@MainActor
struct ExtensionRecoveryView: View {
    @AppStorage("device.extensionSafeMode") private var safeMode = false
    @ObservedObject private var engine = ExtensionEngine.shared
    @State private var status = ""
    @State private var reset = false
    var body: some View {
        Form {
            Section("Native recovery · no extension code") {
                Toggle("Extension safe mode", isOn: $safeMode)
                    .onChange(of: safeMode) { enabled in if enabled { engine.cancelQueued() } }
                Text("Safe mode blocks new trusted Python execution and uses the bundled companion after restart. It preserves installed source, state and approvals. It cannot terminate a running Python interpreter.")
                Button("Restart companion with current safe mode") {
                    Task { await CompanionSession.shared.refresh(forceRestart: true); status = CompanionSession.shared.status }
                }.disabled(engine.busy)
                Button("Back up and reset package library", role: .destructive) { reset = true }.disabled(engine.busy)
                NavigationLink("Unified Studio backup and restore") { StudioSnapshotView() }
                NavigationLink("Provider configuration recovery") { ProviderRulesView() }
                NavigationLink("Existing recovery tools") { DeviceRecoveryCenter() }
                if !status.isEmpty { Text(verbatim: status).textSelection(.enabled) }
            }
        }
        .navigationTitle("Extension Recovery")
        .confirmationDialog("Preserve a backup and replace the active library with an empty one?", isPresented: $reset, titleVisibility: .visible) {
            Button("Back up and reset", role: .destructive) {
                do {
                    let backup = try ExtensionLibrary.backupAndReset()
                    CustomToolRegistry.shared.revokePackageApprovals()
                    status = backup.map { "Library backed up to " + $0.lastPathComponent } ?? "Library reset."
                } catch { status = error.localizedDescription }
            }
        }
    }
}

import SwiftUI
import UniformTypeIdentifiers
import CryptoKit

struct LocalTools: Codable {
    var active: [String: String] = [:]
    var previous: [String: String] = [:]

    static func location() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true).appendingPathComponent("LocalTools-v1.json")
    }

    static func load() throws -> Self {
        let url = try location()
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    mutating func replace(_ name: String, _ source: String?) throws {
        var next = self
        next.previous[name] = active[name]
        next.active[name] = source
        try JSONEncoder().encode(next).write(to: Self.location(), options: .atomic)
        self = next
    }
}

struct LocalToolsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("device.python") private var allowed = true
    @State private var tools = LocalTools()
    @State private var picking = false
    @State private var importingBackup = false
    @State private var exportingBackup = false
    @State private var backupDocument: LocalToolBackupDocument?
    @State private var stagedBackup: LocalTools?
    @State private var confirmBackup = false
    @State private var name = ""
    @State private var source = ""
    @State private var input = ""
    @State private var output = ""
    @State private var status = ""
    @State private var busy = false
    @State private var confirming = false
    @State private var editing = false
    @State private var draftName = ""
    @State private var draftSource = ""
    @ObservedObject private var registry = CustomToolRegistry.shared
    @AppStorage("ExtraDownloadExtensions") private var extensions = ""

    private var service: Bool { name == "file_service.py" }
    private var installed: Bool { tools.active[name] == source && !source.isEmpty }

    var body: some View {
        Form {
            Section("Recovery") {
                NavigationLink("Extension Studio") { ExtensionStudioView() }
                NavigationLink("Provider Send configuration") { ProviderRulesView() }
            }
            Section("Download rules") {
                TextField("Extra extensions, e.g. stp, dwg", text: $extensions)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("Comma-separated changes apply on the next link tap.")
            }
            Section("Persistent tool library") {
                Button("Export tool library backup") {
                    do {
                        let data = try JSONEncoder().encode(LocalTools.load())
                        backupDocument = LocalToolBackupDocument(data: data)
                        exportingBackup = true
                    } catch { status = error.localizedDescription }
                }
                Button("Import tool library backup") { importingBackup = true; picking = true }.disabled(!allowed)
                Text("Backups contain current and previous Python source, not credentials or pending results. Imported code requires local trust and exact-version opt-in again.")
            }
            Section("Custom tool requests") {
                NavigationLink("Review pending tool request") { CustomToolReviewView() }
                Text("Enable reviewed custom tool requests in Device Permissions, then opt in each installed version below. Chat can propose input; execution and result release require local review.")
            }
            Section("Python updates") {
                Text("Only install trusted code. It runs with the app’s permissions, including file and network access. A faulty tool can crash the app.")
                Text("Tools define main(text) or main(text, progress) and return text. The optional progress(message) callback publishes local execution status. Import the same filename to replace a tool. file_service.py replaces the companion after a full app restart.")
                Text("Installed source, previous versions and exact-version approvals are saved in app data outside the IPA. In-place updates with the same app identifier preserve them. Export a backup before uninstalling or changing the app identifier.")
                Text("Enable trusted Python extensions in Settings → Device Permissions before installing or running tools.")
                Button("Import Python file") { importingBackup = false; picking = true }.disabled(!allowed)
                Button("Create or edit Python tool") {
                    draftName = name.isEmpty ? "custom_tool.py" : name
                    draftSource = source.isEmpty ? "def main(text, progress):\n    progress(\"Processing input\")\n    return text\n" : source
                    editing = true
                }.disabled(!allowed)
                Button("Copy installed tool catalog") {
                    let catalog = tools.active.keys.sorted().map { key in
                        let code = tools.active[key] ?? ""
                        return ["name": key, "sha256": SHA256.hash(data: Data(code.utf8)).map { String(format: "%02x", $0) }.joined(),
                                "entry": key == "file_service.py" ? "service" : "main(text)", "execution": "local review required"]
                    }
                    do {
                        let data = try JSONSerialization.data(withJSONObject: catalog, options: [.prettyPrinted, .sortedKeys])
                        UIPasteboard.general.string = String(decoding: data, as: UTF8.self)
                        status = "Copied local tool catalog."
                    } catch { status = error.localizedDescription }
                }.disabled(tools.active.isEmpty)
                ForEach(Set(tools.active.keys).union(tools.previous.keys).sorted(), id: \.self) { key in
                    Button(key + (tools.active[key] == nil ? " (removed)" : "")) {
                        select(key, tools.active[key] ?? "")
                    }
                }
            }
            if !name.isEmpty {
                Section(name) {
                    if !source.isEmpty {
                        Text("SHA-256 " + SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined())
                            .font(.caption).textSelection(.enabled)
                        DisclosureGroup("Review source") {
                            Text(verbatim: source).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        if !installed {
                            Button("Validate and install") { confirming = true }
                        }
                    }
                    if tools.previous[name] != nil {
                        Button("Restore previous version") { save(tools.previous[name]) }
                    }
                    if tools.active[name] != nil {
                        Button(service ? "Restore bundled companion" : "Remove tool", role: .destructive) { save(nil) }
                    }
                }
                if installed && !service {
                    Section("AI discovery") {
                        Toggle("Allow chat to request this exact version", isOn: Binding(
                            get: { registry.isEnabled(name: name, source: source) },
                            set: { registry.setEnabled($0, name: name, source: source) }
                        )).disabled(!allowed)
                        Text("Updating or restoring source requires enabling that version again. A request cannot execute without local approval.")
                    }
                    Section("Run locally") {
                        TextEditor(text: $input).frame(minHeight: 90)
                        Button("Run tool") { invoke("run") }.disabled(!allowed)
                    }
                }
            }
            if busy { ProgressView() }
            if !status.isEmpty { Text(verbatim: status).textSelection(.enabled) }
            if !output.isEmpty {
                Section("Review result") {
                    TextEditor(text: $output).frame(minHeight: 120)
                    Button("Prepare for chat") { model.toolDraft = output }
                        .disabled(model.toolDraft != nil)
                }
            }
        }
        .disabled(busy)
        .navigationTitle("Local Updates & Tools")
        .onAppear {
            do { tools = try LocalTools.load() } catch { status = error.localizedDescription }
        }
        .confirmationDialog(confirmBackup ? "Restore backed-up tool library?" : "Trust this code with ContextPort’s app permissions?",
            isPresented: Binding(get: { confirming || confirmBackup }, set: { visible in
                if !visible { confirming = false; confirmBackup = false }
            }), titleVisibility: .visible) {
            if confirmBackup {
                Button("Validate and restore source", role: .destructive) {
                    if let stagedBackup { restoreBackup(stagedBackup) }
                }
            } else {
                Button("Trust and install " + name) { invoke(service ? "check_service" : "check_tool") }
            }
            Button("Cancel", role: .cancel) { stagedBackup = nil }
        } message: {
            if confirmBackup {
                Text("This replaces the current source library after syntax validation. All restored AI tool versions must be enabled again. A companion override only becomes active after restarting the app.")
            }
        }
        .sheet(isPresented: $editing) {
            NavigationStack {
                Form {
                    TextField("Tool filename", text: $draftName)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    TextEditor(text: $draftSource).font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 240)
                    Button("Review tool") {
                        guard draftName.range(of: #"^[A-Za-z0-9_-]+\.py$"#, options: .regularExpression) != nil,
                              !draftSource.isEmpty, draftSource.utf8.count <= 524288,
                              !draftSource.utf8.contains(0) else {
                            status = "Use a simple .py filename and UTF-8 source up to 512 KB."
                            editing = false
                            return
                        }
                        select(draftName, draftSource)
                        editing = false
                    }
                }.navigationTitle("Edit Python Tool")
                    .toolbar { ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { editing = false }
                    } }
            }
        }
        .fileExporter(isPresented: $exportingBackup, document: backupDocument,
                      contentType: .json, defaultFilename: "ContextPort-Tools-v1.json") { result in
            switch result {
            case .success: status = "Tool library backup exported."
            case .failure(let error): status = error.localizedDescription
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: importingBackup ? [.json] : [.data]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                if importingBackup {
                    let data = try handle.read(upToCount: 8388609) ?? Data()
                    guard data.count <= 8388608 else { throw NativeFileError("Backup exceeds 8 MiB.") }
                    let imported = try JSONDecoder().decode(LocalTools.self, from: data)
                    for (key, code) in Array(imported.active) + Array(imported.previous) {
                        guard key.range(of: #"^[A-Za-z0-9_-]{1,100}\.py$"#, options: .regularExpression) != nil,
                              !code.isEmpty, code.utf8.count <= 524288, !code.utf8.contains(0) else {
                            throw NativeFileError("Invalid source or filename in backup.")
                        }
                    }
                    stagedBackup = imported
                    confirmBackup = true
                } else {
                    let bytes = try handle.read(upToCount: 524289) ?? Data()
                    guard url.pathExtension == "py", !bytes.isEmpty, bytes.count <= 524288,
                          !bytes.contains(0), let code = String(data: bytes, encoding: .utf8) else {
                        status = "Choose a UTF-8 .py file up to 512 KB."
                        return
                    }
                    select(url.lastPathComponent, code)
                }
            } catch { status = error.localizedDescription }
        }
    }

    private func restoreBackup(_ imported: LocalTools) {
        guard allowed, ExtensionSafety.permitsPython else { status = "Extensions disabled or safe mode active."; return }
        busy = true
        DeviceMCPLauncher.queue.async {
            var failure: String?
            for (key, code) in Array(imported.active) + Array(imported.previous) {
                let result = CPInvoke(code, key == "file_service.py" ? "check_service" : "check_tool", "", "")
                if let error = result["error"] { failure = key + ": " + error; break }
            }
            DispatchQueue.main.async {
                busy = false
                stagedBackup = nil
                if let failure { status = failure; return }
                guard allowed, ExtensionSafety.permitsPython else { status = "Python extension permission changed. Nothing restored."; return }
                do {
                    // Preserve the pre-restore library as a separate local backup.
                    let url = try LocalTools.location()
                    let current = try LocalTools.load()
                    let old = url.deletingLastPathComponent().appendingPathComponent("LocalTools-before-restore.json")
                    try JSONEncoder().encode(current).write(to: old, options: .atomic)
                    try JSONEncoder().encode(imported).write(to: url, options: .atomic)
                    for key in Set(current.active.keys).union(imported.active.keys) {
                        registry.setEnabled(false, name: key, source: "")
                    }
                    tools = imported
                    select("", "")
                    status = "Tool library restored. Review and enable the exact versions before use."
                } catch { status = error.localizedDescription }
            }
        }
    }

    private func select(_ key: String, _ code: String) {
        name = key
        source = code
        input = ""
        output = ""
        status = ""
    }

    private func save(_ code: String?) {
        do {
            var current = try LocalTools.load()
            try current.replace(name, code)
            registry.setEnabled(false, name: name, source: "")
            tools = current
            select(name, code ?? "")
            status = service ? "Fully close ContextPort, reopen it and tap Start Companion." : "Saved. Changes are available immediately."
        } catch { status = error.localizedDescription }
    }

    private func invoke(_ mode: String) {
        guard allowed, ExtensionSafety.permitsPython else { status = "Python extensions disabled or safe mode active."; return }
        guard !input.utf8.contains(0) else { status = "Input contains a NUL character."; return }
        busy = true
        status = ""
        output = ""
        let code = source
        if mode == "run" {
            let value = input
            Task { @MainActor in
                defer { busy = false }
                do { output = try await ExtensionEngine.shared.runLegacy(code, input: value); status = "Finished" }
                catch { status = error.localizedDescription }
            }
            return
        }
        let value = ""
        DeviceMCPLauncher.queue.async {
            let result = CPInvoke(code, mode, value, "")
            DispatchQueue.main.async {
                busy = false
                if let error = result["error"] { status = error }
                else if mode == "run" { output = result["ok"] ?? ""; status = "Finished" }
                else { save(code) }
            }
        }
    }
}

// Portable source-only backup; no runtime state, grants or execution approvals.
struct LocalToolBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw NativeFileError("Invalid backup file.") }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

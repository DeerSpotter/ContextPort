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
    @AppStorage("device.python") private var allowed = false
    @State private var tools = LocalTools()
    @State private var picking = false
    @State private var name = ""
    @State private var source = ""
    @State private var input = ""
    @State private var output = ""
    @State private var status = ""
    @State private var busy = false
    @State private var confirming = false
    @AppStorage("ExtraDownloadExtensions") private var extensions = ""

    private var service: Bool { name == "file_service.py" }
    private var installed: Bool { tools.active[name] == source && !source.isEmpty }

    var body: some View {
        Form {
            Section("Download rules") {
                TextField("Extra extensions, e.g. stp, dwg", text: $extensions)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("Comma-separated changes apply on the next link tap.")
            }
            Section("Python updates") {
                Text("Only install trusted code. It runs with the app’s permissions, including file and network access. A faulty tool can crash the app.")
                Text("Tools define main(text) and return text. Import the same filename to replace a tool. file_service.py replaces the companion after a full app restart.")
                Text("Enable trusted Python extensions in Settings → Device Permissions before installing or running tools.")
                Button("Import Python file") { picking = true }.disabled(!allowed)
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
        .confirmationDialog("Trust this code with ContextPort’s app permissions?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Trust and install " + name) { invoke(service ? "check_service" : "check_tool") }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let bytes = try handle.read(upToCount: 524289) ?? Data()
                guard url.pathExtension == "py", !bytes.isEmpty, bytes.count <= 524288,
                      !bytes.contains(0), let code = String(data: bytes, encoding: .utf8) else {
                    status = "Choose a UTF-8 .py file up to 512 KB."
                    return
                }
                select(url.lastPathComponent, code)
            } catch { status = error.localizedDescription }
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
            tools = current
            select(name, code ?? "")
            status = service ? "Fully close ContextPort, reopen it and tap Start Companion." : "Saved. Changes are available immediately."
        } catch { status = error.localizedDescription }
    }

    private func invoke(_ mode: String) {
        guard allowed else { status = "Python extensions disabled in Device Permissions."; return }
        guard !input.utf8.contains(0) else { status = "Input contains a NUL character."; return }
        busy = true
        status = ""
        output = ""
        let code = source
        let value = mode == "run" ? input : ""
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

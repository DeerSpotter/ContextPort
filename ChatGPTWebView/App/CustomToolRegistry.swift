import Foundation
import CryptoKit
import SwiftUI

// Chat discovers opted-in installed versions, never installs code or approves
// execution. Pending requests are session-local and cannot replay on restart.
@MainActor
final class CustomToolRegistry: ObservableObject {
    static let shared = CustomToolRegistry()
    @Published private(set) var enabledVersions: [String: String]
    @Published private(set) var pending: Pending?
    @Published private(set) var busy = false
    @Published private(set) var output: String?
    @Published private(set) var error: String?
    @Published private(set) var released = false
    @Published private(set) var progress = ""
    private var progressObserver: NSObjectProtocol?

    struct Pending: Equatable {
        let id: String
        let conversation: String
        let tool: String
        let digest: String
        let input: String
    }

    private init() {
        enabledVersions = UserDefaults.standard.dictionary(forKey: "device.customToolVersions") as? [String: String] ?? [:]
        progressObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("ContextPortToolProgress"), object: nil, queue: .main
        ) { [weak self] event in
            guard let id = event.userInfo?["requestID"] as? String,
                  let message = event.userInfo?["message"] as? String else { return }
            Task { @MainActor in
                guard let self, self.busy, self.pending?.id == id else { return }
                self.progress = message
            }
        }
    }

    static func digest(_ source: String) -> String {
        SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func validName(_ name: String) -> Bool {
        name != "file_service.py" &&
            name.range(of: #"^[A-Za-z0-9_-]{1,100}\.py$"#, options: .regularExpression) != nil
    }

    func isEnabled(name: String, source: String) -> Bool {
        validName(name) && !source.isEmpty && enabledVersions[name] == Self.digest(source)
    }

    func setEnabled(_ enabled: Bool, name: String, source: String) {
        if enabled && validName(name) && !source.isEmpty {
            enabledVersions[name] = Self.digest(source)
        } else {
            enabledVersions.removeValue(forKey: name)
        }
        UserDefaults.standard.set(enabledVersions, forKey: "device.customToolVersions")
    }

    func packageEnabled(_ package: ExtensionPackage) -> Bool {
        guard let digest = try? package.digest else { return false }
        return enabledVersions[package.id + ".cpx"] == digest
    }

    func setPackageEnabled(_ enabled: Bool, package: ExtensionPackage) {
        let name = package.id + ".cpx"
        if enabled, ExtensionSafety.permitsPython, let digest = try? package.digest,
           let library = try? ExtensionLibrary.load(),
           library.active[package.id] == package {
            enabledVersions[name] = digest
        } else { enabledVersions.removeValue(forKey: name) }
        UserDefaults.standard.set(enabledVersions, forKey: "device.customToolVersions")
    }

    func revokeAllApprovals() {
        enabledVersions = [:]
        UserDefaults.standard.set(enabledVersions, forKey: "device.customToolVersions")
    }

    func revokePackageApprovals() {
        for name in Array(enabledVersions.keys) where name.hasSuffix(".cpx") {
            enabledVersions.removeValue(forKey: name)
        }
        UserDefaults.standard.set(enabledVersions, forKey: "device.customToolVersions")
    }

    private func validatedPackage(_ item: Pending) throws -> ExtensionPackage {
        guard allowed(item.conversation), item.tool.hasSuffix(".cpx"),
              let package = try ExtensionLibrary.load().active[String(item.tool.dropLast(4))],
              packageEnabled(package), try package.digest == item.digest else {
            throw NativeFileError("Package, approved version or conversation changed.")
        }
        _ = try package.checkedInput(item.input)
        return package
    }

    private func validatePending(_ item: Pending) throws {
        if item.tool.hasSuffix(".cpx") { _ = try validatedPackage(item) }
        else { _ = try validatedSource(item) }
    }

    private func allowed(_ conversation: String) -> Bool {
        ExtensionSafety.permitsPython && ChatHealth.enabled && !conversation.isEmpty && UserDefaults.standard.string(forKey: ChatHealth.key) == conversation &&
            AIFilePermissions.allows("request_tool")
    }

    private func validatedSource(_ item: Pending) throws -> String {
        guard allowed(item.conversation), let code = try LocalTools.load().active[item.tool],
              isEnabled(name: item.tool, source: code), Self.digest(code) == item.digest else {
            throw NativeFileError("Tool version, permission or authorized chat changed. Request it again.")
        }
        return code
    }

    func dispatch(operation: String, id: String, conversation: String,
                  params: ContextPortNativeFiles.Parameters) throws -> Data {
        guard allowed(conversation) else { throw NativeFileError("Custom tool requests are disabled or this chat is not authorized.") }
        var result: [String: Any]
        switch operation {
        case "list_tools":
            let tools = try LocalTools.load().active
            let catalog = tools.keys.sorted().compactMap { name -> [String: Any]? in
                guard let code = tools[name], isEnabled(name: name, source: code) else { return nil }
                let schema: [String: Any] = ["type": "object", "properties": ["text": ["type": "string"]],
                    "required": ["text"], "additionalProperties": false]
                return ["name": name, "sha256": Self.digest(code),
                        "description": "Locally reviewed installed Python tool", "inputSchema": schema,
                        "requires_local_approval": true, "watcher_api": "main(text) or main(text, progress); return text"]
            }
            var packages: [[String: Any]] = []
            var packageFailure: String?
            do {
                packages = try ExtensionLibrary.load().active.values.sorted { $0.id < $1.id }.compactMap { package in
                guard packageEnabled(package) else { return nil }
                let fields = package.fields.map { ["id": $0.id, "label": $0.label, "kind": $0.kind.rawValue, "initial": $0.initial] }
                return ["name": package.id + ".cpx", "sha256": try package.digest,
                        "description": package.title, "version": package.version, "api_version": package.apiVersion,
                        "inputSchema": ["type": "object", "properties": ["text": ["type": "string"]], "required": ["text"]],
                        "fields": fields, "input_format": package.fields.isEmpty ? "text" : "JSON object with string values for all fields",
                        "output_format": package.output.rawValue, "requires_local_approval": true]
            }
            } catch { packageFailure = error.localizedDescription }
            result = ["tools": catalog + packages, "execution": "local approval required; optional separate result review"]
            if let packageFailure { result["extension_library_error"] = packageFailure }
        case "request_tool":
            // A released result is durably retained by the receipt ledger.
            // It must not block every subsequent tool request.
            if released && !busy { clear() }
            guard pending == nil, !busy else { throw NativeFileError("Review or clear the existing custom tool request first.") }
            guard let name = params.tool, let input = params.text,
                  input.utf8.count <= 16384, !input.utf8.contains(0) else {
                throw NativeFileError("Choose an enabled installed tool and input text up to 16 KB.")
            }
            let digest: String
            if name.hasSuffix(".cpx") {
                guard let package = try ExtensionLibrary.load().active[String(name.dropLast(4))],
                      packageEnabled(package) else { throw NativeFileError("Choose an enabled installed package.") }
                _ = try package.checkedInput(input)
                digest = try package.digest
            } else {
                guard let code = try LocalTools.load().active[name], isEnabled(name: name, source: code) else {
                    throw NativeFileError("Choose an enabled installed tool.")
                }
                digest = Self.digest(code)
            }
            pending = Pending(id: id, conversation: conversation, tool: name, digest: digest, input: input)
            output = nil; error = nil; released = false; progress = ""
            result = ["state": "pending_device_approval", "request_id": id, "tool": name,
                      "review": "Native approval popup or Server → Custom tool review"]
        case "tool_result":
            guard let item = pending, item.conversation == conversation, params.request_id == item.id else {
                throw NativeFileError("No matching tool request in this app session.")
            }
            try validatePending(item)
            if released {
                if let error { result = ["state": "failed", "error": error, "request_id": item.id] }
                else { result = ["state": "completed", "output": output ?? "", "request_id": item.id] }
            } else {
                result = ["state": busy ? "running" : "awaiting_local_review_or_release", "request_id": item.id]
            }
        default: throw NativeFileError("Unknown custom tool operation.")
        }
        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    }

    func runApproved(returnAutomatically: Bool = false) async {
        guard !busy, let item = pending, output == nil, error == nil else { return }
        do {
            try validatePending(item)
            busy = true
            progress = "Started"
            defer { busy = false }
            if item.tool.hasSuffix(".cpx") {
                let package = try validatedPackage(item)
                let value = try await ExtensionEngine.shared.run(package, input: item.input, requestID: item.id,
                    origin: item.conversation, beforeRun: { try self.validatePending(item) })
                guard pending == item else { return }
                try validatePending(item)
                output = value
            } else {
                let code = try validatedSource(item)
                let value = try await ExtensionEngine.shared.runLegacy(code, input: item.input, requestID: item.id,
                    beforeRun: { try self.validatePending(item) })
                guard pending == item else { return }
                try validatePending(item)
                output = value
            }
        } catch { self.error = error.localizedDescription }
        if returnAutomatically && pending == item && !busy { release() }
    }

    func release() {
        guard let item = pending, !busy, output != nil || error != nil else { return }
        do {
            try validatePending(item)
            // Persist the exact released result at its source, before notifying
            // the observer. A suspended/cancelled monitor must not lose it.
            let key = item.conversation + "|" + item.id
            let ledger = try CommandReceiptLedger.deviceLedger()
            if let receipt = try ledger.read()[key],
               receipt.phase == .running || receipt.phase == .awaitingApproval {
                let payload: [String: Any]
                if let error { payload = ["state": "failed", "error": error, "request_id": item.id] }
                else { payload = ["state": "completed", "output": output ?? "", "request_id": item.id] }
                let json = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                let report = "GF_COMPLETE\nid=" + item.id +
                    "\nworkspace=contextport\ncapability=local.request_tool\nstate=" +
                    (error == nil ? "succeeded" : "failed") + "\npolling_required=false\nresult_json:\n" +
                    String(decoding: json, as: UTF8.self)
                try ledger.complete(key, report: report, succeeded: error == nil)
            }
            released = true
        } catch { self.error = error.localizedDescription; released = false }
    }

    func clear() {
        guard !busy else { return }
        pending = nil; output = nil; error = nil; released = false; progress = ""
    }
}

struct CustomToolReviewView: View {
    @ObservedObject private var registry = CustomToolRegistry.shared
    var body: some View {
        Form { CustomToolReviewControls() }
        .navigationTitle("Custom Tool Review")
    }
}

struct CustomToolReviewControls: View {
    @ObservedObject private var registry = CustomToolRegistry.shared
    @State private var confirm = false
    var inline = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
                Text("Only locally installed and enabled code versions are discoverable. A tool runs with this app's actual permissions. Inspect its source in Local Updates & Tools before approving. Approve execution and return together, or choose to review the result separately.")
                if let item = registry.pending {
                    Text(item.tool).font(.headline)
                    Text("Request " + item.id).font(.caption.monospaced())
                    Text("SHA-256 " + item.digest).font(.caption.monospaced()).textSelection(.enabled)
                    Text("Input")
                    ScrollView {
                        Text(verbatim: item.input).font(.footnote.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: inline ? 100 : 300)
                    if registry.output == nil && registry.error == nil {
                        Button("Approve and run locally") { confirm = true }.disabled(registry.busy)
                    }
                    if registry.busy { ProgressView(registry.progress.isEmpty ? "Running approved tool…" : registry.progress) }
                    if let output = registry.output {
                        Text("Result")
                        ScrollView {
                            Text(verbatim: output).font(.footnote.monospaced()).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: inline ? 120 : 300)
                    }
                    if let error = registry.error { Text(verbatim: error).foregroundColor(.red).textSelection(.enabled) }
                    if registry.output != nil || registry.error != nil {
                        Button(registry.released ? "Result released" : "Release result to authorized chat") {
                            registry.release()
                        }.disabled(registry.released || registry.busy)
                    }
                    Button("Clear request and result", role: .destructive) { registry.clear() }.disabled(registry.busy)
                } else { Text("No pending custom tool request.") }
        }
        .confirmationDialog("Run this installed tool with ContextPort’s permissions?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Run and return output to chat") { Task { await registry.runApproved(returnAutomatically: true) } }
            Button("Run and review result separately") { Task { await registry.runApproved() } }
        }
    }
}

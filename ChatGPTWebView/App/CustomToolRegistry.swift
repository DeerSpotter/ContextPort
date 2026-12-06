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

    private func allowed(_ conversation: String) -> Bool {
        ChatHealth.enabled && !conversation.isEmpty && UserDefaults.standard.string(forKey: ChatHealth.key) == conversation &&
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
            result = ["tools": catalog, "execution": "local approval and result release required"]
        case "request_tool":
            guard pending == nil, !busy else { throw NativeFileError("Review or clear the existing custom tool request first.") }
            guard let name = params.tool, let input = params.text,
                  input.utf8.count <= 16384, !input.utf8.contains(0),
                  let code = try LocalTools.load().active[name], isEnabled(name: name, source: code) else {
                throw NativeFileError("Choose an enabled installed tool and input text up to 16 KB.")
            }
            pending = Pending(id: id, conversation: conversation, tool: name, digest: Self.digest(code), input: input)
            output = nil; error = nil; released = false; progress = ""
            result = ["state": "pending_device_approval", "request_id": id, "tool": name,
                      "review": "Settings → Device Permissions → Review custom tool request"]
        case "tool_result":
            guard let item = pending, item.conversation == conversation, params.request_id == item.id else {
                throw NativeFileError("No matching tool request in this app session.")
            }
            _ = try validatedSource(item)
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

    func runApproved() async {
        guard !busy, let item = pending, output == nil, error == nil else { return }
        do {
            let code = try validatedSource(item)
            busy = true
            progress = "Started"
            defer { busy = false }
            let result: [String: String] = await withCheckedContinuation { continuation in
                DeviceMCPLauncher.queue.async {
                    continuation.resume(returning: CPInvoke(code, "run_watched", item.input, item.id))
                }
            }
            guard pending == item else { return }
            _ = try validatedSource(item)
            if let failure = result["error"] { error = failure }
            else { output = result["ok"] ?? "" }
        } catch { self.error = error.localizedDescription }
    }

    func release() {
        guard let item = pending, !busy, output != nil || error != nil else { return }
        do {
            _ = try validatedSource(item)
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
                Text("Only locally installed and enabled code versions are discoverable. A tool runs with this app's actual permissions. Inspect its source in Local Updates & Tools before approving. Results are private until separately released to the authorized chat.")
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
            Button("Approve execution") { Task { await registry.runApproved() } }
        }
    }
}

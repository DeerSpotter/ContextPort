import CryptoKit
import Darwin
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class CompanionSession: ObservableObject {
    static let shared = CompanionSession()
    @Published private(set) var status = "Local companion has not been checked."
    @Published private(set) var token = ""
    @Published private(set) var sampleVerified = false
    @Published private(set) var verifiedScope = ""
    @Published private(set) var path = ""
    private var checking: Task<Void, Never>?

    func updateShare() async {
        if let checking { await checking.value }
        guard sampleVerified || !token.isEmpty else {
            if ChatHealth.enabled { await refresh() }
            return
        }
        do {
            let shared = try await DeviceMCPLauncher.mount()
            try await DeviceMCPClient(token: token).verifySharing(scope: shared.scope)
            guard shared.scope == Self.currentScope() else {
                throw NativeFileError("Active conversation or folder changed during mount.")
            }
            verifiedScope = shared.scope
            sampleVerified = true
            status = "WebDAV and MCP verified. Sharing \(shared.name) with local write approval."
        } catch {
            verifiedScope = ""
            sampleVerified = false
            status = "Sharing failed. " + error.localizedDescription
        }
    }

    private static func currentScope() -> String {
        let defaults = UserDefaults.standard
        return DeviceMCPLauncher.scope(defaults.data(forKey: ContextPortFileGrant.key),
                                       thread: defaults.string(forKey: "device.healthThread") ?? "")
    }

    func refresh(forceRestart: Bool = false) async {
        if let checking {
            await checking.value
            if !forceRestart { return }
        }
        let task = Task { @MainActor in
            defer { self.checking = nil }
            self.sampleVerified = false
            self.verifiedScope = ""
            self.token = ""
            self.path = ""
            self.status = "Checking local companion…"
            DeveloperLiveInterceptorModel.native("mcp", "refresh_started", detail: "Embedded companion check.")
            do {
                for attempt in 0...1 {
                    DeveloperLiveInterceptorModel.native("mcp", "launcher_started", detail: "attempt=\(attempt + 1); restart=\(attempt == 1)")
                    let session = try await DeviceMCPLauncher.start(restart: forceRestart || attempt == 1)
                    DeveloperLiveInterceptorModel.native("mcp", "launcher_ready", detail: "Local server handle returned; attempting handshake and sample read.")
                    do {
                        let shared = try await DeviceMCPLauncher.mount()
                        let sample = try await DeviceMCPClient(token: session.token)
                            .connectAndRead(path: session.testPath)
                        guard sample == "Hello from ContextPort.\n" else {
                            throw DeviceMCPError(message: "MCP sample read returned unexpected contents.")
                        }
                        try await DeviceMCPClient(token: session.token).verifySharing(scope: shared.scope)
                        guard shared.scope == Self.currentScope() else {
                            throw NativeFileError("Active conversation or folder changed during verification.")
                        }
                        self.path = session.testPath
                        self.token = session.token
                        self.verifiedScope = shared.scope
                        self.sampleVerified = true
                        self.status = "WebDAV and MCP verified. Sharing \(shared.name) with local write approval."
                        DeveloperLiveInterceptorModel.native("mcp", "sample_passed", detail: "Handshake and expected sample content verified.")
                        return
                    } catch where attempt == 0 {
                        // Recreate the actual listener on a stale token, dead socket or failed sample.
                        self.status = "Companion check failed; restarting: " + error.localizedDescription
                        DeveloperLiveInterceptorModel.native("mcp", "retry", detail: DeveloperLiveInterceptorModel.errorIdentity(error))
                        continue
                    }
                }
            } catch {
                let detail = error as NSError
                DeveloperLiveInterceptorModel.native("mcp", "failed", detail: DeveloperLiveInterceptorModel.errorIdentity(error))
                self.status = "Local companion check failed: " + error.localizedDescription +
                    " (\(detail.domain) \(detail.code))"
            }
        }
        checking = task
        await task.value
    }
}

struct DeviceMCPView: View {
    @ObservedObject private var companion = CompanionSession.shared
    @AppStorage("device.autoStart") private var autoStart = true
    @AppStorage("device.automaticRequests") private var automaticRequests = true
    @AppStorage("device.healthThread") private var healthThread = ""
    @AppStorage("device.healthStatus") private var healthStatus = ""
    @AppStorage("device.nativeFileGrant") private var nativeGrant = Data()
    @State private var pickingFolder = false
    @State private var grantStatus = ""
    @State private var grantConversation = ""
    @State private var promptCopied = false
    @State private var manual = false
    @EnvironmentObject private var appModel: AppModel
    @State private var token = ""
    @State private var path = ""
    @State private var status = ""
    @State private var fileText: String?
    @State private var isBusy = false

    var body: some View {
        Form {
            NavigationLink("Local Updates & Tools") { LocalToolsView() }
            Section("AI starter prompt") {
                Text("Saved chats are automatically authorized while automatic requests are enabled. Send this prompt in the chat to check the connection and list the shared folder.")
                Button {
                    UIPasteboard.general.string = ChatHealth.toolInstructions
                    promptCopied = true
                } label: {
                    Label(promptCopied ? "Starter prompt copied" : "Copy starter prompt", systemImage: "doc.on.doc")
                }
                Text("In the chat menu, tap Insert AI Starter Prompt directly below Save Context to add it to your draft.")
                DisclosureGroup("Preview starter prompt") {
                    Text(verbatim: ChatHealth.toolInstructions).textSelection(.enabled)
                }
            }
            Section("Connection scope") {
                Text(companion.sampleVerified ? "WebDAV and MCP ready." : "Local MCP is not currently verified.")
                Text("Authorized chat requests run through the local MCP client. WebDAV and MCP share the same folder.")
            }
            Section("Native local file access") {
                BundledDeviceLink()
                NavigationLink("Device Permissions") { DevicePermissions() }
                NavigationLink("Pending file change") { PendingWriteView() }
                NavigationLink("Optional persistent WebDAV") { IndependentHelperView() }
                NavigationLink("Browse with app permissions") { DeviceDirectory(url: URL(fileURLWithPath: "/", isDirectory: true)) }
                Text("Authorized chats start in Documents/AI Files. Select another folder to replace it. The conversation may list and read files in that folder without repeated prompts. Contents are sent to the chat provider. Do not select folders containing secrets or unrelated private files.")
                if let grant = ContextPortFileGrant.load(nativeGrant), grant.conversation == healthThread {
                    Label(grant.name, systemImage: "folder")
                    Button("Revoke folder access", role: .destructive) {
                        nativeGrant = Data()
                        grantStatus = "Selected folder revoked. Sharing returns to AI Files."
                        DeveloperLiveInterceptorModel.native("permissions", "folder_revoked", detail: "User revoked folder access.")
                    }
                }
                Button("Choose folder for this chat") {
                    grantConversation = healthThread
                    pickingFolder = true
                }.disabled(healthThread.isEmpty || !autoStart)
                if !grantStatus.isEmpty { Text(grantStatus) }
            }
            Section("Automatic ChatGPT reports") {
                Toggle("Automatically authorize every saved chat", isOn: Binding(
                    get: { automaticRequests },
                    set: { value in
                        if value { automaticRequests = true }
                        else { ChatHealth.revokeAutomaticRequests() }
                    }))
                Text("Every loaded saved ChatGPT conversation is automatically authorized while enabled. A new chat starts in Documents/AI Files. File changes and tool execution still require local approval.")
                Button("Authorize current chat") {
                    NotificationCenter.default.post(name: ChatHealth.authorize, object: nil)
                }.disabled(!autoStart)
                if !healthThread.isEmpty {
                    Text("Active conversation " + String(healthThread.split(separator: "|").last ?? ""))
                }
                Button("Revoke automatic reports", role: .destructive) {
                    ChatHealth.revokeAutomaticRequests()
                }.disabled(!automaticRequests)
                Text(healthStatus)
            }
            Section("Chat access") {
                ForEach(ChatDeviceRequest.tools, id: \.self) { tool in
                    NavigationLink(tool.capitalized) {
                        ChatDeviceReview(request: ChatDeviceRequest(tool: tool))
                    }
                }
                Button("Prepare tool instructions for chat") {
                    appModel.toolDraft = "For device requests, offer a clickable Markdown link to https://contextport.invalid/TOOL replacing TOOL with diagnostics, downloads, jobs, id, pwd, read or write. I approve locally and send results back. Read and write use my Files selection. For write, provide the text separately. Never put secrets in links."
                }.disabled(appModel.toolDraft != nil)
            }
            Section("Troubleshooting") {
                NavigationLink("Device Console") {
                    DeviceConsole()
                }
            }
            Section("Connection") {
                Toggle("Start automatically", isOn: $autoStart)
                Text(companion.status)
                Text("WebDAV  http://127.0.0.1:8091/shared/").textSelection(.enabled)
                Text("MCP  http://127.0.0.1:8091/mcp").textSelection(.enabled)
                Text("Starts on launch and checks again on return. iOS may suspend background activity. Turning startup off takes effect after quitting. Authorized chat requests return results automatically.")
                Button("Copy local bearer token for another device app") {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": companion.token]],
                        options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
                }.disabled(!companion.sampleVerified)
                Toggle("Use a separate companion token", isOn: $manual)
                if manual {
                    SecureField("Companion token", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }
                Button("Reconnect local companion") { startCompanion() }
                    .disabled(isBusy)
                Button("Restart local services") {
                    Task { await companion.refresh(forceRestart: true) }
                }.disabled(isBusy)
                Text("Build " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"))
                Text("Source " + (Bundle.main.object(forInfoDictionaryKey: "ContextPortSourceCommit") as? String ?? "unknown"))
                    .font(.caption.monospaced()).textSelection(.enabled)
                NavigationLink("Command receipts and recovery") { CommandReceiptRecoveryView() }
                Button("Test Connection") { run(readPath: nil) }
                    .disabled(!canConnect)
            }
            Section("Read Approved File") {
                TextField("/private/var/mobile/…", text: $path)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Read File") { run(readPath: path) }
                    .disabled(!canConnect || !path.hasPrefix("/"))
            }
            if isBusy {
                ProgressView()
            }
            if !status.isEmpty {
                Text(status)
            }
            if let fileText {
                Section("File Contents") {
                    Text(fileText.isEmpty ? "(Empty file)" : fileText)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                    Button("Prepare for Chat") { appModel.toolDraft = fileText }
                        .disabled(fileText.isEmpty || appModel.toolDraft != nil)
                    Button("Copy for Chat") {
                        UIPasteboard.general.string = fileText
                        status = "Copied. Paste into your chat to share it."
                    }
                }
            }
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            do {
                guard !grantConversation.isEmpty, grantConversation == healthThread, autoStart else {
                    throw NativeFileError("Conversation authorization changed. Select the folder again.")
                }
                let url = try result.get()
                nativeGrant = try ContextPortFileGrant.select(url, conversation: grantConversation)
                DeveloperLiveInterceptorModel.native("permissions", "folder_granted", detail: "Folder bookmark saved for authorized conversation; path excluded.")
                grantStatus = "Folder access granted to this conversation."
            } catch { grantStatus = error.localizedDescription }
        }
        .navigationTitle("Device MCP")
        .onReceive(companion.$token) { _ in
            if !manual && path.isEmpty { path = companion.path }
        }
        .onChange(of: manual) { enabled in
            path = enabled ? "" : companion.path
            fileText = nil
            status = ""
        }
    }

    private var canConnect: Bool {
        !isBusy && (manual ? token : companion.token).count >= 32
    }

    private func startCompanion() {
        guard !isBusy else { return }
        isBusy = true
        fileText = nil
        status = ""
        manual = false
        Task { @MainActor in
            await companion.refresh()
            path = companion.path
            isBusy = false
        }
    }

    private func run(readPath: String?) {
        guard canConnect else { return }
        let credential = manual ? token : companion.token
        isBusy = true
        status = ""
        fileText = nil
        Task { @MainActor in
            defer { isBusy = false }
            do {
                let client = DeviceMCPClient(token: credential)
                let text = try await client.connectAndRead(path: readPath)
                fileText = text
                status = readPath == nil ? "Connected to the device companion." : "File read successfully."
            } catch {
                status = error.localizedDescription
            }
        }
    }
}

final class DeviceMCPClient: NSObject, URLSessionTaskDelegate {
    private let token: String
    private static let protocolVersion = "2025-11-25"
    private static let endpoint = URL(string: "http://127.0.0.1:8091/mcp")!

    init(token: String) {
        self.token = token
    }

    func connectAndRead(path: String?) async throws -> String? {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let handshake = try await request(
            in: session, method: "initialize", id: 1,
            params: [
                "protocolVersion": Self.protocolVersion,
                "capabilities": [String: String](),
                "clientInfo": ["name": "ContextPort", "version": "1"]
            ]
        )
        guard
            handshake["protocolVersion"] as? String == Self.protocolVersion,
            let info = handshake["serverInfo"] as? [String: Any],
            info["name"] as? String == "contextport-ios-files"
        else {
            throw DeviceMCPError(message: "Unexpected device companion or protocol version.")
        }

        _ = try await request(in: session, method: "notifications/initialized", id: nil)
        guard let path else { return nil }

        let result = try await request(
            in: session, method: "tools/call", id: 2,
            params: ["name": "read_file", "arguments": ["path": path]]
        )
        guard let blocks = result["content"] as? [[String: Any]],
              let value = blocks.first?["text"] as? String else {
            throw DeviceMCPError(message: "The companion returned no file contents.")
        }
        if result["isError"] as? Bool == true {
            throw DeviceMCPError(message: value)
        }
        guard let bytes = Data(base64Encoded: value),
              let text = String(data: bytes, encoding: .utf8) else {
            throw DeviceMCPError(message: "This view supports UTF-8 text files.")
        }
        return text
    }

    func verifySharing(scope: String) async throws {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let tools = try await request(in: session, method: "tools/list", id: 3)
        let names = (tools["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        guard names.contains("list_files"), names.contains("read_chunk") else {
            throw DeviceMCPError(message: "MCP shared folder tools are missing. Check the installed service version.")
        }
        var probe = URLRequest(url: URL(string: "http://127.0.0.1:8091/shared/")!, timeoutInterval: 8)
        probe.httpMethod = "PROPFIND"
        probe.setValue("0", forHTTPHeaderField: "Depth")
        probe.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (_, response) = try await session.data(for: probe)
        guard (response as? HTTPURLResponse)?.statusCode == 207 else {
            throw DeviceMCPError(message: "WebDAV /shared/ discovery failed.")
        }
        _ = try await sharedFile("list_files", path: ".", offset: 0, limit: 1, scope: scope)
    }

    func sharedFile(_ operation: String, path: String, offset: Int, limit: Int, scope: String, text: String? = nil) async throws -> Data {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var arguments: [String: Any] = ["path": path, "offset": offset, "limit": limit, "scope": scope]
        if operation == "request_delete" { arguments = ["path": path, "scope": scope] }
        if operation == "request_write" {
            guard let text else { throw DeviceMCPError(message: "Missing proposed text.") }
            arguments = ["path": path, "text": text, "scope": scope]
        }
        let result = try await request(in: session, method: "tools/call", id: 4,
            params: ["name": operation == "read_file" ? "read_chunk" : operation, "arguments": arguments])
        guard let blocks = result["content"] as? [[String: Any]], let text = blocks.first?["text"] as? String else {
            throw DeviceMCPError(message: "Missing MCP file result.")
        }
        if result["isError"] as? Bool == true { throw DeviceMCPError(message: text) }
        let data = Data(text.utf8)
        guard try JSONSerialization.jsonObject(with: data) is [String: Any] else {
            throw DeviceMCPError(message: "Invalid MCP file result.")
        }
        return data
    }

    private func request(in session: URLSession, method: String, id: Int?,
                         params: [String: Any] = [:]) async throws -> [String: Any] {
        var body: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        if let id { body["id"] = id }

        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw DeviceMCPError(message: "Invalid response from the device companion.")
        }
        if response.statusCode == 401 {
            throw DeviceMCPError(message: "The device companion rejected the token.")
        }
        guard (200..<300).contains(response.statusCode) else {
            throw DeviceMCPError(message: "The device companion returned HTTP \(response.statusCode).")
        }
        guard let id else { return [:] }
        guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              envelope["jsonrpc"] as? String == "2.0", envelope["id"] as? Int == id else {
            throw DeviceMCPError(message: "Invalid MCP response.")
        }
        if let error = envelope["error"] as? [String: Any],
           let message = error["message"] as? String {
            throw DeviceMCPError(message: message)
        }
        guard let result = envelope["result"] as? [String: Any] else {
            throw DeviceMCPError(message: "Missing MCP result.")
        }
        return result
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct DeviceMCPError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}


enum DeviceMCPLauncher {
    static let queue = DispatchQueue(label: "ContextPort.Python")
    private static var running: (token: String, testPath: String)?

    // Accessed only on the serialized Python queue. Keep the Files permission alive while mounted.
    private static var activeBookmark: URL?

    static func scope(_ data: Data?, thread: String) -> String {
        SHA256.hash(data: Data(thread.utf8) + Data([0]) + (data ?? Data()))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func mount() async throws -> (scope: String, name: String) {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    func publish(_ fd: Int32, _ scope: String) throws {
                        if let error = CPInvoke("", "mount", String(fd), scope)["error"] {
                            throw DeviceMCPError(message: error)
                        }
                    }
                    var mounted = false
                    defer {
                        if !mounted, let error = CPInvoke("", "mount", "-1", "")["error"] {
                            DeveloperLiveInterceptorModel.native("mcp", "unmount_failed", detail: error)
                        }
                    }
                    activeBookmark?.stopAccessingSecurityScopedResource()
                    activeBookmark = nil
                    let defaults = UserDefaults.standard
                    let thread = defaults.string(forKey: "device.healthThread") ?? ""
                    let data = defaults.data(forKey: ContextPortFileGrant.key)
                    let identifier = scope(data, thread: thread)
                    if let data, !data.isEmpty, !thread.isEmpty {
                        guard let grant = ContextPortFileGrant.load(data), grant.conversation == thread else {
                            throw DeviceMCPError(message: "Folder authorization changed. Select the folder again.")
                        }
                        if grant.devicePath != nil {
                            // Same ordinary descriptor mount as a Files grant.
                            // MCP and WebDAV use descriptor-relative traversal and
                            // reviewed writes with the actual app permissions.
                            try grant.withDeviceFolder { try publish($0, identifier) }
                            mounted = true
                            return (identifier, "app-accessible " + grant.name)
                        }
                        let url = try grant.resolvedFolder()
                        if url.startAccessingSecurityScopedResource() { activeBookmark = url }
                        do {
                            try grant.withFolder { try publish($0, identifier) }
                        } catch {
                            activeBookmark?.stopAccessingSecurityScopedResource()
                            activeBookmark = nil
                            throw error
                        }
                        mounted = true
                        return (identifier, grant.name)
                    }
                    let files = FileManager.default
                    let folder = try files.url(for: .documentDirectory, in: .userDomainMask,
                        appropriateFor: nil, create: true).appendingPathComponent("AI Files", isDirectory: true)
                    try files.createDirectory(at: folder, withIntermediateDirectories: true)
                    let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard fd >= 0 else { throw NativeFileError.posix() }
                    defer { Darwin.close(fd) }
                    try publish(fd, identifier)
                    mounted = true
                    return (identifier, "Documents/AI Files")
                })
            }
        }
    }

    static func diagnostics() -> String {
        ["Frameworks/Python.framework/Python", "python/lib/python3.14", "file_service.py"]
            .map { check(Bundle.main.bundlePath + "/" + $0, mode: R_OK) }
            .joined(separator: "\n")
    }

    // Fixed bundled-code probe, not a remotely supplied Python command.
    static func verifyBundledRuntime() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                let source = """
                def main(text):
                    import sys, ast, traceback, base64, hmac, json, os, stat
                    import socket, threading, http.server
                    if sys.version_info[:2] != (3, 14):
                        raise RuntimeError("Unexpected embedded Python version: " + sys.version)
                    if not os.path.isdir(sys.prefix):
                        raise RuntimeError("Embedded Python prefix missing")
                    if not all(function in os.supports_dir_fd for function in (os.open,)):
                        raise RuntimeError("Descriptor-relative file access unavailable")
                    return "ContextPort Python 3.14 ready"
                """
                let result = CPInvoke(source, "run", "", "")
                if let error = result["error"] {
                    continuation.resume(throwing: DeviceMCPError(message: error))
                } else if result["ok"] == "ContextPort Python 3.14 ready" {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: DeviceMCPError(message: "Embedded Python returned an unexpected probe result."))
                }
            }
        }
    }

    static func start(restart: Bool = false) async throws -> (token: String, testPath: String) {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if restart {
                    if let error = CPInvoke("", "stop_service", "", "")["error"] {
                        continuation.resume(throwing: DeviceMCPError(message: error))
                        return
                    }
                    running = nil
                }
                continuation.resume(with: Result { try launch() })
            }
        }
    }

    static func check(_ path: String, mode: Int32) -> String {
        let result = path.withCString { access($0, mode) }
        let code = errno
        if result == 0 {
            return path + (mode == X_OK ? " — executable" : " — readable")
        }
        return path + " — " + String(cString: strerror(code)) + " (errno \(code))"
    }

    private static func launch() throws -> (token: String, testPath: String) {
        if let running { return running }
        let files = FileManager.default
        guard let script = Bundle.main.path(forResource: "file_service", ofType: "py") else {
            throw DeviceMCPError(message: diagnostics())
        }
        let folder = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                   appropriateFor: nil, create: true)
            .resolvingSymlinksInPath().appendingPathComponent("Device MCP", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let sample = folder.appendingPathComponent("hello.txt")
        try Data("Hello from ContextPort.\n".utf8).write(to: sample, options: .atomic)
        let grants = folder.appendingPathComponent("grants.json")
        try JSONSerialization.data(withJSONObject: [sample.path(percentEncoded: false): "read"]).write(to: grants, options: .atomic)

        var generator = SystemRandomNumberGenerator()
        let token = (0..<32).map { _ in
            String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator))
        }.joined()

        let defaults = UserDefaults.standard
        // If a custom companion crashed during startup, the next launch uses
        // the bundled service. This marker is not a success claim.
        let marker = "device.customCompanionStarting"
        if defaults.bool(forKey: marker) {
            defaults.set(true, forKey: ExtensionSafety.key)
            defaults.removeObject(forKey: marker)
        }
        let custom = ExtensionSafety.permitsPython ? try LocalTools.load().active["file_service.py"] : nil
        let source = try custom ?? String(contentsOfFile: script, encoding: .utf8)
        if custom != nil {
            defaults.set(true, forKey: marker)
            defaults.synchronize()
        }
        defer { defaults.removeObject(forKey: marker) }
        if let error = CPInvoke(source, "service", token, grants.path(percentEncoded: false))["error"] {
            throw DeviceMCPError(message: error)
        }
        let session = (token, sample.path(percentEncoded: false))
        running = session
        return session
    }
}

private struct DeviceConsole: View {
    @State private var command = ""
    @State private var output = DeviceMCPLauncher.diagnostics()

    var body: some View {
        Form {
            Section("App access") {
                Text(output)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                Button("Copy Report for Chat") {
                    UIPasteboard.general.string = output
                }
            }
            Section("Local commands") {
                TextField("check, id, pwd, or clear", text: $command)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit(run)
                Button("Run", action: run)
                Button("Run Diagnostics") {
                    output = DeviceMCPLauncher.diagnostics()
                }
            }
        }
        .navigationTitle("Device Console")
    }

    private func run() {
        let input = command.trimmingCharacters(in: .whitespacesAndNewlines)
        command = ""
        switch input {
        case "check":
            output = DeviceMCPLauncher.diagnostics()
        case "id":
            output = "uid=\(getuid()) euid=\(geteuid()) gid=\(getgid())"
        case "pwd":
            output = FileManager.default.currentDirectoryPath
        case "clear":
            output = ""
        default:
            output = "Available commands: check, id, pwd, clear"
        }
    }
}

struct DeviceDirectory: View {
    let url: URL
    @State private var items: [URL] = []
    @State private var failure: String?
    @State private var loaded = false
    @AppStorage("device.healthThread") private var thread = ""
    @AppStorage("device.nativeFileGrant") private var grant = Data()
    @AppStorage("device.autoStart") private var automatic = true
    @State private var confirmShare = false
    @State private var confirmedThread = ""
    @State private var confirmedGrant = Data()
    @State private var shareStatus = ""
    @ObservedObject private var companion = CompanionSession.shared

    var body: some View {
        List {
            Text(url.path).textSelection(.enabled)
            if let failure { Text(failure).foregroundColor(.red) }
            Section("Share selected folder") {
                if url.path == "/" {
                    Text("Browse into the specific folder you want to share. Root browsing remains local.")
                        .font(.footnote)
                } else {
                    Button("Share this folder with MCP and WebDAV") {
                        confirmedThread = thread
                        confirmedGrant = grant
                        confirmShare = true
                    }
                    .disabled(thread.isEmpty || !automatic || !loaded || failure != nil)
                    .accessibilityIdentifier("shareNativeBrowserFolder")
                    if thread.isEmpty { Text("Open a saved ChatGPT conversation with automatic requests enabled first.").font(.caption) }
                }
                Text(companion.status).font(.caption)
                if !shareStatus.isEmpty { Text(verbatim: shareStatus).font(.footnote).textSelection(.enabled) }
            }
            ForEach(items, id: \.self) { item in
                if item.hasDirectoryPath {
                    NavigationLink {
                        AnyView(DeviceDirectory(url: item))
                    } label: {
                        Label(item.lastPathComponent, systemImage: "folder")
                    }
                } else {
                    ShareLink(item: item) {
                        Label(item.lastPathComponent, systemImage: "doc")
                    }
                    NavigationLink("Inspect or edit " + item.lastPathComponent) { LocalFileEditor(path: item.path) }
                }
            }
        }
        .navigationTitle(url.lastPathComponent)
        .task(id: url) { await reload() }
        .refreshable { await reload() }
        .confirmationDialog("Share this folder with the authorized chat?", isPresented: $confirmShare, titleVisibility: .visible) {
            Button("Share selected folder") {
                do {
                    guard automatic, !thread.isEmpty, thread == confirmedThread,
                          grant == confirmedGrant else {
                        throw NativeFileError("Authorization or folder changed. Review the selection again.")
                    }
                    grant = try ContextPortFileGrant.device(url, conversation: thread)
                    shareStatus = "Folder selected. Check the MCP and WebDAV verification status."
                } catch { shareStatus = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(url.path + "\nThe authorized chat and local token holders can read accessible files in this folder. Select only intended files, not unrelated private data. File changes still require local review.")
        }
    }

    @MainActor private func reload() async {
        let directory = url
        do {
            loaded = false
            items = try await Task.detached { try NativeDeviceFilesystem.list(directory) }.value
            failure = nil
            loaded = true
        } catch {
            loaded = false
            items = []
            failure = error.localizedDescription
        }
    }
}

// One review state for Settings and the native chat approval card.
@MainActor
final class PendingWriteReview: ObservableObject {
    static let shared = PendingWriteReview()
    struct Proposal: Decodable, Equatable {
        let identity: String
        let id: String
        let path: String
        let text: String
        let replacing: Bool
        let deleting: Bool
        var allowed: Bool {
            guard AIFilePermissions.allows(deleting ? "request_delete" : "request_write") else { return false }
            if replacing && !deleting {
                return (UserDefaults.standard.object(forKey: "device.replace") as? Bool) ?? true
            }
            return true
        }
    }

    struct Outcome {
        let ticket: String
        let state: String
        let detail: String
    }

    @Published private(set) var proposal: Proposal?
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    @Published private(set) var expectedTicket: String?
    @Published private(set) var expectedConversation: String?
    @Published private(set) var outcome: Outcome?
    private var previewThread = ""
    private var previewGrant: Data?
    private init() {}

    func begin(ticket: String, conversation: String) {
        expectedConversation = conversation
        expectedTicket = ticket
        proposal = nil
        outcome = nil
        status = "Loading exact file proposal…"
        if !busy { review("preview") }
    }

    func end(ticket: String) {
        guard expectedTicket == ticket else { return }
        expectedTicket = nil
        expectedConversation = nil
    }

    func review(_ action: String) {
        guard !busy, expectedTicket == nil || outcome == nil else { return }
        let reviewed = proposal
        let ticket = reviewed?.id ?? ""
        let defaults = UserDefaults.standard
        let thread = defaults.string(forKey: "device.healthThread") ?? ""
        let grant = defaults.data(forKey: ContextPortFileGrant.key)
        if action != "preview" {
            guard let reviewed, reviewed.id == ticket, !ticket.isEmpty,
                  previewThread == thread, previewGrant == grant,
                  expectedTicket == nil || expectedTicket == ticket else {
                status = "Share or request changed. Refresh before reviewing."
                return
            }
        }
        busy = true
        DeviceMCPLauncher.queue.async {
            let defaults = UserDefaults.standard
            let scope = DeviceMCPLauncher.scope(grant, thread: thread)
            let response: [String: String]
            do {
                guard (defaults.string(forKey: "device.healthThread") ?? "") == thread,
                      defaults.data(forKey: ContextPortFileGrant.key) == grant else {
                    throw NativeFileError("Authorized share changed before review.")
                }
                var backup = ""
                if action == "approve" || action == "claim_device" {
                    guard let reviewed, reviewed.allowed else {
                        throw NativeFileError("Action disabled in Device Permissions.")
                    }
                    if reviewed.deleting { backup = try DeviceFiles.backups().path }
                }
                if action == "claim_device" {
                    guard ReviewedDeviceChange.enabled, let reviewed,
                          let data = defaults.data(forKey: ContextPortFileGrant.key),
                          let grant = ContextPortFileGrant.load(data), grant.devicePath != nil,
                          grant.conversation == defaults.string(forKey: "device.healthThread") else {
                        throw NativeFileError("Enable protected writes and select a device folder first.")
                    }
                    let claim = CPInvoke("", action, ticket, scope)
                    if let error = claim["error"] { throw NativeFileError(error) }
                    guard let json = claim["ok"],
                          try JSONDecoder().decode(Proposal.self, from: Data(json.utf8)) == reviewed else {
                        throw NativeFileError("Request changed. Review a fresh request.")
                    }
                    let saved = try grant.withDeviceFolder { root in
                        guard reviewed.allowed, defaults.data(forKey: ContextPortFileGrant.key) == data else {
                            throw NativeFileError("Permission changed during approval.")
                        }
                        return try ReviewedDeviceChange.apply(root: root, relative: reviewed.path,
                            expected: reviewed.identity, contents: reviewed.deleting ? nil : Data(reviewed.text.utf8),
                            stillAllowed: {
                                reviewed.allowed && defaults.data(forKey: ContextPortFileGrant.key) == data &&
                                    defaults.string(forKey: "device.healthThread") == grant.conversation
                            })
                    }
                    response = ["ok": "Protected change completed. " + (saved.map { "Backup " + $0 } ?? "Created new file.")]
                } else {
                    response = CPInvoke(backup, action, ticket, scope)
                }
            } catch {
                response = ["error": error.localizedDescription]
            }
            DispatchQueue.main.async {
                self.busy = false
                guard (UserDefaults.standard.string(forKey: "device.healthThread") ?? "") == thread,
                      UserDefaults.standard.data(forKey: ContextPortFileGrant.key) == grant else {
                    self.proposal = nil
                    self.status = "Authorized share changed; review result is not transferable."
                    return
                }
                if let error = response["error"] {
                    if action == "claim_device" {
                        self.proposal = nil
                        self.status = error + " Refresh the queue. If empty, request the change again."
                        self.outcome = Outcome(ticket: ticket, state: "failed", detail: error)
                    } else {
                        self.status = error
                        // A failed initial preview must not strand the watcher
                        // indefinitely. No file change has been approved here.
                        if action == "preview", let expected = self.expectedTicket {
                            self.outcome = Outcome(ticket: expected, state: "failed", detail: error)
                        }
                    }
                    return
                }
                guard let value = response["ok"], !value.isEmpty else {
                    self.status = "File review returned no outcome. No change confirmed."
                    if let expected = self.expectedTicket {
                        self.outcome = Outcome(ticket: expected, state: "failed", detail: self.status)
                    }
                    return
                }
                self.proposal = nil
                if value == "{}" {
                    self.status = "No pending file change."
                    if let expected = self.expectedTicket {
                        self.outcome = Outcome(ticket: expected, state: "failed", detail: "Pending ticket unavailable; no change confirmed.")
                    }
                    return
                }
                if action != "preview" {
                    self.status = value
                    let completed = action == "approve" && (value.hasPrefix("Saved ") || value.hasPrefix("Deleted ")) ||
                        action == "claim_device" && value.hasPrefix("Protected change completed.")
                    let rejected = action == "reject" && value == "Rejected"
                    self.outcome = Outcome(ticket: ticket, state: completed ? "completed" : rejected ? "rejected" : "failed", detail: value)
                    return
                }
                do {
                    let candidate = try JSONDecoder().decode(Proposal.self, from: Data(value.utf8))
                    guard self.expectedTicket == nil || candidate.id == self.expectedTicket else {
                        self.status = "Pending ticket differs from the requested ticket. No change approved."
                        if let expected = self.expectedTicket {
                            self.outcome = Outcome(ticket: expected, state: "failed", detail: self.status)
                        }
                        return
                    }
                    self.previewThread = thread
                    self.previewGrant = grant
                    self.proposal = candidate
                    self.status = "Verify the destination and contents before approving."
                } catch {
                    self.status = error.localizedDescription
                    if let expected = self.expectedTicket {
                        self.outcome = Outcome(ticket: expected, state: "failed", detail: self.status)
                    }
                }
            }
        }
    }
}

struct PendingWriteView: View {
    @ObservedObject private var model = PendingWriteReview.shared

    var body: some View {
        Form {
            PendingWriteControls()
        }
        .navigationTitle("Pending file change")
        .onAppear { if !model.busy && model.proposal == nil { model.review("preview") } }
    }
}

struct PendingWriteControls: View {
    @ObservedObject private var model = PendingWriteReview.shared
    @ObservedObject private var companion = CompanionSession.shared
    @AppStorage("device.protectedWrites") private var protectedWrites = false
    @AppStorage("device.nativeFileGrant") private var grantData = Data()
    var inline = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !inline { Text(companion.status).font(.footnote) }
            if let proposal = model.proposal {
                Text(proposal.deleting ? "Delete file" : (proposal.replacing ? "Replace existing file" : "Create file"))
                    .font(.headline)
                Text(verbatim: proposal.path).textSelection(.enabled)
                if proposal.deleting {
                    Text("Approval backs up this file, then deletes the original.").font(.caption)
                } else {
                    ScrollView {
                        Text(verbatim: proposal.text).font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: inline ? 130 : 320)
                    Text("Approval saves the complete text above. Replacing can change metadata.").font(.caption)
                }
                if !proposal.allowed { Text("Blocked by Device Permissions. You can still reject.").font(.caption) }
                ViewThatFits(in: .horizontal) {
                    HStack { rejectButton; approveButton(proposal) }
                    VStack(alignment: .leading) { rejectButton; approveButton(proposal) }
                }
                if protectedWrites, ContextPortFileGrant.load(grantData)?.devicePath != nil {
                    Text("Shared-folder approvals use app permissions. The optional protected helper is separate from MCP and WebDAV.").font(.caption)
                }
            }
            if model.busy { ProgressView() }
            Text(verbatim: model.status).font(.caption).textSelection(.enabled)
            Button("Refresh request") { model.review("preview") }.font(.footnote)
        }
        .disabled(model.busy)
    }

    private var rejectButton: some View {
        Button("Reject") { model.review("reject") }.buttonStyle(.bordered)
    }

    private func approveButton(_ proposal: PendingWriteReview.Proposal) -> some View {
        Button(proposal.deleting ? "Back up and delete" : (proposal.replacing ? "Approve replacement" : "Approve creation"),
               role: proposal.deleting || proposal.replacing ? .destructive : nil) {
            model.review("approve")
        }
        .buttonStyle(.borderedProminent)
        .disabled(!proposal.allowed)
    }
}

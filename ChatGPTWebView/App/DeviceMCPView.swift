import Darwin
import Foundation
import SwiftUI
import UIKit

struct DeviceMCPView: View {
    @EnvironmentObject private var appModel: AppModel
    @State private var token = ""
    @State private var path = ""
    @State private var status = ""
    @State private var fileText: String?
    @State private var isBusy = false

    var body: some View {
        Form {
            Section("Troubleshooting") {
                NavigationLink("Device Console") {
                    DeviceConsole()
                }
            }
            Section("Connection") {
                SecureField("Companion token", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Start Companion") { startCompanion() }
                    .disabled(isBusy)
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
        .navigationTitle("Device MCP")
    }

    private var canConnect: Bool {
        !isBusy && token.count >= 32
    }

    private func startCompanion() {
        guard !isBusy else { return }
        isBusy = true
        fileText = nil
        status = "Starting the device companion…"
        Task { @MainActor in
            defer { isBusy = false }
            do {
                let launch = try DeviceMCPLauncher.start()
                token = launch.token
                path = launch.testPath
                let client = DeviceMCPClient(token: launch.token)
                for attempt in 0..<10 {
                    do {
                        _ = try await client.connectAndRead(path: nil)
                        status = "Connected. Tap Read File to test the approved sample."
                        return
                    } catch let error as URLError where error.code == .cannotConnectToHost && attempt < 9 {
                        try await Task.sleep(nanoseconds: 200_000_000)
                    }
                }
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func run(readPath: String?) {
        guard canConnect else { return }
        let credential = token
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

private final class DeviceMCPClient: NSObject, URLSessionTaskDelegate {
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


private enum DeviceMCPLauncher {
    private static let interpreters = [
        "/var/jb/usr/local/bin/python3.14",
        "/var/jb/usr/bin/python3",
        "/usr/bin/python3"
    ]

    private static var scripts: [String] {
        var paths = [
            "/var/jb/usr/share/contextport-ios-mcp/file_service.py",
            "/usr/share/contextport-ios-mcp/file_service.py"
        ]
        if let bundled = Bundle.main.path(forResource: "file_service", ofType: "py") {
            paths.insert(bundled, at: 0)
        }
        return paths
    }

    static func diagnostics() -> String {
        var lines = [ProcessInfo.processInfo.operatingSystemVersionString, "Effective UID: \(geteuid())"]
        lines.append(contentsOf: interpreters.map { check($0, mode: X_OK) })
        lines.append(contentsOf: scripts.map { check($0, mode: R_OK) })
        return lines.joined(separator: "\n")
    }

    static func check(_ path: String, mode: Int32) -> String {
        let result = path.withCString { access($0, mode) }
        let code = errno
        if result == 0 {
            return path + (mode == X_OK ? " — executable" : " — readable")
        }
        return path + " — " + String(cString: strerror(code)) + " (errno \(code))"
    }

    static func start() throws -> (token: String, testPath: String) {
        let files = FileManager.default
        guard let python = interpreters.first(where: { files.isExecutableFile(atPath: $0) }),
              let script = scripts.first(where: { files.isReadableFile(atPath: $0) }) else {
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

        let argumentStrings: [String] = [python, "-I", script, grants.path(percentEncoded: false)]
        let environmentStrings = ["CONTEXTPORT_MCP_TOKEN=" + token]
        var arguments: [UnsafeMutablePointer<CChar>?] = argumentStrings.map { value in
            value.withCString { strdup($0) }
        }
        var environment: [UnsafeMutablePointer<CChar>?] = environmentStrings.map { value in
            value.withCString { strdup($0) }
        }
        arguments.append(nil)
        environment.append(nil)
        defer {
            arguments.forEach { free($0) }
            environment.forEach { free($0) }
        }
        guard arguments.dropLast().allSatisfy({ $0 != nil }),
              environment.dropLast().allSatisfy({ $0 != nil }) else {
            throw DeviceMCPError(message: "Could not prepare the companion process.")
        }

        var process: pid_t = 0
        let result = python.withCString { executable in
            posix_spawn(&process, executable, nil, nil, &arguments, &environment)
        }
        guard result == 0 else {
            throw DeviceMCPError(message: "iOS could not start the companion: \(String(cString: strerror(result))).")
        }
        let child = process
        DispatchQueue.global(qos: .utility).async {
            while waitpid(child, nil, 0) == -1 && errno == EINTR {}
        }
        return (token, sample.path(percentEncoded: false))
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

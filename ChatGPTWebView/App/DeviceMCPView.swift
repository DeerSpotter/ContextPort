import SwiftUI
import UIKit

struct DeviceMCPView: View {
    @State private var token = ""
    @State private var path = ""
    @State private var status = ""
    @State private var fileText: String?
    @State private var isBusy = false

    var body: some View {
        Form {
            Section("Connection") {
                SecureField("Companion token", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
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

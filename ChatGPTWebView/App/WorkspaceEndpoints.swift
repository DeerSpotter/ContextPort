import Foundation
import SwiftUI
import Security

enum WorkspaceEndpointKind: String, Codable, CaseIterable, Identifiable {
    case mcp, server
    var id: String { rawValue }
    var title: String { self == .mcp ? "MCP server" : "HTTP server" }
}

enum WorkspaceMCPTransport: String, Codable, CaseIterable, Identifiable {
    case streamableHTTP, legacySSE
    var id: String { rawValue }
    var title: String { self == .streamableHTTP ? "Streamable HTTP" : "Legacy HTTP + SSE" }
}

struct WorkspaceEndpoint: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ""
    var address = ""
    var kind: WorkspaceEndpointKind = .mcp
    var chatEnabled = false
    // Stored only in the device-only Keychain registry, never in layout JSON.
    var bearer = ""
    var transport: WorkspaceMCPTransport?
    var allowLocalHTTP: Bool?
    var oauth: WorkspaceOAuthConfiguration?
    var oauthToken: WorkspaceOAuthToken?

    var usesLegacySSE: Bool { kind == .mcp && transport == .legacySSE }
    var credentialDescription: String {
        if oauth != nil { return "saved OAuth access token" }
        return bearer.isEmpty ? "none" : "saved local bearer token"
    }

    func accessToken() throws -> String {
        guard let oauth else { return bearer }
        guard let token = oauthToken, token.configuration == oauth, token.resource == address,
              token.expiresAt.map({ $0 > Date().addingTimeInterval(15) }) ?? true else {
            throw NativeFileError("OAuth login required or expired. Open the endpoint card to sign in or refresh; no automatic retry.")
        }
        return token.accessToken
    }

    // Strict numeric loopback/RFC1918 IPv4 only; no DNS resolution or global ATS relaxation.
    static func localHost(_ host: String) -> Bool {
        let fields = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = fields.compactMap { UInt8($0) }
        guard fields.count == 4, octets.count == 4,
              zip(fields, octets).allSatisfy({ String($0.0) == String($0.1) }) else { return false }
        return octets[0] == 127 || octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1])) || (octets[0] == 192 && octets[1] == 168)
    }

    func validatedURL() throws -> URL {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 100, address.utf8.count <= 2048,
              let parts = URLComponents(string: address),
              let host = parts.host, !host.isEmpty, parts.user == nil,
              parts.password == nil, parts.fragment == nil, parts.query == nil,
              let url = parts.url,
              parts.scheme == "https" || (parts.scheme == "http" && allowLocalHTTP == true && Self.localHost(host) && bearer.isEmpty && oauth == nil),
              bearer.utf8.count <= 4096,
              bearer.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }) else {
            throw NativeFileError("Enter a name and HTTPS URL without credentials, query or fragment. HTTP requires explicit LAN opt-in, a private numeric IPv4 address, and no authentication. Bearer tokens must be printable ASCII without spaces.")
        }
        if let oauth { try oauth.validate() }
        return url
    }
}

@MainActor
final class WorkspaceEndpointRegistry: ObservableObject {
    static let shared = WorkspaceEndpointRegistry()
    @Published private(set) var cards: [WorkspaceEndpoint] = []
    @Published private(set) var failure = ""
    private let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.deerspotter.ContextPort.workspaceEndpoints.v1",
        kSecAttrAccount as String: "registry",
        kSecAttrSynchronizable as String: false
    ]
    private init() { reload() }

    func reload() {
        var query = key
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { cards = []; failure = ""; return }
        do {
            guard status == errSecSuccess, let bytes = value as? Data, bytes.count <= 524288 else {
                throw NativeFileError("Endpoint registry read failed (Keychain status \(status)).")
            }
            let decoded = try JSONDecoder().decode([WorkspaceEndpoint].self, from: bytes)
            guard decoded.count <= 40, Set(decoded.map(\.id)).count == decoded.count else {
                throw NativeFileError("Invalid endpoint registry.")
            }
            for card in decoded { _ = try card.validatedURL() }
            cards = decoded
            failure = ""
        } catch { cards = []; failure = error.localizedDescription }
    }

    private func persist(_ next: [WorkspaceEndpoint]) throws {
        guard failure.isEmpty, next.count <= 40 else { throw NativeFileError("Endpoint registry unavailable or full (40 cards).") }
        let data = try JSONEncoder().encode(next)
        guard data.count <= 524288 else { throw NativeFileError("Endpoint registry exceeds its storage limit.") }
        var status = SecItemUpdate(key as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var entry = key
            entry[kSecValueData as String] = data
            entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(entry as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NativeFileError("Endpoint registry save failed (Keychain status \(status)).") }
        cards = next
    }

    func save(_ card: WorkspaceEndpoint) throws {
        _ = try card.validatedURL()
        var next = cards
        if let index = next.firstIndex(where: { $0.id == card.id }) { next[index] = card }
        else { next.append(card) }
        try persist(next)
    }
    func remove(_ id: UUID) throws { try persist(cards.filter { $0.id != id }) }
    func enabled(_ id: String) -> WorkspaceEndpoint? {
        guard failure.isEmpty, let uuid = UUID(uuidString: id) else { return nil }
        return cards.first { $0.id == uuid && $0.chatEnabled }
    }
    func discover() throws -> Data {
        guard failure.isEmpty else { throw NativeFileError(failure) }
        return try JSONSerialization.data(withJSONObject: ["endpoints": cards.filter(\.chatEnabled).map {
            ["id": $0.id.uuidString, "name": $0.name, "kind": $0.kind.rawValue]
        }], options: [.sortedKeys])
    }
}

// Reject redirects rather than sending credentials or approved arguments to a
// different server. Default platform TLS trust is retained.
final class EndpointNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum WorkspaceEndpointClient {
    static let maxResult = 32 * 1024
    static let maxWire = 128 * 1024

    static func arguments(_ text: String?) throws -> [String: Any] {
        let data = Data((text ?? "{}").utf8)
        guard data.count <= 4096, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeFileError("Tool arguments must be a JSON object of at most 4 KiB.")
        }
        return object
    }

    static func run(_ card: WorkspaceEndpoint, operation: String, tool: String?, text: String?,
                    canProceed: @MainActor () -> Bool) async throws -> (Data, Bool) {
        let url = try card.validatedURL()
        let accessToken = try card.accessToken()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: EndpointNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        func request(_ method: String, body: Data? = nil, version: String? = nil, sessionID: String? = nil, destination: URL? = nil) -> URLRequest {
            var req = URLRequest(url: destination ?? url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            req.httpMethod = method
            req.httpBody = body
            req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            if !accessToken.isEmpty { req.setValue("Bearer " + accessToken, forHTTPHeaderField: "Authorization") }
            if let version { req.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
            if let sessionID { req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
            return req
        }

        // The byte cap also bounds SSE event buffers, including unsolicited events.
        func exchange(_ req: URLRequest, expectedID: String? = nil, notification: Bool = false) async throws -> (Data, HTTPURLResponse) {
            guard await canProceed() else { throw NativeFileError("Endpoint authorization changed before network request.") }
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw NativeFileError("Endpoint HTTP status \((response as? HTTPURLResponse)?.statusCode ?? 0); no automatic retry.")
            }
            if notification {
                guard http.statusCode == 202 || http.statusCode == 204 else {
                    throw NativeFileError("Unexpected MCP notification HTTP status \(http.statusCode).")
                }
                return (Data(), http)
            }
            guard http.expectedContentLength <= Int64(maxWire) else { throw NativeFileError("Endpoint response exceeds 128 KiB.") }
            let sse = http.mimeType?.lowercased() == "text/event-stream"
            if sse && expectedID == nil { throw NativeFileError("HTTP GET cards require a finite text response, not an event stream.") }
            var data = Data()
            var line = Data()
            var event: [String] = []
            var seen = 0
            for try await byte in bytes {
                try Task.checkCancellation()
                seen += 1
                guard seen <= maxWire else { throw NativeFileError("Endpoint response exceeds 128 KiB.") }
                if !sse { data.append(byte); continue }
                if byte != 10 { line.append(byte); continue }
                let value = String(decoding: line, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                line.removeAll(keepingCapacity: true)
                if value.hasPrefix("data:") {
                    let suffix = String(value.dropFirst(5))
                    event.append(suffix.hasPrefix(" ") ? String(suffix.dropFirst()) : suffix)
                } else if value.isEmpty {
                    let eventData = Data(event.joined(separator: "\n").utf8)
                    event.removeAll(keepingCapacity: true)
                    if let object = try? JSONSerialization.jsonObject(with: eventData) as? [String: Any],
                       object["id"] as? String == expectedID, object["method"] == nil {
                        return (eventData, http)
                    }
                }
            }
            if sse { throw NativeFileError("MCP stream ended without the matching response.") }
            return (data, http)
        }

        // Redact exact configured bearer strings from returned text, including
        // nested strings and object keys. This is not a general DLP guarantee.
        func redact(_ value: Any) -> Any {
            guard !accessToken.isEmpty else { return value }
            if let string = value as? String { return string.replacingOccurrences(of: accessToken, with: "[redacted]") }
            if let array = value as? [Any] { return array.map(redact) }
            if let object = value as? [String: Any] {
                var safe: [String: Any] = [:]
                for (key, value) in object {
                    safe[key.replacingOccurrences(of: accessToken, with: "[redacted]")] = redact(value)
                }
                return safe
            }
            return value
        }
        func result(_ object: [String: Any], passed: Bool = true) throws -> (Data, Bool) {
            let data = try JSONSerialization.data(withJSONObject: redact(object), options: [.sortedKeys])
            guard data.count <= maxResult else { throw NativeFileError("Endpoint output exceeds 32 KiB; operation may have completed. Do not replay automatically.") }
            return (data, passed)
        }
        if card.kind == .server {
            guard operation == "endpoint_call", tool == "get", text == nil || text == "{}" else {
                throw NativeFileError("HTTP server cards support only GET on the exact saved URL, with no arguments.")
            }
            let (data, http) = try await exchange(request("GET"))
            guard let body = String(data: data, encoding: .utf8), !body.contains("\0") else { throw NativeFileError("Server response is not UTF-8 text.") }
            return try result(["status": http.statusCode, "body": body])
        }

        if card.usesLegacySSE {
            let legacy = try await LegacyWorkspaceMCP.run(url: url, token: accessToken, session: session,
                operation: operation, tool: tool, text: text, canProceed: canProceed)
            return try result(legacy.0, passed: legacy.1)
        }

        func rpc(_ method: String, params: [String: Any], version: String? = nil, sessionID: String? = nil) async throws -> ([String: Any], HTTPURLResponse) {
            let id = UUID().uuidString
            let payload = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            let (data, http) = try await exchange(request("POST", body: payload, version: version, sessionID: sessionID), expectedID: id)
            guard let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  envelope["jsonrpc"] as? String == "2.0", envelope["id"] as? String == id else {
                throw NativeFileError("Invalid or uncorrelated MCP response.")
            }
            return (envelope, http)
        }
        let (initial, http) = try await rpc("initialize", params: [
            "protocolVersion": "2025-11-25", "capabilities": [String: Any](),
            "clientInfo": ["name": "ContextPort", "version": "1"]
        ])
        guard let initialized = initial["result"] as? [String: Any],
              let version = initialized["protocolVersion"] as? String,
              ["2025-03-26", "2025-06-18", "2025-11-25"].contains(version) else {
            throw NativeFileError("MCP initialization failed or server requires an unsupported protocol version.")
        }
        let sessionID = http.value(forHTTPHeaderField: "Mcp-Session-Id")
        let notification = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "notifications/initialized"])
        _ = try await exchange(request("POST", body: notification, version: version, sessionID: sessionID), notification: true)
        let method: String
        let params: [String: Any]
        if operation == "endpoint_tools" {
            method = "tools/list"
            if let text, !text.isEmpty { params = ["cursor": text] } else { params = [:] }
        } else {
            guard operation == "endpoint_call", let tool, !tool.isEmpty, tool.utf8.count <= 256 else {
                throw NativeFileError("Choose a discovered MCP tool name.")
            }
            method = "tools/call"
            params = ["name": tool, "arguments": try arguments(text)]
        }
        let (envelope, _) = try await rpc(method, params: params, version: version, sessionID: sessionID)
        if let error = envelope["error"] as? [String: Any] { return try result(["error": error], passed: false) }
        guard let value = envelope["result"] as? [String: Any] else { throw NativeFileError("Missing MCP result.") }
        return try result(["result": value], passed: value["isError"] as? Bool != true)
    }
}

@MainActor
struct WorkspaceEndpointEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var registry = WorkspaceEndpointRegistry.shared
    @State var card: WorkspaceEndpoint
    @State private var error = ""
    @State private var confirmDelete = false
    init(card: WorkspaceEndpoint) { _card = State(initialValue: card) }
    var body: some View {
        Form {
            Section("Endpoint") {
                TextField("Card name", text: $card.name)
                Picker("Type", selection: $card.kind) {
                    ForEach(WorkspaceEndpointKind.allCases) { Text($0.title).tag($0) }
                }
                TextField("https://server.example/mcp", text: $card.address)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                if card.kind == .mcp {
                    Picker("Transport", selection: Binding(
                        get: { card.transport ?? .streamableHTTP },
                        set: { card.transport = $0 })) {
                        ForEach(WorkspaceMCPTransport.allCases) { Text($0.title).tag($0) }
                    }
                }
                Toggle("Allow unencrypted local HTTP", isOn: Binding(
                    get: { card.allowLocalHTTP ?? false }, set: { card.allowLocalHTTP = $0 }))
                if card.allowLocalHTTP == true {
                    Text("Only numeric private IPv4 or loopback addresses, without authentication. Requests and responses are unencrypted. Use a trusted network.").font(.caption).foregroundStyle(.orange)
                }
                if card.oauth == nil {
                    SecureField("Optional bearer token", text: $card.bearer)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Toggle("Allow authorized chats to discover this card", isOn: $card.chatEnabled)
                Text("Tokens stay in the device Keychain. Every network request from chat requires local review of the endpoint and exact arguments. HTTP server cards support GET; MCP cards support tool discovery and invocation.")
                    .font(.caption)
            }
            WorkspaceOAuthControls(card: $card)
            Button("Save endpoint card") {
                do { try registry.save(card); dismiss() } catch { self.error = error.localizedDescription }
            }
            if registry.cards.contains(where: { $0.id == card.id }) {
                Button("Delete card", role: .destructive) { confirmDelete = true }
            }
            if !error.isEmpty { Text(verbatim: error).foregroundStyle(.red) }
        }
        .navigationTitle("Endpoint card")
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .confirmationDialog("Delete this saved endpoint and its token?", isPresented: $confirmDelete) {
            Button("Delete endpoint", role: .destructive) {
                do { try registry.remove(card.id); dismiss() } catch { self.error = error.localizedDescription }
            }
        }
    }
}

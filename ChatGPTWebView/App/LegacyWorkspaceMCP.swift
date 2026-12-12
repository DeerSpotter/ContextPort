import Foundation

// 2024-11-05 transport: hold a GET event stream open, POST JSON-RPC to
// the server-announced same-origin endpoint, correlate replies on the stream.
enum LegacyWorkspaceMCP {
    static func run(url: URL, token: String, session: URLSession, operation: String,
                    tool: String?, text: String?, canProceed: @MainActor () -> Bool) async throws -> ([String: Any], Bool) {
        func makeRequest(_ destination: URL, method: String, body: Data? = nil) -> URLRequest {
            var req = URLRequest(url: destination, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            req.httpMethod = method
            req.httpBody = body
            req.setValue(method == "GET" ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
            if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            if !token.isEmpty { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
            return req
        }
        guard await canProceed() else { throw NativeFileError("Endpoint authorization changed.") }
        let (bytes, response) = try await session.bytes(for: makeRequest(url, method: "GET"))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.mimeType?.lowercased() == "text/event-stream" else {
            throw NativeFileError("Legacy MCP GET expected HTTP 200 event stream; status \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        var iterator = bytes.makeAsyncIterator()
        var consumed = 0
        func nextEvent() async throws -> (String, String) {
            var line = Data()
            var event = ""
            var fields: [String] = []
            while let byte = try await iterator.next() {
                try Task.checkCancellation()
                consumed += 1
                guard consumed <= WorkspaceEndpointClient.maxWire else { throw NativeFileError("Legacy MCP stream exceeds 128 KiB.") }
                if byte != 10 { line.append(byte); continue }
                let value = String(decoding: line, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                line.removeAll(keepingCapacity: true)
                if value.hasPrefix("event:") {
                    event = String(value.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                } else if value.hasPrefix("data:") {
                    let field = String(value.dropFirst(5))
                    fields.append(field.hasPrefix(" ") ? String(field.dropFirst()) : field)
                } else if value.isEmpty {
                    if !fields.isEmpty { return (event.isEmpty ? "message" : event, fields.joined(separator: "\n")) }
                    event = ""
                }
            }
            throw NativeFileError("Legacy MCP stream closed before the expected event; no automatic replay.")
        }
        func port(_ u: URL) -> Int { u.port ?? (u.scheme == "https" ? 443 : 80) }
        let destination: URL
        while true {
            let (event, value) = try await nextEvent()
            guard event == "endpoint" else { continue }
            guard value.utf8.count <= 4096,
                  let proposed = URL(string: value, relativeTo: url)?.absoluteURL,
                  let parts = URLComponents(url: proposed, resolvingAgainstBaseURL: false),
                  proposed.scheme == url.scheme, proposed.host?.lowercased() == url.host?.lowercased(),
                  port(proposed) == port(url), parts.user == nil, parts.password == nil, parts.fragment == nil else {
                throw NativeFileError("Legacy MCP server announced an invalid or cross-origin POST endpoint.")
            }
            destination = proposed
            break
        }
        func post(_ value: [String: Any]) async throws {
            guard await canProceed() else { throw NativeFileError("Endpoint authorization changed before POST.") }
            try Task.checkCancellation()
            let body = try JSONSerialization.data(withJSONObject: value)
            let (responseBytes, reply) = try await session.bytes(for: makeRequest(destination, method: "POST", body: body))
            guard let status = (reply as? HTTPURLResponse)?.statusCode, (200...299).contains(status) else {
                throw NativeFileError("Legacy MCP POST rejected, HTTP \((reply as? HTTPURLResponse)?.statusCode ?? 0); no automatic retry.")
            }
            var count = 0
            for try await _ in responseBytes {
                count += 1
                guard count <= 4096 else { throw NativeFileError("Unexpected legacy MCP POST response body.") }
            }
        }
        func rpc(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
            let id = UUID().uuidString
            try await post(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            while true {
                let (event, value) = try await nextEvent()
                guard event == "message",
                      let message = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
                      message["jsonrpc"] as? String == "2.0", message["id"] as? String == id,
                      message["method"] == nil else { continue }
                return message
            }
        }
        let initResult = try await rpc("initialize", [
            "protocolVersion": "2024-11-05", "capabilities": [String: Any](),
            "clientInfo": ["name": "ContextPort", "version": "1"]
        ])
        guard let result = initResult["result"] as? [String: Any],
              result["protocolVersion"] as? String == "2024-11-05" else {
            throw NativeFileError("Legacy MCP initialization failed; expected protocol 2024-11-05.")
        }
        try await post(["jsonrpc": "2.0", "method": "notifications/initialized"])
        let envelope: [String: Any]
        if operation == "endpoint_tools" {
            var params: [String: Any] = [:]
            if let text, !text.isEmpty { params["cursor"] = text }
            envelope = try await rpc("tools/list", params)
        } else {
            guard operation == "endpoint_call", let tool, !tool.isEmpty, tool.utf8.count <= 256 else {
                throw NativeFileError("Choose a discovered MCP tool name.")
            }
            envelope = try await rpc("tools/call", ["name": tool, "arguments": try WorkspaceEndpointClient.arguments(text)])
        }
        if let error = envelope["error"] as? [String: Any] { return (["error": error], false) }
        guard let value = envelope["result"] as? [String: Any] else { throw NativeFileError("Missing legacy MCP result.") }
        return (["result": value], value["isError"] as? Bool != true)
    }
}

import Foundation
import SwiftUI
import Security
import UIKit

struct CloudWatchSpec: Codable, Equatable {
    var kind = "github"
    var repository: String? = "DeerSpotter/ContextPort"
    var runID: String?
    var expectedSHA: String?
    var adapter: String?
    var intervalSeconds = 300
    var ttlSeconds = 86400
    func validate() throws {
        guard (300...86400).contains(intervalSeconds), (intervalSeconds...604800).contains(ttlSeconds) else {
            throw ExtensionFailure("Watch interval must be at least five minutes; lifetime at most seven days.")
        }
        if kind == "github" {
            guard let repository, repository.range(of: #"^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$"#, options: .regularExpression) != nil,
                  let runID, runID.range(of: #"^[1-9][0-9]{0,19}$"#, options: .regularExpression) != nil,
                  expectedSHA == nil || expectedSHA?.range(of: #"^[0-9a-fA-F]{40}$"#, options: .regularExpression) != nil else {
                throw ExtensionFailure("Supply repository, exact run ID and optional full commit SHA.")
            }
        } else if kind == "json" {
            guard let adapter, adapter.range(of: #"^[A-Za-z0-9_-]{1,80}$"#, options: .regularExpression) != nil else {
                throw ExtensionFailure("Supply an operator-configured adapter name.")
            }
        } else { throw ExtensionFailure("Unknown watch type.") }
    }
}

struct CloudWatchResponse: Codable, Equatable {
    struct Result: Codable, Equatable {
        struct Artifact: Codable, Equatable {
            let id: String
            let name: String
            let expired: Bool
            let sizeBytes: Int64
        }
        var status: String?
        var conclusion: String?
        var headSHA: String?
        var runID: String?
        var repository: String?
        var htmlURL: String?
        var artifactsURL: String?
        var artifacts: [Artifact]?
        var artifactError: String?
        var diagnosticsURL: String?
        var adapter: String?
        var checkError: String?
        var consecutiveFailures: Int?
    }
    let id: String
    let spec: CloudWatchSpec
    let state: String
    let result: Result
    let createdAt: Int
    let updatedAt: Int
    let expiresAt: Int
    let nextCheckAt: Int?
    let attempts: Int
    let failures: Int
    var terminal: Bool { ["completed","failed","cancelled","expired"].contains(state) }
}

struct CloudWatchRecord: Codable, Identifiable {
    let id: String
    let endpoint: String
    let conversation: String
    let spec: CloudWatchSpec
    let autoReport: Bool
    var remote: CloudWatchResponse?
    var issue: String?
    var registrationPending = true
    var title: String {
        spec.kind == "github" ? (spec.repository ?? "") + " · " + (spec.runID ?? "") : spec.adapter ?? "JSON adapter"
    }
}

private final class CloudWatchRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum CloudWatchCredential {
    static let service = "ContextPort.CloudWatch.v1"
    static func query(_ endpoint: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: endpoint]
    }
    static func save(_ token: String, endpoint: String) throws {
        guard (32...256).contains(token.utf8.count),
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ExtensionFailure("Use a dedicated 32–256 character printable Worker token.") }
        let values = query(endpoint)
        let attributes: [String: Any] = [kSecValueData as String: Data(token.utf8),
                                        kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(values as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(values.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ExtensionFailure("Keychain write failed (\(status)).") }
    }
    static func read(_ endpoint: String) throws -> String {
        var values = query(endpoint)
        values[kSecReturnData as String] = true
        values[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(values as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, let token = String(data: data, encoding: .utf8) else {
            throw ExtensionFailure("Worker token unavailable in Keychain (\(status)).")
        }
        return token
    }
}

@MainActor
final class CloudWatchCenter: ObservableObject {
    static let shared = CloudWatchCenter()
    @Published private(set) var records: [CloudWatchRecord] = []
    @Published private(set) var endpoint = UserDefaults.standard.string(forKey: "device.cloudWatchEndpoint") ?? ""
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    private var storeOK = false
    private var nextRefresh = Date.distantPast
    private init() { reload() }

    static func location() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true).appendingPathComponent("CloudWatches-v1.json")
    }
    private func reload() {
        do {
            let url = try Self.location()
            if FileManager.default.fileExists(atPath: url.path) {
                records = try JSONDecoder().decode([CloudWatchRecord].self, from: Data(contentsOf: url))
            }
            storeOK = true
        } catch { storeOK = false; status = "Watch store unreadable: " + error.localizedDescription }
    }
    private func replace(_ values: [CloudWatchRecord]) throws {
        guard storeOK else { throw ExtensionFailure("Watch store requires recovery; no data overwritten.") }
        try JSONEncoder().encode(values).write(to: Self.location(), options: [.atomic, .completeFileProtection])
        records = values
    }
    static func checkedEndpoint(_ input: String) throws -> String {
        guard let parts = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "https", let host = parts.host,
              host.range(of: #"^[A-Za-z][A-Za-z0-9.-]+\.[A-Za-z]{2,}$"#, options: .regularExpression) != nil,
              !host.lowercased().hasSuffix(".local"), !host.lowercased().hasSuffix(".internal"),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil, ["","/"].contains(parts.path) else {
            throw ExtensionFailure("Enter the trusted Worker HTTPS origin only, without path, query or credentials.")
        }
        return "https://" + host.lowercased()
    }
    func configure(origin: String, token: String) async throws {
        guard !busy else { throw ExtensionFailure("Watch operation busy.") }
        let target = try Self.checkedEndpoint(origin)
        busy = true
        defer { busy = false }
        // Check the explicitly entered endpoint and credential before saving.
        let data = try await fetch(target, path: "/v1/health", token: token)
        guard let health = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              health["apiVersion"] as? Int == 1 else { throw ExtensionFailure("Incompatible cloud-watch API.") }
        try CloudWatchCredential.save(token, endpoint: target)
        endpoint = target
        UserDefaults.standard.set(target, forKey: "device.cloudWatchEndpoint")
        nextRefresh = .distantPast
        status = "Cloud Worker connected."
    }
    private func fetch(_ origin: String, path: String, token: String, body: Data? = nil) async throws -> Data {
        guard try Self.checkedEndpoint(origin) == origin, let url = URL(string: origin + path),
              url.host == URL(string: origin)?.host, (32...256).contains(token.utf8.count),
              token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ExtensionFailure("Invalid Worker connection.") }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config, delegate: CloudWatchRedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body { request.httpBody = body; request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (bytes,response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == url else { throw ExtensionFailure("Invalid Worker response.") }
        guard (200..<300).contains(http.statusCode) else { throw ExtensionFailure("Worker HTTP \(http.statusCode).") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 131072 else { throw ExtensionFailure("Worker response exceeds 128 KiB.") }
            data.append(byte)
        }
        return data
    }
    private func checked(_ data: Data, record: CloudWatchRecord) throws -> CloudWatchResponse {
        let value = try JSONDecoder().decode(CloudWatchResponse.self, from: data)
        guard value.id == record.id, ["waiting","running","completed","failed","cancelled","expired"].contains(value.state),
              value.spec.kind == record.spec.kind, value.spec.intervalSeconds == record.spec.intervalSeconds,
              value.spec.ttlSeconds == record.spec.ttlSeconds else { throw ExtensionFailure("Worker response did not match the local watch.") }
        if record.spec.kind == "github" {
            guard value.spec.repository?.lowercased() == record.spec.repository?.lowercased(),
                  value.spec.runID == record.spec.runID,
                  value.spec.expectedSHA?.lowercased() == record.spec.expectedSHA?.lowercased() else {
                throw ExtensionFailure("Worker GitHub identity changed.")
            }
            if let sha = record.spec.expectedSHA, let returned = value.result.headSHA,
               sha.lowercased() != returned.lowercased() { throw ExtensionFailure("Worker result commit mismatch.") }
        } else if value.spec.adapter != record.spec.adapter { throw ExtensionFailure("Worker adapter identity changed.") }
        return value
    }
    private func update(_ record: CloudWatchRecord) throws {
        var next = records
        guard let index = next.firstIndex(where: { $0.id == record.id }) else { throw ExtensionFailure("Local watch no longer exists.") }
        next[index] = record
        try replace(next)
    }

    // Persist identity before POST. A timeout/retry uses the same UUID and
    // never creates a second cloud watch. No chat ID goes to the server.
    func create(_ spec: CloudWatchSpec, conversation: String, autoReport: Bool) async throws {
        guard !busy, !endpoint.isEmpty, storeOK, records.count < 128 else { throw ExtensionFailure("Worker not configured, store full, or busy.") }
        try spec.validate()
        if autoReport || !conversation.isEmpty {
            guard ChatHealth.enabled, AIFilePermissions.allows("cloud_watch_status"), !conversation.isEmpty,
                  UserDefaults.standard.string(forKey: ChatHealth.key) == conversation else {
                throw ExtensionFailure("Open the originating authorized chat before enabling automatic delivery.")
            }
        }
        let record = CloudWatchRecord(id: UUID().uuidString.lowercased(), endpoint: endpoint,
            conversation: conversation, spec: spec, autoReport: autoReport)
        try replace([record] + records)
        try await register(record.id)
    }
    func register(_ id: String) async throws {
        guard !busy, var record = records.first(where: { $0.id == id && $0.registrationPending }),
              record.endpoint == endpoint else { throw ExtensionFailure("No matching pending registration.") }
        busy = true
        defer { busy = false }
        do {
            struct Body: Encodable { let id: String; let spec: CloudWatchSpec }
            let body = try JSONEncoder().encode(Body(id: id, spec: record.spec))
            let data = try await fetch(record.endpoint, path: "/v1/watches", token: CloudWatchCredential.read(record.endpoint), body: body)
            record.remote = try checked(data, record: record)
            record.registrationPending = false
            record.issue = nil
            try update(record)
            status = "Cloud watch registered."
        } catch {
            record.issue = error.localizedDescription
            try update(record)
            throw error
        }
    }
    func refreshDue(force: Bool = false) async {
        guard !busy, storeOK, !endpoint.isEmpty, force || Date() >= nextRefresh else { return }
        nextRefresh = Date().addingTimeInterval(60)
        let now = Int(Date().timeIntervalSince1970)
        let pending = records.filter { $0.endpoint == endpoint && !$0.registrationPending && $0.remote?.terminal != true &&
            (force || ($0.remote?.nextCheckAt ?? 0) <= now) }
        guard !pending.isEmpty else { return }
        busy = true
        defer { busy = false }
        for var record in pending {
            guard !Task.isCancelled, record.endpoint == endpoint else { return }
            do {
                let data = try await fetch(record.endpoint, path: "/v1/watches/" + record.id, token: CloudWatchCredential.read(record.endpoint))
                record.remote = try checked(data, record: record)
                record.issue = nil
                try update(record)
            } catch {
                record.issue = error.localizedDescription
                do { try update(record) } catch { status = error.localizedDescription }
            }
        }
    }
    func cancel(_ id: String) async throws {
        guard !busy, var record = records.first(where: { $0.id == id && $0.endpoint == endpoint }),
              !record.registrationPending else { throw ExtensionFailure("No matching registered watch.") }
        busy = true
        defer { busy = false }
        let data = try await fetch(record.endpoint, path: "/v1/watches/" + id + "/cancel",
            token: CloudWatchCredential.read(record.endpoint), body: Data("{}".utf8))
        record.remote = try checked(data, record: record)
        record.issue = nil
        try update(record)
    }
    func statusData(conversation: String, id: String?) throws -> Data {
        guard storeOK, !conversation.isEmpty, ChatHealth.enabled, AIFilePermissions.allows("cloud_watch_status"),
              UserDefaults.standard.string(forKey: ChatHealth.key) == conversation else {
            throw ExtensionFailure("Cloud status requires the originating authorized chat.")
        }
        let matching = records.filter { $0.conversation == conversation && $0.endpoint == endpoint && (id == nil || $0.id == id) }
        if id != nil && matching.isEmpty { throw ExtensionFailure("No watch bound to this chat.") }
        struct Entry: Encodable {
            let id: String
            let spec: CloudWatchSpec
            let state: String
            let conclusion: String?
            let updatedAt: Int?
            let nextCheckAt: Int?
            let remote: CloudWatchResponse?
            let issue: String?
            let registrationPending: Bool
        }
        let list = matching.prefix(id == nil ? 12 : 1).map {
            Entry(id: $0.id, spec: $0.spec, state: $0.remote?.state ?? "registration_pending",
                  conclusion: $0.remote?.result.conclusion, updatedAt: $0.remote?.updatedAt,
                  nextCheckAt: $0.remote?.nextCheckAt, remote: id == nil ? nil : $0.remote,
                  issue: $0.issue, registrationPending: $0.registrationPending)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(list)
    }
    func report(_ record: CloudWatchRecord) throws -> String {
        guard let result = record.remote, result.terminal else { throw ExtensionFailure("Watch is not terminal.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(result)
        return "GF_COMPLETE\nid=cloud-" + record.id + "\nworkspace=contextport\ncapability=local.cloud_watch_status\nstate=" +
            (result.state == "completed" ? "succeeded" : "failed") + "\npolling_required=false\nresult_json:\n" +
            String(decoding: data, as: UTF8.self)
    }
    func permitsDelivery(_ record: CloudWatchRecord, conversation: String) -> Bool {
        ChatHealth.enabled && AIFilePermissions.allows("cloud_watch_status") &&
        UserDefaults.standard.string(forKey: ChatHealth.key) == conversation &&
        records.contains { $0.id == record.id && $0.endpoint == endpoint &&
            $0.conversation == conversation && $0.autoReport && $0.remote == record.remote && $0.remote?.terminal == true }
    }

    func eligible(conversation: String) -> [CloudWatchRecord] {
        guard storeOK, ChatHealth.enabled, AIFilePermissions.allows("cloud_watch_status") else { return [] }
        return records.filter { $0.endpoint == endpoint && $0.conversation == conversation && $0.autoReport && $0.remote?.terminal == true }
    }
}

@MainActor
struct CloudWatchView: View {
    @ObservedObject private var center = CloudWatchCenter.shared
    @AppStorage("device.healthThread") private var conversation = ""
    @State private var origin = ""
    @State private var token = ""
    @State private var kind = "github"
    @State private var repository = "DeerSpotter/ContextPort"
    @State private var runID = ""
    @State private var sha = ""
    @State private var adapter = ""
    @State private var minutes = 5
    @State private var hours = 24
    @State private var bind = false
    @State private var automatic = false
    @State private var confirm = false
    @State private var approvedConversation = ""
    @State private var message = ""
    var body: some View {
        Form {
            Section("Cloudflare Worker") {
                Text("Deploy the optional cloud-watch Worker first. It polls upstream services independently of this phone. A dedicated token stays in this device’s Keychain.")
                TextField("HTTPS Worker origin", text: $origin).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Dedicated Worker token", text: $token)
                Button("Verify and connect") {
                    Task {
                        do { try await center.configure(origin: origin, token: token); token = ""; message = center.status }
                        catch { message = error.localizedDescription }
                    }
                }.disabled(center.busy || token.isEmpty)
                if !center.endpoint.isEmpty { Text("Connected origin: " + center.endpoint).font(.caption) }
            }
            Section("Create a watch") {
                Picker("Service", selection: $kind) { Text("GitHub Actions").tag("github"); Text("Configured JSON adapter").tag("json") }
                if kind == "github" {
                    TextField("Owner/repository", text: $repository).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Exact workflow run ID", text: $runID).keyboardType(.numberPad)
                    TextField("Expected full SHA (optional)", text: $sha).textInputAutocapitalization(.never).autocorrectionDisabled()
                } else { TextField("Configured adapter name", text: $adapter).textInputAutocapitalization(.never).autocorrectionDisabled() }
                Stepper("Interval: \(minutes) min", value: $minutes, in: 5...120, step: 5)
                Stepper("Expires after \(hours) h", value: $hours, in: 1...168)
                Toggle("Bind result to current saved chat", isOn: $bind).disabled(conversation.isEmpty)
                Toggle("Automatically send terminal result to that chat", isOn: $automatic).disabled(!bind || conversation.isEmpty)
                Text("Review the repository/run or adapter before creating. Cloud checking does not start or cancel GitHub workflows. Auto delivery only occurs in the original active, idle, authorized chat. The Worker does not receive the conversation ID.").font(.caption)
                Button("Review and start monitoring") {
                    approvedConversation = bind ? conversation : ""
                    confirm = true
                }.disabled(center.busy || center.endpoint.isEmpty)
            }
            Section("Tracked cloud watches") {
                Button("Refresh cached cloud status") { Task { await center.refreshDue(force: true) } }.disabled(center.busy)
                ForEach(center.records) { record in
                    VStack(alignment: .leading, spacing: 7) {
                        Text(record.title).font(.headline)
                        Text(record.remote?.state ?? "Registration pending").font(.caption)
                        if let result = record.remote {
                            if let conclusion = result.result.conclusion, !conclusion.isEmpty { Text(conclusion) }
                            if let error = result.result.checkError { Text(verbatim: error).foregroundColor(.orange) }
                            if let link = result.result.htmlURL, let url = URL(string: link), url.scheme == "https", url.host == "github.com" { Link("Open workflow run", destination: url) }
                            if let artifacts = result.result.artifacts {
                                ForEach(artifacts, id: \.id) { artifact in Text(artifact.name + (artifact.expired ? " (expired)" : "")).font(.caption) }
                            }
                            if result.terminal {
                                Button("Copy reviewed terminal result") {
                                    do { UIPasteboard.general.string = try center.report(record); message = "Copied locally. Delivery not changed." }
                                    catch { message = error.localizedDescription }
                                }
                            }
                        }
                        if let issue = record.issue { Text(verbatim: issue).font(.caption).foregroundColor(.orange) }
                        if record.registrationPending {
                            Button("Retry same registration") { Task { do { try await center.register(record.id) } catch { message = error.localizedDescription } } }
                        } else if record.remote?.terminal != true {
                            Button("Stop monitoring", role: .destructive) { Task { do { try await center.cancel(record.id) } catch { message = error.localizedDescription } } }
                        }
                    }.buttonStyle(.borderless)
                }
            }
            if center.busy { ProgressView() }
            if !message.isEmpty { Text(verbatim: message).textSelection(.enabled) }
        }
        .navigationTitle("Cloud Watches")
        .onAppear { origin = center.endpoint }
        .confirmationDialog("Approve this read-only cloud watch?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Register watch") {
                let spec = CloudWatchSpec(kind: kind, repository: kind == "github" ? repository : nil,
                    runID: kind == "github" ? runID : nil, expectedSHA: kind == "github" && !sha.isEmpty ? sha : nil,
                    adapter: kind == "json" ? adapter : nil, intervalSeconds: minutes * 60, ttlSeconds: hours * 3600)
                let target = approvedConversation
                let deliver = bind && automatic
                guard target.isEmpty || target == conversation else {
                    message = "The originating conversation changed. Review the watch again."
                    return
                }
                Task {
                    do { try await center.create(spec, conversation: target, autoReport: deliver); message = center.status }
                    catch { message = error.localizedDescription }
                }
            }
        }
    }
}

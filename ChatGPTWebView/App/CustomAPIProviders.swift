import Foundation
import Security
import SwiftUI
import UIKit

enum CustomAPIFormat: String, CaseIterable, Codable, Hashable, Identifiable {
    case openAIChatCompletions
    case openAIResponses
    case anthropicMessages

    var id: String { rawValue }
    var title: String {
        switch self {
        case .openAIChatCompletions: return "OpenAI-compatible Chat Completions"
        case .openAIResponses: return "OpenAI Responses"
        case .anthropicMessages: return "Anthropic Messages"
        }
    }
    var presetURL: String {
        switch self {
        case .openAIChatCompletions: return "https://api.openai.com/v1/chat/completions"
        case .openAIResponses: return "https://api.openai.com/v1/responses"
        case .anthropicMessages: return "https://api.anthropic.com/v1/messages"
        }
    }
}

struct CustomAPIEndpoint: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var address: String
    var model: String
    var format: CustomAPIFormat
    var allowLocalHTTP: Bool

    func validatedURL(hasCredential: Bool) throws -> URL {
        guard UUID(uuidString: id) != nil,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 100,
              !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              model.utf8.count <= 200,
              address.utf8.count <= 2048,
              let parts = URLComponents(string: address),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let url = parts.url else {
            throw NativeFileError("Enter a provider name, model, and complete HTTPS API URL without credentials, query, or fragment.")
        }
        let scheme = parts.scheme?.lowercased()
        guard scheme == "https" ||
                (scheme == "http" && allowLocalHTTP && !hasCredential && WorkspaceEndpoint.localHost(host)) else {
            throw NativeFileError("Provider APIs require HTTPS. HTTP is allowed only for a private numeric IPv4 address, with explicit LAN opt-in and no API key.")
        }
        return url
    }
}

@MainActor
final class CustomAPIEndpointStore: ObservableObject {
    static let shared = CustomAPIEndpointStore()
    @Published private(set) var endpoints: [CustomAPIEndpoint] = []
    @Published private(set) var storageError = ""

    private let defaultsKey = "ContextPortCustomAPIEndpointsV1"
    private let keychainService = "com.deerspotter.ContextPort.customAPIKeys.v1"

    private init() { reload() }

    func reload() {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else {
            endpoints = []
            storageError = ""
            return
        }
        do {
            let value = try JSONDecoder().decode([CustomAPIEndpoint].self, from: data)
            guard value.count <= 100, Set(value.map(\.id)).count == value.count else {
                throw NativeFileError("Custom API provider registry is invalid.")
            }
            endpoints = value
            storageError = ""
        } catch {
            endpoints = []
            storageError = error.localizedDescription
        }
    }

    func endpoint(for profileID: String) -> CustomAPIEndpoint? {
        endpoints.first { $0.id == profileID }
    }

    func add(profileID: String, name: String) throws {
        guard UUID(uuidString: profileID) != nil, endpoints.count < 100 else {
            throw NativeFileError("Custom API provider capacity reached or profile ID is invalid.")
        }
        guard endpoint(for: profileID) == nil else { return }
        try persist(endpoints + [CustomAPIEndpoint(
            id: profileID, name: name, address: "", model: "",
            format: .openAIChatCompletions, allowLocalHTTP: false
        )])
    }

    func save(_ endpoint: CustomAPIEndpoint, apiKey: String) throws {
        guard storageError.isEmpty, UUID(uuidString: endpoint.id) != nil,
              endpoint.name.utf8.count <= 100, endpoint.address.utf8.count <= 2048,
              endpoint.model.utf8.count <= 200,
              apiKey.utf8.count <= 4096,
              apiKey.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }) else {
            throw NativeFileError("Provider configuration exceeds a field limit or the saved provider registry is unavailable.")
        }
        if !apiKey.isEmpty { try setKey(apiKey, profileID: endpoint.id) }
        else if !hasKey(profileID: endpoint.id), !(endpoint.allowLocalHTTP && WorkspaceEndpoint.localHost(URLComponents(string: endpoint.address)?.host ?? "")) {
            throw NativeFileError("Enter an API key, or configure an explicitly opted-in private LAN endpoint that does not use authentication.")
        }
        var next = endpoints
        if let index = next.firstIndex(where: { $0.id == endpoint.id }) { next[index] = endpoint }
        else {
            guard next.count < 100 else { throw NativeFileError("Custom API provider capacity reached.") }
            next.append(endpoint)
        }
        try persist(next)
    }

    func remove(profileID: String) throws {
        try persist(endpoints.filter { $0.id != profileID })
        try setKey("", profileID: profileID)
    }

    func hasKey(profileID: String) -> Bool {
        (try? key(profileID: profileID).isEmpty == false) ?? false
    }

    func isReady(profileID: String) -> Bool {
        guard let endpoint = endpoint(for: profileID), !endpoint.model.isEmpty else { return false }
        let hasCredential = hasKey(profileID: profileID)
        guard (try? endpoint.validatedURL(hasCredential: hasCredential)) != nil else { return false }
        return hasCredential || (endpoint.allowLocalHTTP &&
            WorkspaceEndpoint.localHost(URLComponents(string: endpoint.address)?.host ?? ""))
    }

    fileprivate func credential(for profileID: String) throws -> String {
        try key(profileID: profileID)
    }

    private func persist(_ value: [CustomAPIEndpoint]) throws {
        guard storageError.isEmpty, value.count <= 100,
              Set(value.map(\.id)).count == value.count else {
            throw NativeFileError("Custom API provider registry is unavailable or full.")
        }
        let data = try JSONEncoder().encode(value)
        guard data.count <= 262_144 else { throw NativeFileError("Custom API provider registry exceeds its storage limit.") }
        UserDefaults.standard.set(data, forKey: defaultsKey)
        endpoints = value
    }

    private func query(profileID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: profileID,
            kSecAttrSynchronizable as String: false
        ]
    }

    private func key(profileID: String) throws -> String {
        var request = query(profileID: profileID)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = value as? Data else {
            throw NativeFileError("Provider keychain read failed (status \(status)).")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func setKey(_ value: String, profileID: String) throws {
        let item = query(profileID: profileID)
        if value.isEmpty {
            let status = SecItemDelete(item as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw NativeFileError("Provider keychain removal failed (status \(status)).")
            }
            return
        }
        let fields: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let update = SecItemUpdate(item as CFDictionary, fields as CFDictionary)
        if update == errSecItemNotFound {
            var add = item
            fields.forEach { add[$0.key] = $0.value }
            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else {
                throw NativeFileError("Provider keychain save failed (status \(status)).")
            }
        } else if update != errSecSuccess {
            throw NativeFileError("Provider keychain save failed (status \(update)).")
        }
    }
}

struct CustomAPIMessage: Codable, Identifiable, Equatable {
    enum Role: String, Codable, Hashable { case user, assistant }
    var id: String
    var role: Role
    var content: String

    init(role: Role, content: String) {
        id = UUID().uuidString
        self.role = role
        self.content = content
    }
}

private enum CustomAPIChatHistory {
    static func location(_ profileID: String) throws -> URL {
        guard UUID(uuidString: profileID) != nil else { throw NativeFileError("Invalid API profile ID.") }
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true).appendingPathComponent("CustomAPIChats", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent(profileID + ".json")
    }

    static func load(_ profileID: String) -> [CustomAPIMessage] {
        guard let url = try? location(profileID),
              let data = try? Data(contentsOf: url),
              let messages = try? JSONDecoder().decode([CustomAPIMessage].self, from: data) else { return [] }
        return Array(messages.suffix(200))
    }

    static func save(_ messages: [CustomAPIMessage], profileID: String) {
        guard let url = try? location(profileID),
              let data = try? JSONEncoder().encode(Array(messages.suffix(200))),
              data.count <= 2_000_000 else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func delete(_ profileID: String) throws {
        let url = try location(profileID)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

@MainActor
enum CustomAPIClient {
    static func send(profileID: String, messages: [CustomAPIMessage]) async throws -> String {
        guard let endpoint = CustomAPIEndpointStore.shared.endpoint(for: profileID),
              !messages.isEmpty, messages.count <= 200 else {
            throw NativeFileError("Select a configured Custom API profile and include a conversation.")
        }
        let apiKey = try CustomAPIEndpointStore.shared.credential(for: profileID)
        let url = try endpoint.validatedURL(hasCredential: !apiKey.isEmpty)
        guard !apiKey.isEmpty || (endpoint.allowLocalHTTP && WorkspaceEndpoint.localHost(url.host ?? "")) else {
            throw NativeFileError("Save an API key before sending.")
        }

        let bodyObject: [String: Any]
        switch endpoint.format {
        case .openAIChatCompletions:
            bodyObject = [
                "model": endpoint.model,
                "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] }
            ]
        case .openAIResponses:
            bodyObject = [
                "model": endpoint.model,
                "input": messages.map { ["role": $0.role.rawValue, "content": $0.content] }
            ]
        case .anthropicMessages:
            bodyObject = [
                "model": endpoint.model,
                "max_tokens": 4096,
                "messages": messages.map { ["role": $0.role.rawValue, "content": $0.content] }
            ]
        }
        let body = try JSONSerialization.data(withJSONObject: bodyObject)
        guard body.count <= 1_000_000 else { throw NativeFileError("Conversation request exceeds 1 MiB.") }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch endpoint.format {
        case .anthropicMessages:
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if !apiKey.isEmpty { request.setValue(apiKey, forHTTPHeaderField: "x-api-key") }
        case .openAIChatCompletions, .openAIResponses:
            if !apiKey.isEmpty { request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization") }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: EndpointNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NativeFileError("Provider returned a non-HTTP response.")
        }
        var data = Data()
        for try await byte in stream {
            guard data.count < 1_048_576 else { throw NativeFileError("Provider response exceeded 1 MiB.") }
            data.append(byte)
        }
        guard (200...299).contains(http.statusCode) else {
            throw NativeFileError("Provider returned HTTP \(http.statusCode). The request was not automatically retried.")
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answer = extractText(object, format: endpoint.format),
              !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              answer.utf8.count <= 65_536 else {
            throw NativeFileError("Provider response contained no usable assistant text or exceeded 64 KiB.")
        }
        return answer
    }

    private static func extractText(_ object: [String: Any], format: CustomAPIFormat) -> String? {
        if format == .anthropicMessages,
           let blocks = object["content"] as? [[String: Any]] {
            return blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
        }
        if format == .openAIChatCompletions,
           let choices = object["choices"] as? [[String: Any]],
           let message = choices.first?["message"] as? [String: Any] {
            return contentText(message["content"])
        }
        if format == .openAIResponses {
            if let outputText = object["output_text"] as? String, !outputText.isEmpty { return outputText }
            let output = object["output"] as? [[String: Any]] ?? []
            return output.flatMap { item -> [String] in
                guard item["type"] as? String == "message" else { return [] }
                return (item["content"] as? [[String: Any]] ?? []).compactMap { block in
                    guard ["output_text", "text"].contains(block["type"] as? String ?? "") else { return nil }
                    return block["text"] as? String
                }
            }.joined()
        }
        return nil
    }

    private static func contentText(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let blocks = value as? [[String: Any]] {
            return blocks.compactMap { $0["text"] as? String }.joined()
        }
        return nil
    }
}

struct CustomAPIProviderSettingsView: View {
    @EnvironmentObject private var profiles: AIProfileManager
    @EnvironmentObject private var providers: AIProviderManager
    @ObservedObject private var store = CustomAPIEndpointStore.shared
    var onDone: (() -> Void)? = nil
    @State private var status = ""

    var body: some View {
        List {
            if !status.isEmpty {
                Section { Text(status).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            if !store.storageError.isEmpty {
                Section { Text(store.storageError).foregroundStyle(.red) }
            }
            Section {
                ForEach(store.endpoints) { endpoint in
                    NavigationLink {
                        CustomAPIEndpointEditor(profileID: endpoint.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(endpoint.name.isEmpty ? "Unnamed API provider" : endpoint.name)
                            Text(endpoint.format.title + " · " + endpoint.model)
                                .font(.caption).foregroundStyle(.secondary)
                            Text(store.isReady(profileID: endpoint.id) ? "Ready" : "Configuration incomplete")
                                .font(.caption)
                                .foregroundStyle(store.isReady(profileID: endpoint.id) ? .green : .orange)
                        }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { remove(endpoint.id) }
                    }
                }
                Button {
                    addEndpoint()
                } label: {
                    Label("Add API provider", systemImage: "plus")
                }
            } footer: {
                Text("Each provider profile has its own chat history and device-only Keychain API key. OpenAI-compatible endpoints cover OpenAI, xAI Grok, and other compatible gateways. Claude uses Anthropic Messages. Cursor Cloud Agents is a separate repository task API, not a text-generation endpoint.")
            }

            Section("Security") {
                Text("HTTPS is required by default. Private numeric IPv4 HTTP endpoints can be enabled explicitly only without an API key. Redirects are refused so credentials are never forwarded to another host.")
            }
        }
        .navigationTitle("Custom API Providers")
        .toolbar {
            if let onDone {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done", action: onDone)
                }
            }
        }
    }

    private func addEndpoint() {
        do {
            let profile = profiles.addLoginProfile(for: .customAPI)
            let name = "API Provider \(store.endpoints.count + 1)"
            do {
                try store.add(profileID: profile.id, name: name)
            } catch {
                profiles.removeSavedProfile(profile, for: .customAPI)
                throw error
            }
            profiles.updateDetectedDisplayName(name, for: profile.id, providerID: .customAPI)
            providers.setProviderEnabled(.customAPI, enabled: true)
            status = ""
        } catch { status = error.localizedDescription }
    }

    private func remove(_ profileID: String) {
        do {
            try store.remove(profileID: profileID)
            try CustomAPIChatHistory.delete(profileID)
            if let profile = profiles.profile(withID: profileID, for: .customAPI) {
                profiles.removeSavedProfile(profile, for: .customAPI)
            }
            status = ""
        } catch { status = error.localizedDescription }
    }
}

private struct CustomAPIEndpointEditor: View {
    @EnvironmentObject private var profiles: AIProfileManager
    @EnvironmentObject private var providers: AIProviderManager
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = CustomAPIEndpointStore.shared
    let profileID: String
    @State private var name = ""
    @State private var address = ""
    @State private var model = ""
    @State private var format: CustomAPIFormat = .openAIChatCompletions
    @State private var apiKey = ""
    @State private var allowLocalHTTP = false
    @State private var status = ""

    var body: some View {
        Form {
            Section("Provider") {
                TextField("Display name", text: $name)
                    .textInputAutocapitalization(.words).autocorrectionDisabled()
                Picker("API format", selection: $format) {
                    ForEach(CustomAPIFormat.allCases) { format in
                        Text(format.title).tag(format)
                    }
                }
                TextField("Model ID", text: $model)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Complete API endpoint URL", text: $address)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                Menu("Use endpoint preset") {
                    Button("OpenAI Responses") {
                        format = .openAIResponses
                        address = CustomAPIFormat.openAIResponses.presetURL
                    }
                    Button("OpenAI-compatible (OpenAI / Grok)") {
                        format = .openAIChatCompletions
                        address = CustomAPIFormat.openAIChatCompletions.presetURL
                    }
                    Button("Claude Messages API") {
                        format = .anthropicMessages
                        address = CustomAPIFormat.anthropicMessages.presetURL
                    }
                    Button("Grok Chat Completions") {
                        format = .openAIChatCompletions
                        address = "https://api.x.ai/v1/chat/completions"
                    }
                }
            }
            Section("Authentication") {
                SecureField("API key", text: $apiKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Text(store.hasKey(profileID: profileID) && apiKey.isEmpty
                     ? "A key is already saved in this device’s Keychain. Leave blank to keep it."
                     : "The key is stored in this device’s Keychain and is never put in provider settings or chat history.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Allow private LAN HTTP without a key", isOn: $allowLocalHTTP)
                if allowLocalHTTP {
                    Text("Only numeric private IPv4 addresses are accepted. The endpoint must have no API key.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !status.isEmpty {
                Section { Text(status).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            Section {
                Button("Save API provider") { save() }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .navigationTitle(name.isEmpty ? "API Provider" : name)
        .onAppear {
            guard let endpoint = store.endpoint(for: profileID) else { return }
            name = endpoint.name
            address = endpoint.address
            model = endpoint.model
            format = endpoint.format
            allowLocalHTTP = endpoint.allowLocalHTTP
        }
    }

    private func save() {
        do {
            let endpoint = CustomAPIEndpoint(
                id: profileID, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                address: address.trimmingCharacters(in: .whitespacesAndNewlines),
                model: model.trimmingCharacters(in: .whitespacesAndNewlines),
                format: format, allowLocalHTTP: allowLocalHTTP
            )
            let credentialExists = store.hasKey(profileID: profileID) || !apiKey.isEmpty
            _ = try endpoint.validatedURL(hasCredential: credentialExists)
            try store.save(endpoint, apiKey: apiKey)
            profiles.updateDetectedDisplayName(endpoint.name, for: profileID, providerID: .customAPI)
            providers.setProviderEnabled(.customAPI, enabled: true)
            apiKey = ""
            status = "Provider saved. The API key remains in Keychain."
            dismiss()
        } catch { status = error.localizedDescription }
    }
}

struct CustomAPIChatView: View {
    @EnvironmentObject private var profiles: AIProfileManager
    @ObservedObject private var endpoints = CustomAPIEndpointStore.shared
    let profileID: String
    @Binding var devicePanel: Bool
    let onOpenWorkspace: () -> Void
    @State private var messages: [CustomAPIMessage] = []
    @State private var draft = ""
    @State private var errorText = ""
    @State private var sending = false

    private var endpoint: CustomAPIEndpoint? { endpoints.endpoint(for: profileID) }
    private var ready: Bool { endpoints.isReady(profileID: profileID) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let endpoint {
                    if messages.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "point.3.connected.trianglepath.dotted")
                                .font(.system(size: 34)).foregroundStyle(.secondary)
                            Text(endpoint.name).font(.headline)
                            Text(endpoint.format.title + " · " + endpoint.model)
                                .font(.caption).foregroundStyle(.secondary)
                            if !ready { Text("Finish this provider’s endpoint and API key in settings.").font(.footnote) }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(spacing: 12) {
                                    ForEach(messages) { message in
                                        HStack {
                                            if message.role == .assistant { bubble(message); Spacer(minLength: 34) }
                                            else { Spacer(minLength: 34); bubble(message) }
                                        }
                                        .id(message.id)
                                    }
                                    if sending {
                                        HStack { ProgressView(); Text("Waiting for provider…").font(.caption).foregroundStyle(.secondary); Spacer() }
                                            .padding(.horizontal)
                                    }
                                }
                                .padding()
                            }
                            .onChange(of: messages.count) { _ in
                                if let last = messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                            }
                        }
                    }
                    if !errorText.isEmpty {
                        Text(errorText).font(.footnote).foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
                    }
                    HStack(alignment: .bottom, spacing: 10) {
                        TextField("Message \(endpoint.name)", text: $draft, axis: .vertical)
                            .lineLimit(1...5).textFieldStyle(.roundedBorder)
                            .disabled(!ready || sending)
                        Button { send() } label: {
                            Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                        }
                        .disabled(!ready || sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("Send to API provider")
                    }
                    .padding()
                } else {
                    ContentUnavailableViewCompat()
                }
            }
            .navigationTitle(endpoint?.name ?? "Custom API")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarLeading) {
                    Button("Workspace", action: onOpenWorkspace)
                    Button("Connect") { devicePanel = true }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    NavigationLink {
                        CustomAPIProviderSettingsView()
                    } label: { Image(systemName: "gearshape") }
                    Button("New chat") {
                        messages = []
                        errorText = ""
                        CustomAPIChatHistory.save(messages, profileID: profileID)
                    }
                    .disabled(messages.isEmpty || sending)
                }
            }
            .task(id: profileID) {
                messages = CustomAPIChatHistory.load(profileID)
                errorText = ""
            }
            .overlay {
                if devicePanel {
                    NavigationStack {
                        ComponentWorkspaceView()
                            .toolbar {
                                ToolbarItem(placement: .navigationBarTrailing) {
                                    Button("Done") { devicePanel = false }
                                        .accessibilityIdentifier("contextPortConnectDone")
                                }
                            }
                    }
                    .background(Color(uiColor: .systemBackground))
                }
            }
        }
    }

    private func bubble(_ message: CustomAPIMessage) -> some View {
        Text(message.content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(message.role == .assistant ? Color(uiColor: .secondarySystemBackground) : Color.accentColor.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 14))
            .textSelection(.enabled)
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, ready, !sending else { return }
        draft = ""
        errorText = ""
        let userMessage = CustomAPIMessage(role: .user, content: text)
        messages.append(userMessage)
        CustomAPIChatHistory.save(messages, profileID: profileID)
        let submitted = messages
        sending = true
        Task {
            defer { sending = false }
            do {
                let answer = try await CustomAPIClient.send(profileID: profileID, messages: submitted)
                messages.append(CustomAPIMessage(role: .assistant, content: answer))
                CustomAPIChatHistory.save(messages, profileID: profileID)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

private struct ContentUnavailableViewCompat: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "key.horizontal.fill").font(.system(size: 32)).foregroundStyle(.secondary)
            Text("No API provider configured").font(.headline)
            Text("Open Settings → Custom API Providers to add an endpoint and save its key.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

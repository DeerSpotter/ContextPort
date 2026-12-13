import Foundation
import Security
import SwiftUI

struct GitHubDevicePrompt: Equatable {
    let deviceCode: String
    let userCode: String
    let verificationURL: URL
    let intervalSeconds: Int
    let expiresAt: Date
}

fileprivate struct GitHubStoredCredential: Codable {
    let clientID: String
    let login: String
    let accessToken: String
    let refreshToken: String?
    let accessTokenExpiresAt: Date?
    let refreshTokenExpiresAt: Date?
}

private enum GitHubAppDeviceFlow {
    private static let repositoryID = "1283145409"
    private static let deviceCodeURL = URL(string: "https://github.com/login/device/code")!
    private static let accessTokenURL = URL(string: "https://github.com/login/oauth/access_token")!
    private static let userURL = URL(string: "https://api.github.com/user")!

    static func start(clientID: String) async throws -> GitHubDevicePrompt {
        try validate(clientID: clientID)
        let response = try await postTokenEndpoint(deviceCodeURL, values: [
            "client_id": clientID,
            "scope": "offline_access"
        ])
        guard let deviceCode = response["device_code"] as? String,
              deviceCode.utf8.count == 40,
              let userCode = response["user_code"] as? String,
              (7...16).contains(userCode.utf8.count),
              let uriText = response["verification_uri"] as? String,
              let uri = URL(string: uriText),
              uri.scheme == "https", uri.host == "github.com",
              uri.path == "/login/device", uri.query == nil, uri.fragment == nil,
              let lifetime = response["expires_in"] as? Int,
              (60...1800).contains(lifetime) else {
            throw NativeFileError("GitHub returned an invalid device authorization response.")
        }
        let interval = min(max(response["interval"] as? Int ?? 5, 5), 60)
        return GitHubDevicePrompt(
            deviceCode: deviceCode,
            userCode: userCode,
            verificationURL: uri,
            intervalSeconds: interval,
            expiresAt: Date().addingTimeInterval(TimeInterval(lifetime))
        )
    }

    static func complete(clientID: String, prompt: GitHubDevicePrompt) async throws -> GitHubStoredCredential {
        try validate(clientID: clientID)
        var interval = prompt.intervalSeconds
        while Date() < prompt.expiresAt {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
            try Task.checkCancellation()
            guard Date() < prompt.expiresAt else { break }
            let response = try await postTokenEndpoint(accessTokenURL, values: [
                "client_id": clientID,
                "device_code": prompt.deviceCode,
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                "repository_id": repositoryID
            ])
            if let error = response["error"] as? String {
                switch error {
                case "authorization_pending":
                    continue
                case "slow_down":
                    interval = min(interval + 5, 90)
                    continue
                case "access_denied":
                    throw NativeFileError("GitHub sign-in was denied.")
                case "expired_token":
                    throw NativeFileError("GitHub sign-in code expired. Start sign-in again.")
                case "device_flow_disabled":
                    throw NativeFileError("Enable Device Flow in your GitHub App settings.")
                default:
                    throw NativeFileError("GitHub sign-in failed: " + error)
                }
            }
            return try await makeCredential(response, clientID: clientID)
        }
        throw NativeFileError("GitHub sign-in code expired. Start sign-in again.")
    }

    static func refresh(_ previous: GitHubStoredCredential) async throws -> GitHubStoredCredential {
        guard let refresh = previous.refreshToken, !refresh.isEmpty,
              previous.refreshTokenExpiresAt.map({ $0 > Date() }) ?? true else {
            throw NativeFileError("GitHub sign-in expired. Sign in again.")
        }
        let response = try await postTokenEndpoint(accessTokenURL, values: [
            "client_id": previous.clientID,
            "grant_type": "refresh_token",
            "refresh_token": refresh
        ])
        if response["error"] != nil {
            throw NativeFileError("GitHub token refresh failed. Sign in again.")
        }
        return try await makeCredential(response, clientID: previous.clientID, preserving: previous)
    }

    private static func makeCredential(
        _ response: [String: Any],
        clientID: String,
        preserving previous: GitHubStoredCredential? = nil
    ) async throws -> GitHubStoredCredential {
        guard let accessToken = response["access_token"] as? String,
              !accessToken.isEmpty, accessToken.utf8.count <= 8192,
              accessToken.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }),
              (response["token_type"] as? String)?.lowercased() == "bearer" else {
            throw NativeFileError("GitHub did not return a valid bearer access token.")
        }
        let login = try await authenticatedLogin(accessToken)
        let now = Date()
        let accessExpiry = expiry(response["expires_in"], from: now)
        let refreshExpiry = expiry(response["refresh_token_expires_in"], from: now) ?? previous?.refreshTokenExpiresAt
        let returnedRefresh = response["refresh_token"] as? String
        let refresh = returnedRefresh?.isEmpty == false ? returnedRefresh : previous?.refreshToken
        guard (refresh?.utf8.count ?? 0) <= 8192,
              refresh?.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }) ?? true else {
            throw NativeFileError("GitHub refresh token exceeds its storage limit.")
        }
        return GitHubStoredCredential(
            clientID: clientID,
            login: login,
            accessToken: accessToken,
            refreshToken: refresh,
            accessTokenExpiresAt: accessExpiry,
            refreshTokenExpiresAt: refreshExpiry
        )
    }

    private static func expiry(_ value: Any?, from date: Date) -> Date? {
        guard let seconds = value as? Int, (1...31_536_000).contains(seconds) else { return nil }
        return date.addingTimeInterval(TimeInterval(seconds))
    }

    private static func authenticatedLogin(_ token: String) async throws -> String {
        var request = URLRequest(url: userURL, timeoutInterval: 20)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        let (data, response) = try await perform(request, limit: 64 * 1024)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let login = object["login"] as? String,
              !login.isEmpty, login.utf8.count <= 128 else {
            throw NativeFileError("GitHub sign-in succeeded, but account verification failed.")
        }
        return login
    }

    private static func postTokenEndpoint(_ endpoint: URL, values: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = form(values)
        let (data, response) = try await perform(request, limit: 64 * 1024)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeFileError("GitHub OAuth request failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        return object
    }

    private static func perform(_ request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: EndpointNoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard data.count <= limit else { throw NativeFileError("GitHub response exceeds its size limit.") }
        return (data, response)
    }

    private static func validate(clientID: String) throws {
        guard !clientID.isEmpty, clientID.utf8.count <= 256,
              clientID.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }) else {
            throw NativeFileError("Enter the public Client ID from your GitHub App.")
        }
    }

    private static func form(_ values: [String: String]) -> Data {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let body = values.sorted { $0.key < $1.key }.map {
            ($0.key.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") + "=" +
            ($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&")
        return Data(body.utf8)
    }
}

@MainActor
final class GitHubAuthStore: ObservableObject {
    static let shared = GitHubAuthStore()

    @Published private(set) var accountLogin = ""
    @Published private(set) var accessTokenExpiresAt: Date?
    @Published private(set) var storageFailure = ""

    private var credential: GitHubStoredCredential?
    private let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.deerspotter.ContextPort.github-user-auth.v1",
        kSecAttrAccount as String: "github-app-user-token",
        kSecAttrSynchronizable as String: false
    ]

    private init() { reload() }

    var hasCredential: Bool { credential != nil }

    func isConnected(using clientID: String) -> Bool {
        credential?.clientID == clientID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    fileprivate func save(_ value: GitHubStoredCredential) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 32768 else { throw NativeFileError("GitHub credential record exceeds its storage limit.") }
        var status = SecItemUpdate(key as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var entry = key
            entry[kSecValueData as String] = data
            entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(entry as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw NativeFileError("GitHub credential Keychain save failed (status \(status)).")
        }
        storageFailure = ""
        reload()
    }

    func signOut() throws {
        let status = SecItemDelete(key as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NativeFileError("GitHub credential Keychain removal failed (status \(status)).")
        }
        credential = nil
        accountLogin = ""
        accessTokenExpiresAt = nil
        storageFailure = ""
    }

    func accessToken(clientID: String) async throws -> String {
        let expectedID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var saved = credential, !expectedID.isEmpty, saved.clientID == expectedID else {
            throw NativeFileError("Sign in with the configured GitHub App before using Actions.")
        }
        if let expiry = saved.accessTokenExpiresAt, expiry <= Date().addingTimeInterval(60) {
            saved = try await GitHubAppDeviceFlow.refresh(saved)
            try save(saved)
        }
        return saved.accessToken
    }

    private func reload() {
        var query = key
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound {
            credential = nil
            accountLogin = ""
            accessTokenExpiresAt = nil
            storageFailure = ""
            return
        }
        guard status == errSecSuccess, let data = value as? Data, data.count <= 32768,
              let decoded = try? JSONDecoder().decode(GitHubStoredCredential.self, from: data) else {
            credential = nil
            accountLogin = ""
            accessTokenExpiresAt = nil
            storageFailure = "GitHub Keychain credential could not be read (status \(status))."
            return
        }
        credential = decoded
        accountLogin = decoded.login
        accessTokenExpiresAt = decoded.accessTokenExpiresAt
        storageFailure = ""
    }
}

@MainActor
struct GitHubAccountSection: View {
    @AppStorage("ContextPortGitHubAppClientID") private var clientID = ""
    @ObservedObject private var auth = GitHubAuthStore.shared
    @State private var prompt: GitHubDevicePrompt?
    @State private var authorizing = false
    @State private var status = ""
    @State private var authorizationTask: Task<Void, Never>?

    var body: some View {
        Section("GitHub account") {
            TextField("GitHub App Client ID", text: $clientID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if auth.isConnected(using: clientID) {
                Label("Signed in as @" + auth.accountLogin, systemImage: "checkmark.circle.fill")
                if let expiry = auth.accessTokenExpiresAt {
                    Text("Access token expires " + expiry.formatted()).font(.caption)
                }
                Button("Sign out of GitHub", role: .destructive) { signOut() }
            } else if auth.hasCredential {
                Text("A token is saved for a different Client ID. Sign out and connect the configured GitHub App.")
                    .font(.caption)
                Button("Clear saved GitHub sign-in", role: .destructive) { signOut() }
            }
            if let prompt {
                Text("Enter this code on GitHub:").font(.caption)
                Text(prompt.userCode).font(.largeTitle.monospaced()).textSelection(.enabled)
                Link("Open GitHub to enter the code", destination: prompt.verificationURL)
                Text("The code expires " + prompt.expiresAt.formatted(date: .omitted, time: .shortened) + ". Return here after approving.").font(.caption)
                Button("Cancel sign-in", role: .cancel) { cancelSignIn() }
            } else {
                Button(authorizing ? "Waiting for GitHub approval…" : "Sign in with GitHub") {
                    beginSignIn()
                }
                .disabled(authorizing || clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if authorizing { ProgressView() }
            if !auth.storageFailure.isEmpty {
                Text(auth.storageFailure).font(.caption).foregroundStyle(.red)
            }
            if !status.isEmpty {
                Text(status).font(.caption).textSelection(.enabled)
            }
            Text("Create a GitHub App, enable Device Flow, grant Actions read and write, and install it on DeerSpotter/ContextPort. Sign-in is limited to that repository; tokens stay in this iPhone's Keychain.")
                .font(.caption)
            Link("Register a GitHub App", destination: URL(string: "https://github.com/settings/apps/new")!)
        }
        .onDisappear { cancelSignIn() }
    }

    private func beginSignIn() {
        guard !authorizing else { return }
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        authorizing = true
        status = ""
        authorizationTask = Task { @MainActor in
            defer {
                authorizing = false
                authorizationTask = nil
            }
            do {
                let newPrompt = try await GitHubAppDeviceFlow.start(clientID: id)
                prompt = newPrompt
                status = "Waiting for approval on GitHub."
                let saved = try await GitHubAppDeviceFlow.complete(clientID: id, prompt: newPrompt)
                try auth.save(saved)
                prompt = nil
                status = "Signed in as @" + saved.login + "."
            } catch is CancellationError {
                prompt = nil
                status = "GitHub sign-in cancelled."
            } catch {
                prompt = nil
                status = error.localizedDescription
            }
        }
    }

    private func cancelSignIn() {
        authorizationTask?.cancel()
        authorizationTask = nil
        prompt = nil
        authorizing = false
    }

    private func signOut() {
        do {
            try auth.signOut()
            status = "GitHub sign-in cleared from this iPhone."
        } catch {
            status = error.localizedDescription
        }
    }
}

enum GitHubActionsClient {
    private static let repository = "DeerSpotter/ContextPort"
    private static let workflow = "build-source-ios16-ipa.yml"
    private static let artifactPrefix = "ContextPort-Release-"
    private static let maxAPIBody = 4 * 1024 * 1024
    private static let maxArtifactBytes: Int64 = 512 * 1024 * 1024

    static func dispatchBuild(ref: String, token: String) async throws {
        guard validBranch(ref) else { throw NativeFileError("Enter a valid Git branch name.") }
        let endpoint = URL(string: "https://api.github.com/repos/\(repository)/actions/workflows/\(workflow)/dispatches")!
        var request = apiRequest(url: endpoint, token: token)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["ref": ref])
        let (data, response) = try await perform(request, limit: 64 * 1024)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw NativeFileError("GitHub HTTP \(http.statusCode): " + message(data, fallback: HTTPURLResponse.localizedString(forStatusCode: http.statusCode)))
        }
    }

    static func downloadLatestBuildArchive(ref: String, token: String) async throws -> URL {
        guard validBranch(ref) else { throw NativeFileError("Enter a valid Git branch name.") }
        var runComponents = URLComponents(string: "https://api.github.com/repos/\(repository)/actions/workflows/\(workflow)/runs")!
        runComponents.queryItems = [
            URLQueryItem(name: "branch", value: ref),
            URLQueryItem(name: "per_page", value: "20")
        ]
        guard let runsURL = runComponents.url else { throw NativeFileError("Could not create the GitHub Actions runs URL.") }
        var runsRequest = apiRequest(url: runsURL, token: token)
        runsRequest.httpMethod = "GET"
        let (runsData, runsResponse) = try await perform(runsRequest, limit: maxAPIBody)
        guard let runsHTTP = runsResponse as? HTTPURLResponse, runsHTTP.statusCode == 200 else {
            throw NativeFileError("GitHub run lookup failed: " + message(runsData, fallback: "HTTP \((runsResponse as? HTTPURLResponse)?.statusCode ?? 0)"))
        }
        let runs = try JSONDecoder().decode(GitHubWorkflowRuns.self, from: runsData).workflowRuns
        guard let run = runs.filter({
            $0.headBranch == ref && $0.status == "completed" && $0.conclusion == "success"
        }).max(by: { $0.id < $1.id }) else {
            throw NativeFileError("No successful ContextPort build is available for branch " + ref + ".")
        }

        let artifactsURL = URL(string: "https://api.github.com/repos/\(repository)/actions/runs/\(run.id)/artifacts?per_page=100")!
        var artifactsRequest = apiRequest(url: artifactsURL, token: token)
        artifactsRequest.httpMethod = "GET"
        let (artifactsData, artifactsResponse) = try await perform(artifactsRequest, limit: maxAPIBody)
        guard let artifactsHTTP = artifactsResponse as? HTTPURLResponse, artifactsHTTP.statusCode == 200 else {
            throw NativeFileError("GitHub artifact lookup failed: " + message(artifactsData, fallback: "HTTP \((artifactsResponse as? HTTPURLResponse)?.statusCode ?? 0)"))
        }
        let artifacts = try JSONDecoder().decode(GitHubWorkflowArtifacts.self, from: artifactsData).artifacts
        guard let artifact = artifacts.first(where: {
            $0.name.hasPrefix(artifactPrefix) && !$0.expired && $0.sizeInBytes > 0
        }), artifact.sizeInBytes <= maxArtifactBytes else {
            throw NativeFileError("The latest successful run has no available ContextPort ZIP artifact.")
        }

        let archiveURL = URL(string: "https://api.github.com/repos/\(repository)/actions/artifacts/\(artifact.id)/zip")!
        var archiveRequest = apiRequest(url: archiveURL, token: token)
        archiveRequest.httpMethod = "GET"
        let (_, archiveResponse) = try await perform(archiveRequest, limit: 64 * 1024)
        guard let archiveHTTP = archiveResponse as? HTTPURLResponse,
              archiveHTTP.statusCode == 302,
              let location = archiveHTTP.value(forHTTPHeaderField: "Location"),
              let signedURL = URL(string: location),
              allowedArtifactURL(signedURL) else {
            throw NativeFileError("GitHub did not return a valid private artifact download URL (HTTP \((archiveResponse as? HTTPURLResponse)?.statusCode ?? 0)).")
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 900
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: EndpointNoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var blobRequest = URLRequest(url: signedURL, timeoutInterval: 120)
        blobRequest.httpMethod = "GET"
        let (temporaryURL, blobResponse) = try await session.download(for: blobRequest)
        guard let blobHTTP = blobResponse as? HTTPURLResponse, blobHTTP.statusCode == 200 else {
            throw NativeFileError("Artifact download failed (HTTP \((blobResponse as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: temporaryURL.path)
        let fileSize = attributes[.size] as? NSNumber
        guard let fileSize, fileSize.int64Value > 0, fileSize.int64Value <= maxArtifactBytes else {
            throw NativeFileError("Downloaded artifact is empty or exceeds the 512 MiB limit.")
        }
        let safeName = "ContextPort-Build-\(run.id).zip"
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(safeName)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporaryURL, to: destination)
        return destination
    }

    private static func apiRequest(url: URL, token: String) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }

    private static func perform(_ request: URLRequest, limit: Int) async throws -> (Data, URLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = request.timeoutInterval
        configuration.timeoutIntervalForResource = 120
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: EndpointNoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard data.count <= limit else { throw NativeFileError("GitHub API response exceeds its size limit.") }
        return (data, response)
    }

    private static func allowedArtifactURL(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), url.fragment == nil else { return false }
        return ["blob.core.windows.net", "amazonaws.com", "githubusercontent.com"].contains {
            host == $0 || host.hasSuffix("." + $0)
        }
    }

    private static func validBranch(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255 &&
        !value.contains("..") && !value.contains(" ") && !value.contains("~") &&
        !value.contains("^") && !value.contains(":") && !value.contains("?") &&
        !value.contains("*") && !value.contains("[") && !value.contains("\\") &&
        !value.hasPrefix("/") && !value.hasSuffix("/") && !value.hasSuffix(".")
    }

    private static func message(_ data: Data, fallback: String) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = object["message"] as? String, !message.isEmpty {
            return message
        }
        return fallback
    }
}

private struct GitHubWorkflowRuns: Decodable {
    let workflowRuns: [GitHubWorkflowRun]
    enum CodingKeys: String, CodingKey { case workflowRuns = "workflow_runs" }
}

private struct GitHubWorkflowRun: Decodable {
    let id: Int64
    let headBranch: String
    let status: String
    let conclusion: String?
    enum CodingKeys: String, CodingKey {
        case id, status, conclusion
        case headBranch = "head_branch"
    }
}

private struct GitHubWorkflowArtifacts: Decodable {
    let artifacts: [GitHubWorkflowArtifact]
}

private struct GitHubWorkflowArtifact: Decodable {
    let id: Int64
    let name: String
    let sizeInBytes: Int64
    let expired: Bool
    enum CodingKeys: String, CodingKey {
        case id, name, expired
        case sizeInBytes = "size_in_bytes"
    }
}

import Foundation
import SwiftUI
import UIKit
import AuthenticationServices
import CryptoKit
import Security

struct WorkspaceOAuthConfiguration: Codable, Equatable {
    var authorizationURL = ""
    var tokenURL = ""
    var clientID = ""
    var scope = ""
    var sendResource = true
    static let scheme = Bundle.main.bundleIdentifier == "com.deerspotter.ChatGPTWebView.rootless"
        ? "com.deerspotter.contextport.rootless.oauth" : "com.deerspotter.contextport.oauth"
    static let callback = scheme + ":/callback"

    static func secureURL(_ value: String) throws -> URL {
        guard value.utf8.count <= 2048, let parts = URLComponents(string: value),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.query == nil,
              let url = parts.url else { throw NativeFileError("OAuth endpoints must be exact HTTPS URLs without credentials, query or fragment.") }
        return url
    }
    func validate() throws {
        _ = try Self.secureURL(authorizationURL)
        _ = try Self.secureURL(tokenURL)
        guard !clientID.isEmpty, clientID.utf8.count <= 512, scope.utf8.count <= 1024,
              !clientID.utf8.contains(0), !scope.utf8.contains(0) else {
            throw NativeFileError("Enter the registered public OAuth client ID and optional scope.")
        }
    }
}

struct WorkspaceOAuthToken: Codable, Equatable {
    let configuration: WorkspaceOAuthConfiguration
    let resource: String
    let accessToken: String
    let refreshToken: String?
    let expiresAt: Date?
}

@MainActor
private final class WorkspaceOAuthBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var pending: CheckedContinuation<URL, Error>?

    private func resolve(_ result: Result<URL, Error>) {
        guard let continuation = pending else { return }
        pending = nil
        session = nil
        continuation.resume(with: result)
    }
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
    }
    func authorize(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            pending = continuation
            let auth = ASWebAuthenticationSession(url: url, callbackURLScheme: WorkspaceOAuthConfiguration.scheme) { [weak self] callback, error in
                Task { @MainActor in
                    if let callback { self?.resolve(.success(callback)) }
                    else { self?.resolve(.failure(error ?? NativeFileError("OAuth login cancelled."))) }
                }
            }
            auth.presentationContextProvider = self
            auth.prefersEphemeralWebBrowserSession = true
            session = auth
            if !auth.start() {
                resolve(.failure(NativeFileError("Could not start the OAuth browser session.")))
            }
        }
    }
    func finish() { session = nil }
}

enum WorkspaceOAuthClient {
    static func base64url(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func random() throws -> String {
        var bytes = Data(count: 32)
        let status = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard status == errSecSuccess else { throw NativeFileError("OAuth random generation failed.") }
        return base64url(bytes)
    }
    static func form(_ values: [String: String]) -> Data {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return Data(values.sorted { $0.key < $1.key }.map {
            ($0.key.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") + "=" +
            ($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&").utf8)
    }
    static func exchange(_ config: WorkspaceOAuthConfiguration, resource: String,
                         parameters: [String: String], previousRefresh: String? = nil) async throws -> WorkspaceOAuthToken {
        try config.validate()
        var values = parameters
        values["client_id"] = config.clientID
        if config.sendResource { values["resource"] = resource }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: EndpointNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: try WorkspaceOAuthConfiguration.secureURL(config.tokenURL))
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = form(values)
        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw NativeFileError("OAuth token exchange failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)). Check the registered public client and scopes.")
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 65536 else { throw NativeFileError("OAuth token response exceeds 64 KiB.") }
            data.append(byte)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String, !access.isEmpty, access.utf8.count <= 8192,
              access.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }),
              (json["token_type"] as? String)?.lowercased() == "bearer" else {
            throw NativeFileError("OAuth server did not return a valid bearer access token.")
        }
        let refresh = (json["refresh_token"] as? String) ?? previousRefresh
        guard (refresh?.utf8.count ?? 0) <= 8192 else { throw NativeFileError("OAuth refresh token exceeds storage limit.") }
        let expires = json["expires_in"] as? Double
        let expiry = expires.flatMap { $0.isFinite && $0 >= 0 && $0 <= 31536000 ? Date().addingTimeInterval($0) : nil }
        return WorkspaceOAuthToken(configuration: config, resource: resource, accessToken: access,
                                   refreshToken: refresh, expiresAt: expiry)
    }

    @MainActor
    static func login(_ card: WorkspaceEndpoint) async throws -> WorkspaceOAuthToken {
        let resource = try card.validatedURL()
        guard resource.scheme == "https", let config = card.oauth else {
            throw NativeFileError("OAuth is available only for HTTPS cards.")
        }
        let state = try random()
        let verifier = try random()
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        let authorization = try WorkspaceOAuthConfiguration.secureURL(config.authorizationURL)
        guard var components = URLComponents(url: authorization, resolvingAgainstBaseURL: false) else {
            throw NativeFileError("Invalid OAuth authorization URL.")
        }
        var items = ["response_type": "code", "client_id": config.clientID,
                     "redirect_uri": WorkspaceOAuthConfiguration.callback, "state": state,
                     "code_challenge": challenge, "code_challenge_method": "S256"]
        if !config.scope.isEmpty { items["scope"] = config.scope }
        if config.sendResource { items["resource"] = card.address }
        components.queryItems = items.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw NativeFileError("Invalid OAuth authorization request.") }
        let browser = WorkspaceOAuthBrowser()
        defer { browser.finish() }
        let callback = try await browser.authorize(url)
        guard callback.scheme == WorkspaceOAuthConfiguration.scheme, callback.host == nil,
              callback.path == "/callback", callback.fragment == nil,
              let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
              query.filter({ $0.name == "state" }).count == 1,
              query.first(where: { $0.name == "state" })?.value == state,
              query.filter({ $0.name == "code" }).count == 1,
              query.first(where: { $0.name == "error" }) == nil,
              let code = query.first(where: { $0.name == "code" })?.value, !code.isEmpty, code.utf8.count <= 4096 else {
            throw NativeFileError("OAuth callback invalid, rejected or state mismatch.")
        }
        return try await exchange(config, resource: card.address, parameters: [
            "grant_type": "authorization_code", "code": code,
            "redirect_uri": WorkspaceOAuthConfiguration.callback, "code_verifier": verifier
        ])
    }

    static func refresh(_ card: WorkspaceEndpoint) async throws -> WorkspaceOAuthToken {
        _ = try card.validatedURL()
        guard let config = card.oauth, let prior = card.oauthToken,
              prior.configuration == config, prior.resource == card.address,
              let refresh = prior.refreshToken, !refresh.isEmpty else {
            throw NativeFileError("No matching refresh token; sign in again.")
        }
        return try await exchange(config, resource: card.address, parameters: [
            "grant_type": "refresh_token", "refresh_token": refresh
        ], previousRefresh: refresh)
    }
}

@MainActor
struct WorkspaceOAuthControls: View {
    @Binding var card: WorkspaceEndpoint
    @State private var busy = false
    @State private var status = ""
    private var configuration: Binding<WorkspaceOAuthConfiguration> {
        Binding(get: { card.oauth ?? WorkspaceOAuthConfiguration() },
                set: { value in
                    if card.oauth != value { card.oauthToken = nil }
                    card.oauth = value
                })
    }
    var body: some View {
        Section("OAuth authorization") {
            Toggle("Use OAuth public client", isOn: Binding(get: { card.oauth != nil }, set: { value in
                card.oauth = value ? WorkspaceOAuthConfiguration() : nil
                card.oauthToken = nil
                if value { card.bearer = "" }
            }))
            if card.oauth != nil {
                TextField("Authorization HTTPS URL", text: configuration.authorizationURL)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Token HTTPS URL", text: configuration.tokenURL)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Registered public client ID", text: configuration.clientID)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Scopes (space separated)", text: configuration.scope)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("Send resource indicator", isOn: configuration.sendResource)
                Text("Register this redirect URI with the authorization server:").font(.caption)
                Text(WorkspaceOAuthConfiguration.callback).font(.caption.monospaced()).textSelection(.enabled)
                Text("Authorization Code + PKCE (S256), using an iOS browser session. No client secret. Save the card after successful login or refresh.").font(.caption)
                if let token = card.oauthToken, token.resource == card.address, token.configuration == card.oauth {
                    Text(token.expiresAt.map { "Token expiry: " + $0.formatted() } ?? "OAuth token saved in draft").font(.caption)
                }
                Button("Sign in with OAuth") { authorize(refresh: false) }
                Button("Refresh OAuth token") { authorize(refresh: true) }
                    .disabled(card.oauthToken?.refreshToken == nil)
                Button("Clear local OAuth tokens", role: .destructive) { card.oauthToken = nil; status = "Tokens cleared in draft. Save the card." }
                if busy { ProgressView() }
                if !status.isEmpty { Text(status).font(.caption).textSelection(.enabled) }
            }
        }
        .disabled(busy)
    }
    private func authorize(refresh: Bool) {
        let snapshot = card
        busy = true
        status = ""
        Task { @MainActor in
            defer { busy = false }
            do {
                let token = refresh ? try await WorkspaceOAuthClient.refresh(snapshot) : try await WorkspaceOAuthClient.login(snapshot)
                guard card == snapshot else { status = "Card changed. Sign in again."; return }
                card.oauthToken = token
                status = "Authorized. Save this card to retain the token."
            } catch { status = "OAuth authorization did not complete: " + error.localizedDescription }
        }
    }
}

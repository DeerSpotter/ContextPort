import SwiftUI

@MainActor
struct ContextPortToolsView: View {
    @EnvironmentObject private var appModel: AppModel
    @AppStorage("ContextPortToolLinks") private var savedLinks = Data()
    @AppStorage("ContextPortBuildBranch") private var branch = "feature/ios-mcp-file-access"
    @AppStorage("ContextPortGitHubAppClientID") private var githubClientID = ""
    @ObservedObject private var githubAuth = GitHubAuthStore.shared
    @State private var credential = ""
    @State private var downloadedArchive: URL?
    @State private var downloadingArchive = false
    @State private var status = ""
    @State private var requesting = false
    @State private var confirming = false
    @State private var name = ""
    @State private var address = ""

    private struct Shortcut: Identifiable, Codable {
        let id: UUID
        let name: String
        let url: URL
    }

    private var shortcuts: [Shortcut] {
        (try? JSONDecoder().decode([Shortcut].self, from: savedLinks)) ?? []
    }

    private var hasActionsCredential: Bool {
        githubAuth.isConnected(using: githubClientID) ||
        !credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var toolURL: URL? {
        guard let url = URL(string: address), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }

    var body: some View {
        Form {
            NavigationLink("Local Updates & Tools") { LocalToolsView() }
            Section("Tasks") {
                NavigationLink("Run and Track Tasks") { ToolJobsView() }
            }
            Section("Device") {
                NavigationLink("Device MCP and Console") { DeviceMCPView() }
            }
            GitHubAccountSection()
            Section("ContextPort IPA") {
                TextField("Git branch", text: $branch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(requesting || downloadingArchive)
                Text("One-time GitHub token fallback. Sign in above to reuse secure Keychain credentials.")
                    .font(.caption)
                SecureField("Optional GitHub token fallback", text: $credential)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(requesting || downloadingArchive)
                Button(requesting ? "Requesting build…" : "Start Release Build") {
                    confirming = true
                }
                .disabled(requesting || downloadingArchive || !hasActionsCredential || branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .confirmationDialog("Start a ContextPort IPA build from " + branch + "?", isPresented: $confirming) {
                    Button("Start Build") { dispatchBuild() }
                }
                Button(downloadingArchive ? "Downloading build ZIP…" : "Download Latest Successful Build ZIP") {
                    downloadLatestBuildArchive()
                }
                .disabled(requesting || downloadingArchive || !hasActionsCredential || branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if downloadingArchive { ProgressView() }
                if let downloadedArchive {
                    ShareLink(item: downloadedArchive) {
                        Label("Save or Share Build ZIP", systemImage: "square.and.arrow.up")
                    }
                }
                Link("Open ContextPort Build Runs", destination: URL(string: "https://github.com/DeerSpotter/ContextPort/actions/workflows/build-source-ios16-ipa.yml")!)
                if !status.isEmpty {
                    Text(status).textSelection(.enabled)
                    Button("Prepare Status for Chat") { appModel.toolDraft = status }
                        .disabled(appModel.toolDraft != nil)
                }
            }
            Section("Saved Tools") {
                ForEach(shortcuts) { item in
                    Link(item.name, destination: item.url)
                }
                .onDelete { offsets in
                    var updated = shortcuts
                    updated.remove(atOffsets: offsets)
                    save(updated)
                }
            }
            Section("Add Web Tool") {
                TextField("Name", text: $name)
                TextField("HTTPS address", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save Tool") {
                    guard let url = toolURL else { return }
                    save(shortcuts + [Shortcut(id: UUID(), name: name, url: url)])
                    name = ""
                    address = ""
                }
                .disabled(toolURL == nil || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .navigationTitle("Tools")
    }

    private func save(_ items: [Shortcut]) {
        do {
            savedLinks = try JSONEncoder().encode(items)
        } catch {
            status = error.localizedDescription
        }
    }

    private func actionsToken(fallback: String) async throws -> String {
        if githubAuth.isConnected(using: githubClientID) {
            return try await githubAuth.accessToken(clientID: githubClientID)
        }
        guard !fallback.isEmpty else {
            throw NativeFileError("Sign in with GitHub or enter a one-time Actions token.")
        }
        return fallback
    }

    private func dispatchBuild() {
        guard !requesting && !downloadingArchive else { return }
        requesting = true
        status = ""
        downloadedArchive = nil
        let ref = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        credential = ""
        Task { @MainActor in
            defer { requesting = false }
            do {
                let token = try await actionsToken(fallback: fallback)
                try await GitHubActionsClient.dispatchBuild(ref: ref, token: token)
                status = "GitHub accepted the ContextPort IPA build for " + ref + ". Open ContextPort Build Runs for progress."
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func downloadLatestBuildArchive() {
        guard !requesting && !downloadingArchive else { return }
        downloadingArchive = true
        status = ""
        downloadedArchive = nil
        let ref = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        credential = ""
        Task { @MainActor in
            defer { downloadingArchive = false }
            do {
                let token = try await actionsToken(fallback: fallback)
                downloadedArchive = try await GitHubActionsClient.downloadLatestBuildArchive(ref: ref, token: token)
                status = "Downloaded the latest successful build ZIP for " + ref + ". Tap Save or Share Build ZIP to save it to Files."
            } catch {
                status = error.localizedDescription
            }
        }
    }
}

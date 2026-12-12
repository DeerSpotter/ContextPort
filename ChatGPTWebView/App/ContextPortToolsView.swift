import SwiftUI

struct ContextPortToolsView: View {
    @EnvironmentObject private var appModel: AppModel
    @AppStorage("ContextPortToolLinks") private var savedLinks = Data()
    @AppStorage("ContextPortBuildBranch") private var branch = "feature/ios-mcp-file-access"
    @State private var credential = ""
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
            Section("ContextPort IPA") {
                TextField("Git branch", text: $branch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(requesting)
                SecureField("GitHub token with Actions write access", text: $credential)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(requesting ? "Requesting build…" : "Start Release Build") {
                    confirming = true
                }
                .disabled(requesting || credential.isEmpty || branch.isEmpty)
                .confirmationDialog("Build an unsigned IPA from " + branch + "?", isPresented: $confirming) {
                    Button("Start Build") { dispatchBuild() }
                }
                Link("View Builds", destination: URL(string: "https://github.com/DeerSpotter/ContextPort/actions/workflows/build-source-ios16-ipa.yml")!)
                if !status.isEmpty {
                    Text(status)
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

    private func dispatchBuild() {
        guard !requesting else { return }
        requesting = true
        status = ""
        let ref = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        credential = ""
        Task { @MainActor in
            defer { requesting = false }
            do {
                let endpoint = URL(string: "https://api.github.com/repos/DeerSpotter/ContextPort/actions/workflows/build-source-ios16-ipa.yml/dispatches")!
                var request = URLRequest(url: endpoint, timeoutInterval: 20)
                request.httpMethod = "POST"
                request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONEncoder().encode(["ref": ref])
                let session = URLSession(configuration: .ephemeral)
                defer { session.finishTasksAndInvalidate() }
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                if (200..<300).contains(http.statusCode) {
                    status = "GitHub accepted the ContextPort IPA build for " + ref + ". Open View Builds for progress."
                } else {
                    let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    let reason = payload?["message"] as? String ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                    status = "GitHub HTTP " + String(http.statusCode) + " — " + reason
                }
            } catch {
                status = error.localizedDescription
            }
        }
    }
}

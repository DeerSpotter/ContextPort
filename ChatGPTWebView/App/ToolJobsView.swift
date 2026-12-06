import SwiftUI

struct ToolJobsView: View {
    @EnvironmentObject private var appModel: AppModel
    @Environment(\.scenePhase) private var phase
    @AppStorage("ContextPortTrackedJobs") private var stored = Data()
    @State private var requestText = ""
    @State private var message = ""
    @State private var busy = false
    @State private var completed = false

    private struct Request: Codable {
        let name: String
        let statusURL: URL
        let startURL: URL?
    }

    private struct Job: Identifiable, Codable {
        let id: UUID
        let request: Request
        var result: String
        var finished: Bool
    }

    private var jobs: [Job] {
        (try? JSONDecoder().decode([Job].self, from: stored)) ?? []
    }

    private var proposal: Request? {
        guard let request = try? JSONDecoder().decode(Request.self, from: Data(requestText.utf8)),
              !request.name.isEmpty else { return nil }
        for url in [request.statusURL, request.startURL].compactMap({ $0 }) {
            guard url.scheme?.lowercased() == "https", url.host != nil,
                  url.user == nil, url.password == nil else { return nil }
        }
        return request
    }

    var body: some View {
        Form {
            Section("Persistent cloud monitoring") {
                NavigationLink("Cloud Watches") { CloudWatchView() }
                Text("Optional Cloudflare Workers continue checking approved tasks when this app is suspended. Existing local task requests remain available below.").font(.caption)
            }
            Section("Request from chat") {
                TextField("Paste task JSON", text: $requestText, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if let request = proposal {
                    Text(request.name)
                    if let start = request.startURL {
                        Text("POST " + start.absoluteString)
                    }
                    Text("GET " + request.statusURL.absoluteString)
                    Button(request.startURL == nil ? "Track Task" : "Start and Track Task") {
                        submit(request)
                    }
                } else {
                    Text("Supply name and statusURL. Optional startURL receives one empty POST. Use public HTTPS endpoints without secrets.")
                        .font(.footnote)
                }
            }
            if !message.isEmpty {
                Text(message)
            }
            Section("Tasks") {
                ForEach(jobs) { job in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(job.request.name).bold()
                        Text(job.result).textSelection(.enabled)
                        Button("Check Status") { refresh([job]) }
                        Button("Prepare Result for Chat") {
                            appModel.toolDraft = job.request.name + "\n" + job.result
                        }
                        .disabled(appModel.toolDraft != nil)
                    }
                    .buttonStyle(.borderless)
                }
                .onDelete { offsets in
                    var remaining = jobs
                    remaining.remove(atOffsets: offsets)
                    save(remaining)
                }
            }
        }
        .disabled(busy)
        .navigationTitle("Tool Tasks")
        .onAppear { refresh(jobs.filter { !$0.finished }) }
        .onChange(of: phase) { value in
            if value == .active { refresh(jobs.filter { !$0.finished }) }
        }
        .alert("Task finished", isPresented: $completed) {
            Button("Done", role: .cancel) {}
        } message: { Text(message) }
    }

    private func save(_ values: [Job]) {
        do { stored = try JSONEncoder().encode(values) }
        catch { message = error.localizedDescription }
    }

    private func submit(_ request: Request) {
        guard !busy else { return }
        let job = Job(id: UUID(), request: request, result: "Awaiting status", finished: false)
        save([job] + jobs)
        requestText = ""
        message = ""
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                if let start = request.startURL {
                    _ = try await fetch(start, method: "POST")
                }
                try await check(job)
            } catch {
                message = error.localizedDescription + " Check the task before starting it again."
            }
        }
    }

    private func refresh(_ pending: [Job]) {
        guard !busy, !pending.isEmpty else { return }
        busy = true
        message = ""
        Task { @MainActor in
            defer { busy = false }
            for job in pending {
                do { try await check(job) }
                catch { message += job.request.name + " — " + error.localizedDescription + "\n" }
            }
        }
    }

    @MainActor
    private func check(_ job: Job) async throws {
        let data = try await fetch(job.request.statusURL, method: "GET")
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = object["status"] as? String ?? object["state"] as? String else {
            throw URLError(.cannotParseResponse)
        }
        let terminal = ["done", "completed", "success", "succeeded", "failed", "error",
                        "cancelled", "canceled", "failure", "timed_out"]
        var updated = jobs
        guard let index = updated.firstIndex(where: { $0.id == job.id }) else { return }
        let details = ["conclusion", "message", "result", "html_url"].compactMap { object[$0] as? String }
        let result = ([status] + details).joined(separator: "\n")
        let finished = terminal.contains(status.lowercased())
        let changed = finished && !updated[index].finished
        updated[index].finished = finished
        updated[index].result = result
        save(updated)
        if changed {
            message += job.request.name + " — " + result + "\n"
            completed = true
        }
    }

    private func fetch(_ url: URL, method: String) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: TaskRedirectPolicy(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "ToolTasks", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: "HTTP " + String(http.statusCode)
            ])
        }
        return data
    }
}

private final class TaskRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSession,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

import SwiftUI
import WebKit
import UIKit

@MainActor
struct SendCalibrationView: View {
    let web: WKWebView
    let profile: String

    struct Candidate: Codable {
        let testID: String
        let buttonID: String
        let ariaLabel: String
        let width: Int
        let height: Int
        let inScope: Bool
        let visible: Bool
        let enabled: Bool
        let matched: Bool

        var title: String {
            if !ariaLabel.isEmpty { return ariaLabel }
            if !testID.isEmpty { return testID }
            if !buttonID.isEmpty { return buttonID }
            return "Unidentified button"
        }

        func rules(basedOn original: ProviderSendRules) throws -> ProviderSendRules {
            var next = original
            next.sendTestID = ""
            next.sendButtonID = ""
            next.sendAriaLabel = nil
            let valid = { (s: String) in s.range(of: #"^[A-Za-z0-9_-]{1,80}$"#, options: .regularExpression) != nil }
            if valid(testID) { next.sendTestID = testID }
            else if valid(buttonID) { next.sendButtonID = buttonID }
            else if !ariaLabel.isEmpty { next.sendAriaLabel = ariaLabel }
            else { throw NativeFileError("No stable identity on this control.") }
            next.allowNearbySend = !inScope
            next.minimumSize = max(8, min(original.minimumSize, min(width, height)))
            try next.validate()
            return next
        }
    }

    struct Report: Codable {
        let status: String
        let candidates: [Candidate]
        let selectedCount: Int
    }

    @State private var report: Report?
    @State private var pending: Candidate?
    @State private var confirming = false
    @State private var busy = false
    @State private var status = ""
    @State private var capturedURL: URL?

    var body: some View {
        Form {
            Section("Read-only inspection") {
                Text("For the best result, open this screen while a result draft is waiting in the chat. Select only the real Send control. Inspection does not click, read message text or send anything.")
                Button("Inspect live composer") { Task { await inspect() } }
                    .disabled(busy)
                    .accessibilityIdentifier("inspectSendControl")
                if busy { ProgressView() }
                if !status.isEmpty { Text(verbatim: status).textSelection(.enabled) }
                if let report {
                    Button("Copy control metadata") {
                        do {
                            let encoder = JSONEncoder()
                            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                            UIPasteboard.general.string = String(decoding: try encoder.encode(report), as: UTF8.self)
                        } catch { status = error.localizedDescription }
                    }
                }
            }
            if let report {
                Section("Composer controls") {
                    ForEach(Array(report.candidates.enumerated()), id: \.offset) { entry in
                        let item = entry.element
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: item.title).font(.headline)
                            Text("ID: \(item.buttonID.isEmpty ? "none" : item.buttonID) • test ID: \(item.testID.isEmpty ? "none" : item.testID)")
                                .font(.caption).textSelection(.enabled)
                            Text("\(item.width) × \(item.height) • \(item.inScope ? "inside composer" : "near composer") • \(item.enabled ? "enabled" : "disabled")")
                                .font(.caption)
                            Text(item.matched ? "Current unique match" : (item.visible ? "Visible" : "Fails current visibility or size check"))
                                .font(.caption)
                            Button("Select as Send") {
                                pending = item
                                confirming = true
                            }
                            .disabled(busy || (item.buttonID.isEmpty && item.testID.isEmpty && item.ariaLabel.isEmpty))
                        }
                    }
                }
            }
            Section("Recovery") {
                NavigationLink("Edit or restore provider rules") { ProviderRulesView() }
            }
        }
        .navigationTitle("Send Calibration")
        .confirmationDialog("Use this exact control for automatic Send?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Validate and save selection") {
                if let pending { Task { await save(pending) } }
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text(pending?.title ?? "")
        }
    }

    private func probe(_ rules: ProviderSendRules, url: URL) async throws -> Report {
        guard url.scheme == "https", url.host == "chatgpt.com", web.url == url,
              let authorized = ChatHealth.thread(web, profile),
              authorized == UserDefaults.standard.string(forKey: ChatHealth.key),
              !web.isLoading, web.window != nil else {
            throw NativeFileError("Open the authorized saved ChatGPT conversation before calibrating.")
        }
        let args: [String: Any] = ["providerRules": rules.javascriptArguments, "expectedURL": url.absoluteString]
        guard let raw = try await web.callAsyncJavaScript(ChatHealth.sendCalibration, arguments: args,
            in: nil, contentWorld: .page) as? String, web.url == url,
            ChatHealth.thread(web, profile) == UserDefaults.standard.string(forKey: ChatHealth.key) else {
            throw NativeFileError("Conversation changed or no inspection result.")
        }
        return try JSONDecoder().decode(Report.self, from: Data(raw.utf8))
    }

    private func inspect() async {
        busy = true
        defer { busy = false }
        report = nil
        capturedURL = nil
        do {
            guard let url = web.url else { throw NativeFileError("No chat page loaded.") }
            let current = try ProviderRuleStore.load().active
            let inspected = try await probe(current, url: url)
            report = inspected
            capturedURL = url
            status = inspected.status
        } catch { status = error.localizedDescription }
    }

    private func save(_ candidate: Candidate) async {
        busy = true
        defer { busy = false; pending = nil }
        do {
            guard let url = capturedURL, web.url == url else { throw NativeFileError("Inspect the current conversation again.") }
            var store = try ProviderRuleStore.load()
            let proposed = try candidate.rules(basedOn: store.active)
            let validation = try await probe(proposed, url: url)
            guard validation.selectedCount == 1, validation.candidates.contains(where: { item in
                item.matched && item.testID == candidate.testID && item.buttonID == candidate.buttonID &&
                    item.ariaLabel == candidate.ariaLabel
            }) else { throw NativeFileError("Selected control is absent, ambiguous or no longer visible. Nothing saved.") }
            try store.replace(proposed)
            report = validation
            status = "Unique exact control validated and saved. Return to chat for the next command; no rebuild needed for further calibration."
        } catch { status = error.localizedDescription }
    }
}

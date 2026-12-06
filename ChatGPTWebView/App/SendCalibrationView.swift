import SwiftUI
import WebKit
import UIKit

@MainActor
struct SendCalibrationView: View {
    let web: WKWebView
    let profile: String

    struct Ancestor: Codable {
        let tag: String
        let id: String
        let testID: String
        let markers: [String]
    }

    struct ContainerChoice: Codable {
        let kind: String
        let selected: Bool
        let ancestors: [Ancestor]
    }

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
        let sendEligible: Bool?
        let ancestors: [Ancestor]

        var title: String {
            if !ariaLabel.isEmpty { return ariaLabel }
            if !testID.isEmpty { return testID }
            if !buttonID.isEmpty { return buttonID }
            return "Unidentified button"
        }

        func rules(basedOn original: ProviderSendRules) throws -> ProviderSendRules {
            guard sendEligible == true else { throw NativeFileError("This control is not a recognized Send or submit button.") }
            var next = original
            next.sendTestID = ""
            next.sendButtonID = ""
            next.sendAriaLabel = nil
            let valid = { (s: String) in s.range(of: #"^[A-Za-z0-9_-]{1,80}$"#, options: .regularExpression) != nil }
            if ["Send", "Send prompt", "Send message"].contains(ariaLabel) { next.sendAriaLabel = ariaLabel }
            else if valid(testID) { next.sendTestID = testID }
            else if valid(buttonID) && !buttonID.hasPrefix("radix-") { next.sendButtonID = buttonID }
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
        let editors: [Candidate]
        let containers: [ContainerChoice]
    }

    @State private var report: Report?
    @State private var pending: Candidate?
    @State private var confirming = false
    @State private var busy = false
    @State private var status = ""
    @State private var capturedURL: URL?
    @State private var restoreAutomatic = false

    var body: some View {
        Form {
            Section("Read-only inspection") {
                Text("Automatic detection supports Send, Send prompt and Send message. When the composer is empty it may show Start Voice instead. No calibration is needed for the bundled Send rule. Inspection exports only control metadata and draft presence, never draft contents.")
                Button("Restore automatic Send detection") { restoreAutomatic = true }.disabled(busy)
                Button("Inspect live composer") { Task { await inspect() } }
                    .disabled(busy)
                    .accessibilityIdentifier("inspectSendControl")
                if busy { ProgressView() }
                if !status.isEmpty { Text(verbatim: status).textSelection(.enabled) }
                if let report {
                    Button("Copy composer structure & control metadata") {
                        do {
                            let encoder = JSONEncoder()
                            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                            UIPasteboard.general.string = String(decoding: try encoder.encode(report), as: UTF8.self)
                        } catch { status = error.localizedDescription }
                    }
                }
            }
            if let report {
                Section("Input editor") {
                    ForEach(Array(report.editors.enumerated()), id: \.offset) { entry in
                        let item = entry.element
                        VStack(alignment: .leading) {
                            Text(verbatim: item.title).font(.headline)
                            Text(item.matched ? "Selected editor" : "Candidate editor").font(.caption)
                            Text(item.ancestors.flatMap(\.markers).joined(separator: " · ")).font(.caption)
                            Button("Use this input editor") { Task { await saveEditor(item) } }
                                .disabled(busy || (item.buttonID.isEmpty && item.testID.isEmpty))
                        }
                    }
                }
                Section("Composer container") {
                    ForEach(report.containers, id: \.kind) { item in
                        Button {
                            Task { await saveContainer(item.kind) }
                        } label: {
                            HStack {
                                Text(verbatim: item.kind)
                                Spacer()
                                if item.selected { Image(systemName: "checkmark") }
                            }
                        }.disabled(busy)
                    }
                    Button("Use automatic container discovery") { Task { await saveContainer(nil) } }
                        .disabled(busy)
                }
                Section("Composer controls") {
                    ForEach(Array(report.candidates.sorted { ($0.sendEligible == true ? 0 : 1) < ($1.sendEligible == true ? 0 : 1) }.enumerated()), id: \.offset) { entry in
                        let item = entry.element
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: item.title).font(.headline)
                            Text("ID: \(item.buttonID.isEmpty ? "none" : item.buttonID) • test ID: \(item.testID.isEmpty ? "none" : item.testID)")
                                .font(.caption).textSelection(.enabled)
                            Text("\(item.width) × \(item.height) • \(item.inScope ? "inside composer" : "near composer") • \(item.enabled ? "enabled" : "disabled")")
                                .font(.caption)
                            Text(item.matched ? "Current unique match" : (item.visible ? "Visible" : "Fails current visibility or size check"))
                                .font(.caption)
                            DisclosureGroup("Container relationships") {
                                ForEach(Array(item.ancestors.enumerated()), id: \.offset) { entry in
                                    Text(entry.element.tag + " " + entry.element.markers.joined(separator: " · "))
                                        .font(.caption).textSelection(.enabled)
                                }
                            }
                            if item.sendEligible == true {
                                Button(item.matched ? "Use this Send control" : "Select as Send") {
                                    pending = item
                                    confirming = true
                                }
                                .disabled(busy || (item.buttonID.isEmpty && item.testID.isEmpty && item.ariaLabel.isEmpty))
                            } else {
                                Text("Not a Send control — inspection only").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Section("Recovery") {
                NavigationLink("Edit or restore provider rules") { ProviderRulesView() }
            }
        }
        .navigationTitle("Send Calibration")
        .task { if report == nil && !busy { await inspect() } }
        .alert("Restore bundled composer and Send rules?", isPresented: $restoreAutomatic) {
            Button("Restore automatic") {
                Task {
                    do {
                        var store = try ProviderRuleStore.load()
                        try store.replace(ProviderSendRules())
                        await inspect()
                    } catch { status = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your previous configuration is retained for rollback. No message will be sent.")
        }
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

    private func saveEditor(_ candidate: Candidate) async {
        busy = true
        defer { busy = false }
        do {
            guard let url = capturedURL, web.url == url else { throw NativeFileError("Inspect the current conversation again.") }
            var store = try ProviderRuleStore.load()
            var proposed = store.active
            proposed.editorID = nil
            proposed.editorTestID = nil
            let valid = { (s: String) in s.range(of: #"^[A-Za-z0-9_-]{1,80}$"#, options: .regularExpression) != nil }
            if valid(candidate.buttonID) { proposed.editorID = candidate.buttonID }
            else if valid(candidate.testID) { proposed.editorTestID = candidate.testID }
            else { throw NativeFileError("No stable editor identity.") }
            proposed.composerContainer = nil
            try proposed.validate()
            let validation = try await probe(proposed, url: url)
            guard validation.editors.contains(where: { $0.matched && $0.buttonID == candidate.buttonID && $0.testID == candidate.testID }),
                  validation.containers.contains(where: { $0.selected }) else {
                throw NativeFileError("Editor or composer container is ambiguous or absent. Nothing saved.")
            }
            try store.replace(proposed)
            report = validation
            status = "Unique input editor validated. Inspect or select the Send control."
        } catch { status = error.localizedDescription }
    }

    private func saveContainer(_ kind: String?) async {
        busy = true
        defer { busy = false }
        do {
            guard let url = capturedURL, web.url == url else { throw NativeFileError("Inspect the current conversation again.") }
            var store = try ProviderRuleStore.load()
            var proposed = store.active
            proposed.composerContainer = kind
            try proposed.validate()
            let validation = try await probe(proposed, url: url)
            guard validation.editors.contains(where: { $0.matched }),
                  validation.containers.contains(where: { $0.selected && (kind == nil || $0.kind == kind) }) else {
                throw NativeFileError("Container could not be validated. Nothing saved.")
            }
            try store.replace(proposed)
            report = validation
            status = "Composer container validated. All recognized enclosing containers remain checked for attachments."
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

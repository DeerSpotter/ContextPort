import SwiftUI
import WebKit
import UIKit

@MainActor
struct ConversationCalibrationView: View {
    let web: WKWebView
    let profile: String
    struct Ancestor: Codable {
        let tag: String
        let markers: [String]
    }
    struct Turn: Codable {
        let role: String
        let hasIdentity: Bool
        let hidden: Bool
        let ancestors: [Ancestor]
    }
    struct Report: Codable {
        let layout: String
        let status: String
        let counts: [String: Int]
        let turns: [Turn]
        let streaming: Bool
    }
    @State private var report: Report?
    @State private var mode = "automatic"
    @State private var markers = ConversationMarkers()
    @State private var status = ""
    @State private var busy = false

    var body: some View {
        Form {
            Section("Conversation recognition") {
                Text("Automatic detection supports both captured turn structures. Only a newest, stable assistant command can execute. Inspection exports structural metadata, not messages or account data.")
                Picker("Recognition", selection: $mode) {
                    Text("Automatic").tag("automatic")
                    Text("Turn-key layout").tag("modern")
                    Text("Legacy role layout").tag("legacy")
                    Text("Custom data-attribute layout").tag("custom")
                }
                if mode == "custom" {
                    TextField("Turn root attribute", text: $markers.root)
                    TextField("Stable ID attribute on root", text: $markers.identity)
                    TextField("Assistant attribute", text: $markers.assistant)
                    TextField("Assistant exact value (optional)", text: $markers.assistantValue)
                    TextField("User attribute", text: $markers.user)
                    TextField("User exact value (optional)", text: $markers.userValue)
                    TextField("Finishing attribute (optional)", text: $markers.finishing)
                    TextField("Finishing exact value (optional)", text: $markers.finishingValue)
                    Text("Use exact data-* attribute names discovered in the live structure report. Empty value means attribute presence. Validate both user and assistant roles before saving; no arbitrary JavaScript.").font(.caption)
                }
                Button("Validate and save recognition") { Task { await inspect(save: true) } }.disabled(busy)
                Button("Inspect live conversation") { Task { await inspect() } }.disabled(busy)
                Button("Restore automatic recognition") {
                    mode = "automatic"
                    Task { await inspect(save: true) }
                }.disabled(busy)
                if busy { ProgressView() }
                Text(verbatim: status).font(.footnote).textSelection(.enabled)
            }
            if let report {
                Section("Detected structure") {
                    Text("Layout: " + report.layout)
                    Text(report.streaming ? "Response in progress" : "No known streaming indicator")
                    Text(verbatim: report.status)
                    Button("Copy conversation structure metadata") {
                        do {
                            let encoder = JSONEncoder()
                            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                            UIPasteboard.general.string = String(decoding: try encoder.encode(report), as: UTF8.self)
                        } catch { status = error.localizedDescription }
                    }
                    ForEach(report.counts.keys.sorted(), id: \.self) { key in
                        LabeledContent(key, value: String(report.counts[key] ?? 0))
                            .font(.caption.monospaced())
                    }
                }
                Section("Recent turn structure") {
                    ForEach(Array(report.turns.enumerated()), id: \.offset) { entry in
                        let item = entry.element
                        DisclosureGroup(item.role + (item.hasIdentity ? " · identified" : " · no stable identity") + (item.hidden ? " · hidden" : "")) {
                            ForEach(Array(item.ancestors.enumerated()), id: \.offset) { ancestor in
                                Text(ancestor.element.tag + " " + ancestor.element.markers.joined(separator: " · "))
                                    .font(.caption).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Conversation Structure")
        .task {
            do {
                let rules = try ProviderRuleStore.load().active
                mode = rules.conversationMode ?? "automatic"
                markers = rules.conversationMarkers ?? ConversationMarkers()
            } catch { status = error.localizedDescription }
            await inspect()
        }
    }

    private func inspect(save: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            guard let url = web.url, url.scheme == "https", url.host == "chatgpt.com",
                  let thread = ChatHealth.thread(web, profile),
                  thread == UserDefaults.standard.string(forKey: ChatHealth.key),
                  !web.isLoading, web.window != nil else {
                throw NativeFileError("Open the authorized saved conversation first.")
            }
            var store = try ProviderRuleStore.load()
            var rules = store.active
            rules.conversationMode = mode == "automatic" ? nil : mode
            rules.conversationMarkers = mode == "custom" ? markers : nil
            try rules.validate()
            let args: [String: Any] = ["path": url.path, "expectedURL": url.absoluteString,
                                       "providerRules": rules.javascriptArguments]
            guard let raw = try await web.callAsyncJavaScript(ChatHealth.conversationStructure,
                arguments: args, in: nil, contentWorld: .defaultClient) as? String,
                web.url == url, ChatHealth.thread(web, profile) == thread,
                UserDefaults.standard.string(forKey: ChatHealth.key) == thread else {
                throw NativeFileError("Conversation changed during inspection.")
            }
            let result = try JSONDecoder().decode(Report.self, from: Data(raw.utf8))
            report = result
            if save {
                guard mode == "automatic" || (result.layout == mode &&
                    result.turns.contains(where: { $0.role == "assistant" && $0.hasIdentity && !$0.hidden }) &&
                    (mode != "custom" || result.turns.contains(where: { $0.role == "user" && $0.hasIdentity && !$0.hidden }))) else {
                    throw NativeFileError("No matching identified assistant turn. Nothing saved.")
                }
                // Reload after asynchronous inspection; do not overwrite newer Send rules.
                store = try ProviderRuleStore.load()
                var replacement = store.active
                replacement.conversationMode = rules.conversationMode
                replacement.conversationMarkers = rules.conversationMarkers
                try store.replace(replacement)
                status = "Recognition saved. Return to chat for automatic observation."
            } else { status = result.status }
        } catch { status = error.localizedDescription }
    }
}

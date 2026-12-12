import SwiftUI
import UIKit

@MainActor
struct LiveUIRecoveryView: View {
    @State private var report = ""
    @State private var status = ""
    var body: some View {
        Form {
            Section("Independent live UI snapshot") {
                Text("ContextPort captures bounded structural metadata while an authorized ChatGPT chat is visible, even when command recognition fails. No manual scan is required. A broken chat sender cannot transmit the report automatically; inspect or copy the last snapshot here.")
                Button("Show last automatic snapshot") { reload() }
                Button("Copy reviewed snapshot") {
                    UIPasteboard.general.string = report
                    status = "Copied the structural snapshot."
                }.disabled(report.isEmpty)
                if !status.isEmpty { Text(verbatim: status).font(.caption) }
            }
            if !report.isEmpty {
                Section("Structural metadata") {
                    Text(verbatim: report).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("Live UI Recovery")
        .onAppear(perform: reload)
    }
    private func reload() {
        guard AIFilePermissions.allows("inspect_ui"), ChatHealth.enabled else {
            report = ""; status = "UI inspection is disabled."; return
        }
        guard let data = LiveUIInspection.lastSnapshot else {
            report = ""; status = LiveUIInspection.lastError.isEmpty ? "No automatic snapshot captured yet." : LiveUIInspection.lastError
            return
        }
        do {
            let json = try JSONSerialization.jsonObject(with: data)
            report = String(decoding: try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted,.sortedKeys]), as: UTF8.self)
            status = LiveUIInspection.lastError
        } catch { report = ""; status = error.localizedDescription }
    }
}

import Foundation
import SwiftUI

@MainActor
struct InstalledCapabilityView: View {
    @State private var report = "Not checked."
    @State private var busy = false
    var body: some View {
        List {
            Section("Installed signature and native API checks") {
                Button("Check installed capabilities") { Task { await refresh() } }.disabled(busy)
                if busy { ProgressView() }
                Text("Entitlements indicate requested signing capabilities. Only a successful native operation establishes actual device access.").font(.caption)
                Text(verbatim: report).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
        }
        .navigationTitle("Installed capabilities")
        .task { await refresh() }
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let value = try await Task.detached(priority: .utility) {
                try JSONSerialization.data(withJSONObject: CPInstalledCapabilityReport(), options: [.prettyPrinted, .sortedKeys])
            }.value
            guard !Task.isCancelled else { return }
            report = String(decoding: value, as: UTF8.self)
        } catch { report = "Capability check failed: " + error.localizedDescription }
    }
}

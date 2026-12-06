import SwiftUI
import UIKit

struct CommandReceiptRecoveryView: View {
    @State private var records: [CommandReceiptLedger.Receipt] = []
    @State private var error = ""

    var body: some View {
        List {
            Section("Execution recovery") {
                Text("Each request is claimed before execution. Interrupted requests are not repeated automatically. Check the chat or pending file review before requesting another operation.")
                Button("Refresh receipts") { reload() }
                Button("Copy diagnostic summary") {
                    UIPasteboard.general.string = records.prefix(50).map {
                        "\($0.operation): \($0.phase.rawValue) at \($0.timestamp)"
                    }.joined(separator: "\n")
                }.disabled(records.isEmpty)
                if !error.isEmpty { Text(error).foregroundColor(.red) }
            }
            Section("Recent operations") {
                ForEach(records.prefix(100), id: \.key) { receipt in
                    VStack(alignment: .leading) {
                        Text(receipt.operation + " — " + receipt.phase.rawValue)
                        Text(receipt.timestamp.formatted()).font(.caption)
                    }
                }
                if records.isEmpty { Text("No command receipts yet.") }
            }
        }.navigationTitle("Command Receipts").onAppear(perform: reload)
    }

    private func reload() {
        do {
            records = try CommandReceiptLedger.deviceLedger().read().values.sorted { $0.timestamp > $1.timestamp }
            error = ""
        } catch { self.error = error.localizedDescription }
    }
}

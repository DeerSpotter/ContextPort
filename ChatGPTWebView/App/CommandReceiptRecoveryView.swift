import SwiftUI
import UIKit

struct CommandReceiptRecoveryView: View {
    @State private var records: [CommandReceiptLedger.Receipt] = []
    @State private var error = ""

    var body: some View {
        List {
            Section("Execution recovery") {
                Text("Completed results are retained until delivery is verified. Return to the original conversation and scan the latest command to resume delivery without running it again. An uncertain Send is never repeated automatically. Interrupted execution is not replayed.")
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
                        if let succeeded = receipt.succeeded {
                            Text(succeeded ? "Execution succeeded" : "Execution failed").font(.caption)
                        }
                        if receipt.report != nil {
                            Text(receipt.phase == .submitting ? "Result retained · delivery uncertain" : "Result retained · not delivered").font(.caption)
                        }
                        Text((receipt.updated ?? receipt.timestamp).formatted()).font(.caption)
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

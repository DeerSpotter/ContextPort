import SwiftUI
import UIKit

struct CommandReceiptRecoveryView: View {
    @State private var records: [CommandReceiptLedger.Receipt] = []
    @State private var error = ""

    var body: some View {
        List {
            Section("Execution recovery") {
                Text("Completed results are retained until delivery is verified. The watcher retries eligible delivery in the original chat without running the command again. Uncertain sends are never repeated automatically. Only interrupted read-only diagnostics can resume their original execution receipt. Review a retained report locally if the chat bridge cannot deliver it.")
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
                            NavigationLink("Review retained report") { RetainedReportView(receipt: receipt) }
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


private struct RetainedReportView: View {
    let receipt: CommandReceiptLedger.Receipt
    @State private var current: CommandReceiptLedger.Receipt?
    @State private var status = ""
    @State private var confirming = false
    var body: some View {
        Form {
            Text("Local recovery only. Confirm the original chat and check whether this result was already delivered. Copying does not send it or change the receipt.")
            Text(verbatim: status).font(.caption)
            if let report = current?.report {
                Text(verbatim: report).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Button("Copy report for manual recovery") { confirming = true }
            }
        }
        .navigationTitle("Retained Report")
        .onAppear(perform: reload)
        .confirmationDialog("Copy reviewed report to clipboard?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Copy report") {
                reload()
                if let report = current?.report { UIPasteboard.general.string = report; status = "Copied. Delivery is not verified." }
            }
        }
    }
    private func reload() {
        do {
            current = try CommandReceiptLedger.deviceLedger().read()[receipt.key]
            status = current?.phase.rawValue ?? "Receipt unavailable."
        } catch { current = nil; status = error.localizedDescription }
    }
}

import SwiftUI
import UIKit

struct ProviderRulesView: View {
    @State private var store = ProviderRuleStore()
    @State private var draft = ProviderSendRules()
    @State private var status = ""
    @State private var confirming = false

    var body: some View {
        Form {
            Section("ChatGPT Send configuration") {
                Text("Leave all identities empty to use bundled Send selectors. A custom identity replaces the default selector. Calibrate a live control in Connect & Test. Only the exact matching result draft in the authorized conversation may be submitted.")
                TextField("Send button data-testid", text: $draft.sendTestID)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                TextField("Send button id", text: $draft.sendButtonID)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                TextField("Exact Send accessibility label", text: Binding(
                    get: { draft.sendAriaLabel ?? "" }, set: { draft.sendAriaLabel = $0.isEmpty ? nil : $0 }))
                    .autocorrectionDisabled()
                Toggle("Allow exact control near composer", isOn: Binding(
                    get: { draft.allowNearbySend == true }, set: { draft.allowNearbySend = $0 }))
                TextField("Exact input editor ID", text: Binding(
                    get: { draft.editorID ?? "" }, set: { draft.editorID = $0.isEmpty ? nil : $0 }))
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                TextField("Exact input editor test ID", text: Binding(
                    get: { draft.editorTestID ?? "" }, set: { draft.editorTestID = $0.isEmpty ? nil : $0 }))
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                Picker("Composer container", selection: Binding(
                    get: { draft.composerContainer ?? "" }, set: { draft.composerContainer = $0.isEmpty ? nil : $0 })) {
                    Text("Automatic").tag("")
                    ForEach(ProviderSendRules.containerKinds, id: \.self) { Text($0).tag($0) }
                }
                Stepper("Minimum button size: \(draft.minimumSize)", value: $draft.minimumSize, in: 8...40)
                Stepper("Readiness wait: \(draft.waitSeconds) s", value: $draft.waitSeconds, in: 2...30)
                Button("Validate and replace configuration") { confirming = true }
            }
            Section("Recovery") {
                Button("Restore previous configuration") {
                    if let previous = store.previous { save(previous) }
                }.disabled(store.previous == nil)
                Button("Restore bundled configuration") { save(ProviderSendRules()) }
                if !status.isEmpty { Text(verbatim: status).textSelection(.enabled) }
            }
        }
        .navigationTitle("Provider Configuration")
        .onAppear {
            do { store = try ProviderRuleStore.load(); draft = store.active }
            catch { status = error.localizedDescription }
        }
        .confirmationDialog("Replace the Send configuration?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Validate and replace") { save(draft) }
        }
    }

    private func save(_ rules: ProviderSendRules) {
        do {
            try store.replace(rules)
            draft = store.active
            status = "Validated and saved. Applies to the next report. No IPA rebuild needed."
        } catch { status = error.localizedDescription }
    }
}

@MainActor
struct DeviceRecoveryCenter: View {
    struct Snapshot: Codable {
        let build: String
        let commit: String
        let date: Date
        let results: [String: String]
    }

    @ObservedObject private var companion = CompanionSession.shared
    @AppStorage("device.commandMonitorStatus") private var monitor = "Monitor not started."
    @AppStorage("device.healthStatus") private var command = ""
    @AppStorage("device.lastTestSnapshot") private var lastData = Data()
    @State private var latest: Snapshot?
    @State private var previous: Snapshot?
    @State private var busy = false
    @State private var status = ""
    @State private var includeReader = false
    @State private var confirmRestore = false

    var body: some View {
        Form {
            Section("Independent recovery") {
                Text(companion.status).textSelection(.enabled)
                Text(verbatim: monitor).font(.footnote).textSelection(.enabled)
                if !command.isEmpty { Text(verbatim: command).font(.footnote).textSelection(.enabled) }
                NavigationLink("Provider Send configuration") { ProviderRulesView() }
                NavigationLink("Command receipts") { CommandReceiptRecoveryView() }
                NavigationLink("Live UI recovery") { LiveUIRecoveryView() }
                NavigationLink("Local Updates & Tools") { LocalToolsView() }
                NavigationLink("Offline Perl recovery package") { PerlRecoveryPackageView() }
                NavigationLink("Independent extension recovery") { ExtensionRecoveryView() }
                Button("Restart MCP and WebDAV") {
                    busy = true
                    Task { await companion.refresh(forceRestart: true); busy = false }
                }.disabled(busy)
                Button("Restore bundled companion and restart", role: .destructive) { confirmRestore = true }
                    .disabled(busy)
                Button("Copy monitor report") {
                    UIPasteboard.general.string = monitor + "\n" + command + "\n" + companion.status
                }
            }
            Section("Device test center") {
                Text("Runs real local checks with disposable test files. No chat submission or user-file mutation. Live provider delivery, transfer links and protected access require separate verification.")
                Toggle("Include optional protected helper diagnostic", isOn: $includeReader)
                Button("Run local verification suite") {
                    busy = true
                    Task { await runSuite(); busy = false }
                }.disabled(busy)
                if busy { ProgressView() }
                if !status.isEmpty { Text(verbatim: status).textSelection(.enabled) }
                if let latest {
                    Text("Build \(latest.build) • \(latest.commit.prefix(8))")
                    ForEach(latest.results.keys.sorted(), id: \.self) { name in
                        VStack(alignment: .leading) {
                            Text(name).font(.headline)
                            Text(verbatim: latest.results[name] ?? "").font(.footnote).textSelection(.enabled)
                            if let prior = previous?.results[name], prior != latest.results[name] {
                                Text("Previous: " + prior).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button("Copy complete test report") {
                        do {
                            let encoder = JSONEncoder()
                            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                            let data = try encoder.encode(latest)
                            UIPasteboard.general.string = String(decoding: data, as: UTF8.self)
                            status = "Copied test report."
                        } catch { status = error.localizedDescription }
                    }
                }
            }
        }
        .navigationTitle("Recovery & Device Tests")
        .onAppear { latest = try? JSONDecoder().decode(Snapshot.self, from: lastData) }
        .confirmationDialog("Replace the active companion with the bundled version?", isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("Restore and restart", role: .destructive) {
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        var tools = try LocalTools.load()
                        if tools.active["file_service.py"] != nil {
                            try tools.replace("file_service.py", nil)
                        }
                        await companion.refresh(forceRestart: true)
                        status = companion.status
                    } catch { status = error.localizedDescription }
                }
            }
        } message: { Text("The existing custom companion is retained as the previous version. Restarting may clear pending file approvals.") }
    }

    private func runSuite() async {
        let runtime = await ChatHealth.checkRuntime()
        var results = ["Native file I/O and traversal checks": runtime.native_executor,
                       "Embedded Python": runtime.bundled_python,
                       "MCP and WebDAV handshake": runtime.embedded_mcp,
                       "Native root directory enumeration": await NativeDeviceFilesystem.rootListingDiagnostic()]
        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let ledger = CommandReceiptLedger(url: folder.appendingPathComponent("receipts.json"))
            let claimed = try ledger.claim("test", operation: "diagnostics")
            let duplicate = try ledger.claim("test", operation: "diagnostics")
            guard claimed, !duplicate else { throw NativeFileError("Receipt replay was not rejected.") }
            results["Durable duplicate prevention"] = "passed"
        } catch { results["Durable duplicate prevention"] = "failed: " + error.localizedDescription }
        do {
            let rules = try ProviderRuleStore.load().active
            try rules.validate()
            results["Provider configuration validation"] = "passed"
        } catch { results["Provider configuration validation"] = "failed: " + error.localizedDescription }
        do {
            let tools = try LocalTools.load()
            let active = tools.active
            if active.isEmpty { results["Installed tool syntax validation"] = "not tested: no installed tools" }
            else {
                for name in active.keys.sorted() {
                    guard let source = active[name] else { continue }
                    let validation: [String: String] = await withCheckedContinuation { continuation in
                        DeviceMCPLauncher.queue.async {
                            continuation.resume(returning: CPInvoke(source,
                                name == "file_service.py" ? "check_service" : "check_tool", "", ""))
                        }
                    }
                    results["Syntax: " + name] = validation["error"].map { "failed: " + $0 } ?? "passed"
                }
            }
        } catch { results["Installed tool syntax validation"] = "failed: " + error.localizedDescription }
        if includeReader {
            await DeviceReaderStatus.shared.verify()
            results["Protected reader diagnostic"] = DeviceReaderStatus.shared.message
        } else { results["Protected reader diagnostic"] = "not tested" }
        let snapshot = Snapshot(build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            commit: Bundle.main.object(forInfoDictionaryKey: "ContextPortSourceCommit") as? String ?? "unknown",
            date: Date(), results: results)
        previous = latest
        latest = snapshot
        do {
            lastData = try JSONEncoder().encode(snapshot)
            status = "Local suite completed. Review individual results."
        } catch { status = "Could not save test snapshot: " + error.localizedDescription }
    }
}

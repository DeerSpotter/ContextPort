import Foundation
import OSLog
import SwiftUI
import UniformTypeIdentifiers
import UIKit

// Local console modeled on the user-facing workflow of Antoine. Apple's
// supported OSLogStore scope is the current process on iOS. External logs
// and crash reports are imported only through the user's document picker.
private struct ConsoleRow: Identifiable, Sendable {
    var id = UUID().uuidString
    let date: String
    let source: String
    let category: String
    let level: String
    let message: String
    var nativeJSON: Data? = nil
    var antoineJSON: Data? = nil
    var text: String { [date, source, category, level, message].filter { !$0.isEmpty }.joined(separator: " | ") }
}

private struct ConsoleSnapshot: Sendable {
    let rows: [ConsoleRow]
    let status: String
}

private enum LocalConsoleReader {
    static func currentProcess() throws -> ConsoleSnapshot {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let start = store.position(date: Date().addingTimeInterval(-60))
        let entries = try store.getEntries(at: start)
        var rows: [ConsoleRow] = []
        var inspected = 0
        for entry in entries {
            guard inspected < 2_000 else { break }
            inspected += 1
            guard let log = entry as? OSLogEntryLog else { continue }
            rows.append(ConsoleRow(date: log.date.formatted(date: .omitted, time: .standard),
                                   source: log.subsystem, category: log.category,
                                   level: String(describing: log.level),
                                   message: String(log.composedMessage.prefix(4_096))))
        }
        let limited = inspected == 2_000
        return ConsoleSnapshot(rows: Array(rows.suffix(500)),
            status: limited ? "Read limit reached (2,000 entries in 60 seconds); displayed up to 500 log messages."
                            : "Current process · last 60 seconds · up to 500 log messages.")
    }

    static func crashReports() throws -> [URL] {
        let directory = URL(fileURLWithPath: "/var/mobile/Library/Logs/CrashReporter", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants])
        let matches = try files.filter { url in
            let name = url.lastPathComponent
            guard url.pathExtension == "ips",
                  name.hasPrefix("ContextPort-") || name.hasPrefix("ContextPortRootless-") ||
                  name.hasPrefix("ChatGPTWebView-") else { return false }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            return values.isRegularFile == true && values.isSymbolicLink != true
        }
        return Array(matches.sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(30))
    }

    static func imported(_ url: URL) throws -> ConsoleSnapshot {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let maxBytes = 4 * 1024 * 1024
        guard let data = try handle.read(upToCount: maxBytes + 1), data.count <= maxBytes else {
            throw NativeFileError("Import is empty or larger than 4 MiB. Export a smaller capture.")
        }
        let name = url.lastPathComponent
        if url.pathExtension.lowercased() == "antoinelog" || url.pathExtension.lowercased() == "json" {
            let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            // Support arrays and common array-containing JSON exports. Keep
            // the original serialized fields searchable; never guess a format.
            let entries: [Any]
            if let array = object as? [Any] { entries = array }
            else if let dict = object as? [String: Any],
                    let array = (dict["logs"] ?? dict["entries"] ?? dict["messages"]) as? [Any] { entries = array }
            else { entries = [object] }
            let rows = try entries.suffix(500).map { entry -> ConsoleRow in
                let raw = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .fragmentsAllowed])
                let fields = entry as? [String: Any] ?? [:]
                func field(_ keys: [String]) -> String {
                    for key in keys {
                        if let value = fields[key] { return String(describing: value) }
                    }
                    return ""
                }
                return ConsoleRow(date: field(["date","timestamp","time"]),
                    source: field(["process","processName","processImagePath","subsystem","processID","pid"]),
                    category: field(["category","subsystem"]),
                    level: (fields["type"] as? [String: Any])?["displayText"] as? String ?? field(["messageType","level","logType","type"]),
                    message: String(String(decoding: raw, as: UTF8.self).prefix(12_000)),
                    nativeJSON: raw.count <= 12_000 ? raw : nil,
                    antoineJSON: AntoineLogDocument.original(raw))
            }
            return ConsoleSnapshot(rows: rows, status: "Imported \(name) · showing \(rows.count) of \(entries.count) JSON records; long records limited to 12,000 characters.")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw NativeFileError("Expected a UTF-8 log, crash report or JSON export.")
        }
        let lines = text.components(separatedBy: .newlines)
        // Keep the beginning of crash reports (termination diagnostic) rather
        // than dropping it in favor of the last lines of a stack trace.
        let rows = lines.prefix(500).enumerated().map { index, line in
            ConsoleRow(date: "", source: name, category: "Line \(index + 1)",
                       level: "", message: String(line.prefix(12_000)))
        }
        return ConsoleSnapshot(rows: rows, status: "Imported \(name) · showing first \(rows.count) of \(lines.count) lines; long lines limited to 12,000 characters.")
    }
}

@MainActor
struct LocalDiagnosticConsoleView: View {
    var initialImport: URL? = nil
    var initialPID: Int? = nil
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject private var remoteCapture = DiagnosticCapture.shared
    @AppStorage("device.ai.logCapture") private var allowChatCapture = false
    @State private var streamToken: String?
    @State private var localOptions = DiagnosticStreamOptions()
    @State private var pidText = ""
    @State private var refreshSeconds = 1
    @State private var severityColors = true
    @State private var confirmStart = false
    @State private var source = "Current process"
    @State private var rows: [ConsoleRow] = []
    @State private var status = "Start a capture or import a log."
    @State private var search = ""
    @State private var level = "All"
    @State private var importing = false
    @State private var initialImportConsumed = false
    @State private var exporting = false
    @State private var exportDocument: AntoineLogDocument?
    @State private var reports: [URL] = []
    @State private var busy = false
    @State private var visible = false
    @State private var draft: String?
    @State private var selected: ConsoleRow?
    private var levels: [String] { ["All"] + Set(rows.map(\.level).filter { !$0.isEmpty }).sorted() }
    private var filtered: [ConsoleRow] {
        rows.filter { (level == "All" || $0.level == level) &&
            (search.isEmpty || $0.text.localizedCaseInsensitiveContains(search)) }
    }

    var body: some View {
        List {
            Section("Chat-triggered capture") {
                Toggle("Allow reviewed temporary captures", isOn: $allowChatCapture)
                Text(remoteCapture.status).font(.footnote).textSelection(.enabled)
                Button("Stop capture and return report") { remoteCapture.stopLocally() }
                    .disabled(!remoteCapture.collecting)
                Button("Discard temporary capture", role: .destructive) { remoteCapture.discard() }
                    .disabled(!remoteCapture.collecting && !remoteCapture.pending && remoteCapture.status != "Preparing temporary diagnostic report")
                Text("Each new app process starts off. Reports stay in memory and return only to the approved chat. Optional background collection is limited by iOS.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Capture") {
                if streamToken == nil {
                    DiagnosticStreamOptionEditor(options: $localOptions, pidText: $pidText)
                    Button("Start live native stream") { confirmStart = true }
                        .disabled(busy || remoteCapture.collecting)
                } else {
                    Button("Stop live stream") { stopLocal(discard: false) }
                }
                Stepper("Refresh every \(refreshSeconds)s", value: $refreshSeconds, in: 1...10)
                Toggle("Color log severity", isOn: $severityColors)
                Button("Read recent ContextPort logs (snapshot)") {
                    Task { await refresh() }
                }.disabled(busy || streamToken != nil)
                Button("Clear console", role: .destructive) {
                    stopLocal(discard: true)
                    rows.removeAll()
                    selected = nil
                    draft = nil
                    status = "Off — console cleared"
                }
                Button("Import Antoine log or crash report") {
                    stopLocal(discard: true)
                    importing = true
                }.disabled(busy)
                Button("Find ContextPort crash reports") {
                    stopLocal(discard: true)
                    Task { await findCrashReports() }
                }.disabled(busy)
                ForEach(reports, id: \.self) { url in
                    Button(url.lastPathComponent) {
                        stopLocal(discard: true)
                        Task { await importFile(url) }
                    }.disabled(busy)
                }
                Text(verbatim: status).font(.caption).textSelection(.enabled)
                Text("Native streaming uses OS-visible logs for the selected source. Local streams stop when leaving this screen or backgrounding. Nothing is sent automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Filter") {
                TextField("Message, process, PID, subsystem or category", text: $search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("Level", selection: $level) {
                    ForEach(levels, id: \.self) { Text($0).tag($0) }
                }
                Text("\(filtered.count) of \(rows.count) displayed records").font(.caption)
                Button("Review filtered excerpt for chat") { draft = excerpt }
                    .disabled(filtered.isEmpty)
                if !filtered.isEmpty {
                    ShareLink(item: excerpt) { Label("Share filtered excerpt", systemImage: "square.and.arrow.up") }
                }
            }
            Section(source) {
                ForEach(filtered) { row in
                    Button { selected = row } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text([row.date, row.source, row.level].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption2).foregroundStyle(severityColor(row.level))
                            if !row.category.isEmpty { Text(row.category).font(.caption2) }
                            Text(verbatim: row.message).font(.system(.caption, design: .monospaced)).lineLimit(4)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("Diagnostic Console")
        .onAppear {
            visible = true
            if let initialPID, streamToken == nil {
                localOptions.scope = .pid
                pidText = String(initialPID)
            }
        }
        .task(id: initialImport) {
            if let initialImport, !initialImportConsumed {
                initialImportConsumed = true
                visible = true
                await importFile(initialImport)
            }
        }
        .onDisappear { visible = false; stopLocal(discard: true); rows.removeAll(); selected = nil; draft = nil }
        .onChange(of: scenePhase) { phase in
            if phase == .background { stopLocal(discard: true); rows.removeAll(); selected = nil; draft = nil }
        }
        .confirmationDialog("Start local diagnostic stream?", isPresented: $confirmStart, titleVisibility: .visible) {
            Button("Start " + localOptions.scope.title) { startLocal() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only OS-visible log messages are captured. Nothing is sent automatically. The bounded buffer is cleared on exit or restart.")
        }
        .onChange(of: allowChatCapture) { if !$0 { remoteCapture.discard(reason: "Off — permission disabled") } }
        .task(id: streamToken) {
            guard let token = streamToken else { return }
            while !Task.isCancelled, streamToken == token {
                let snapshot = CPLogStreamSnapshot(token, true)
                applyNative(snapshot)
                if snapshot["error"] != nil || snapshot["accepting"] as? Bool == false {
                    stopLocal(discard: false)
                    return
                }
                do { try await Task.sleep(nanoseconds: UInt64(refreshSeconds) * 1_000_000_000) } catch { return }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [
            AntoineLogDocument.contentType,
            UTType(filenameExtension: "ips") ?? .plainText, .json, .plainText, .data
        ]) { result in
            switch result {
            case .success(let url): Task { await importFile(url) }
            case .failure(let error): status = "Import failed: " + error.localizedDescription
            }
        }
        .fileExporter(isPresented: $exporting, document: exportDocument,
            contentType: AntoineLogDocument.contentType, defaultFilename: "ContextPort-event.antoinelog") { result in
            exportDocument = nil
            switch result {
            case .success: status = "Antoine record exported to your selected destination."
            case .failure(let error): status = "Export failed: " + error.localizedDescription
            }
        }
        .sheet(item: $selected) { row in
            NavigationStack {
                ScrollView {
                    Text(verbatim: row.nativeJSON.map { String(decoding: $0, as: UTF8.self) } ?? row.text)
                        .font(.system(.body, design: .monospaced)).textSelection(.enabled).padding()
                }
                    .navigationTitle("Log details")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            if let data = row.antoineJSON {
                                Button("Export Antoine log") {
                                    exportDocument = AntoineLogDocument(data: data)
                                    selected = nil
                                    exporting = true
                                }
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { selected = nil } }
                    }
                    .safeAreaInset(edge: .bottom) {
                        if row.nativeJSON != nil && row.antoineJSON == nil {
                            Text("Full Antoine record unavailable; share the visible diagnostic fields instead.").font(.caption).padding(8)
                        }
                    }
            }
        }
        .sheet(isPresented: Binding(get: { draft != nil }, set: { if !$0 { draft = nil } })) {
            NavigationStack {
                VStack(alignment: .leading) {
                    Text("Logs may contain private information. Edit this excerpt before transferring it to the chat composer.").font(.footnote)
                    TextEditor(text: Binding(get: { draft ?? "" }, set: { draft = $0 }))
                        .font(.system(.caption, design: .monospaced))
                }.padding().navigationTitle("Review log excerpt")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { draft = nil } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Prepare chat draft") {
                                guard let text = draft, !text.isEmpty else { return }
                                appModel.toolDraft = String(text.prefix(12_000))
                                draft = nil
                            }
                        }
                    }
            }
        }
    }

    private var excerpt: String {
        let text = filtered.map(\.text).joined(separator: "\n")
        let limit = 11_500
        return "ContextPort diagnostic excerpt (\(source), \(filtered.count) filtered records)\n" +
            String(text.prefix(limit)) + (text.count > limit ? "\n[Excerpt truncated; narrow filters for more detail.]" : "")
    }

    private func severityColor(_ level: String) -> Color {
        guard severityColors else { return .secondary }
        switch level.lowercased() {
        case "fault", "error": return .red
        case "debug": return .purple
        case "info": return .blue
        default: return .secondary
        }
    }

    private func startLocal() {
        guard streamToken == nil, !busy, scenePhase == .active else { return }
        do {
            var options = localOptions
            options.pid = options.scope == .pid ? Int(pidText) : nil
            options.background = false
            try options.validate(remote: false)
            let token = UUID().uuidString
            let response = CPLogStreamStart(try options.nativeArguments(), token)
            if let error = response["error"] as? String { throw NativeFileError(error) }
            rows.removeAll()
            selected = nil
            draft = nil
            source = options.scope.title + " live stream"
            status = "Native stream requested"
            streamToken = token
        } catch { status = "Stream start failed: " + error.localizedDescription }
    }

    private func stopLocal(discard: Bool) {
        guard let token = streamToken else { return }
        streamToken = nil
        let snapshot = CPLogStreamStop(token, discard)
        if discard {
            rows.removeAll()
            status = "Off — local buffer cleared"
        } else {
            applyNative(snapshot)
            status = "Off — " + status
        }
    }

    private func applyNative(_ snapshot: [String: Any]) {
        let records = snapshot["logs"] as? [[String: Any]] ?? []
        rows = records.enumerated().map { index, record in
            let timestamp = record["timestamp"] as? Double ?? 0
            let pid = record["processID"] as? Int ?? 0
            let trace = record["entryTraceID"] as? String ?? ""
            let thread = record["threadID"] as? String ?? ""
            let process = record["process"] as? String ?? ""
            let subsystem = record["subsystem"] as? String ?? ""
            let category = record["category"] as? String ?? ""
            let level = record["level"] as? String ?? ""
            let message = record["eventMessage"] as? String ?? ""
            let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            return ConsoleRow(id: "\(pid)-\(timestamp)-\(trace)-\(thread)-\(index)",
                date: String(format: "%.6f", timestamp),
                source: "\(process) · PID \(pid)", category: "\(subsystem) / \(category)",
                level: level, message: message, nativeJSON: data,
                antoineJSON: AntoineLogDocument.fromNative(record))
        }
        let count = snapshot["returned_entries"] as? Int ?? 0
        let dropped = snapshot["dropped_entries"] as? Int ?? 0
        let evicted = snapshot["evicted_entries"] as? Int ?? 0
        let filtered = snapshot["filtered_entries"] as? Int ?? 0
        status = snapshot["error"] as? String ??
            ((snapshot["stream_started"] as? Bool == true ? "Stream started" : "Stream requested") +
             " · \(count) buffered · \(filtered) filtered · \(dropped) dropped · \(evicted) evicted")
        if !levels.contains(level) { level = "All" }
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let snapshot = try await Task.detached(priority: .utility) {
                try LocalConsoleReader.currentProcess()
            }.value
            guard !Task.isCancelled, visible else { return }
            apply(snapshot, source: "Current process")
        } catch {
            status = "OSLog read failed: " + error.localizedDescription
        }
    }

    private func findCrashReports() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let found = try await Task.detached(priority: .utility) {
                try LocalConsoleReader.crashReports()
            }.value
            guard visible else { return }
            reports = found
            status = found.isEmpty ? "No accessible ContextPort crash reports found." :
                "Found \(found.count) ContextPort crash reports. Tap one to read it."
        } catch {
            reports = []
            status = "Crash report listing failed: " + error.localizedDescription +
                " Use Import or the existing approved folder reader."
        }
    }

    private func importFile(_ url: URL) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let snapshot = try await Task.detached(priority: .utility) {
                try LocalConsoleReader.imported(url)
            }.value
            guard visible else { return }
            apply(snapshot, source: "Imported log")
        } catch { status = "Import failed: " + error.localizedDescription }
    }

    private func apply(_ snapshot: ConsoleSnapshot, source: String) {
        self.source = source
        rows = snapshot.rows
        status = snapshot.status
        if !levels.contains(level) { level = "All" }
    }
}

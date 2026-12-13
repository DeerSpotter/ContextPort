import Foundation
import OSLog
import SwiftUI
import UniformTypeIdentifiers
import UIKit

// Local console modeled on the user-facing workflow of Antoine. Apple's
// supported OSLogStore scope is the current process on iOS. External logs
// and crash reports are imported only through the user's document picker.
private struct ConsoleRow: Identifiable, Sendable {
    let id = UUID()
    let date: String
    let source: String
    let category: String
    let level: String
    let message: String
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
                    message: String(String(decoding: raw, as: UTF8.self).prefix(12_000)))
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
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject private var remoteCapture = DiagnosticCapture.shared
    @AppStorage("device.ai.logCapture") private var allowChatCapture = false
    @State private var live = false
    @State private var source = "Current process"
    @State private var rows: [ConsoleRow] = []
    @State private var status = "Start a capture or import a log."
    @State private var search = ""
    @State private var level = "All"
    @State private var importing = false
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
                Text("Each new app process starts off. Capture reports are held in memory and returned only to the approved chat. Backgrounding ends collection.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Capture") {
                Toggle("Live ContextPort logs", isOn: $live)
                Button("Refresh ContextPort logs") {
                    Task { await refresh() }
                }.disabled(busy)
                Button("Import Antoine log or crash report") {
                    live = false
                    importing = true
                }.disabled(busy)
                Button("Find ContextPort crash reports") {
                    live = false
                    Task { await findCrashReports() }
                }.disabled(busy)
                ForEach(reports, id: \.self) { url in
                    Button(url.lastPathComponent) {
                        live = false
                        Task { await importFile(url) }
                    }.disabled(busy)
                }
                Text(verbatim: status).font(.caption).textSelection(.enabled)
                Text("Live capture reads only this ContextPort process, while this screen is visible. Import system-wide logs from Antoine as files. Nothing is sent automatically.")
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
                                .font(.caption2).foregroundStyle(.secondary)
                            if !row.category.isEmpty { Text(row.category).font(.caption2) }
                            Text(verbatim: row.message).font(.system(.caption, design: .monospaced)).lineLimit(4)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("Diagnostic Console")
        .onAppear { visible = true }
        .onDisappear { visible = false; live = false }
        .onChange(of: allowChatCapture) { if !$0 { remoteCapture.discard(reason: "Off — permission disabled") } }
        .task(id: live && visible && scenePhase == .active) {
            guard live, visible, scenePhase == .active else { return }
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [
            UTType(filenameExtension: "antoinelog") ?? .json,
            UTType(filenameExtension: "ips") ?? .plainText, .json, .plainText, .data
        ]) { result in
            switch result {
            case .success(let url): Task { await importFile(url) }
            case .failure(let error): status = "Import failed: " + error.localizedDescription
            }
        }
        .sheet(item: $selected) { row in
            NavigationStack {
                ScrollView { Text(verbatim: row.text).font(.system(.body, design: .monospaced)).textSelection(.enabled).padding() }
                    .navigationTitle("Log details")
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { selected = nil } } }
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
            live = false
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

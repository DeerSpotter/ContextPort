import Foundation
import SwiftUI

enum NativeProcessExplorer {
    struct Entry: Codable, Identifiable {
        var id: Int { pid }
        let pid: Int
        let parent_pid: Int
        let uid: Int
        let name: String
        let state_code: Int
    }
    struct Report: Codable {
        let backend: String
        let effective_uid: Int
        let self_pid: Int
        let visible_count: Int
        let coverage: String
        let unavailable_fields: [String]
        let self_cpu_seconds: Double?
        let self_peak_rss_bytes: Int64?
        var entries: [Entry]
        var offset: Int? = nil
        var next_offset: Int? = nil
        var eof: Bool? = nil
    }
    static func snapshot() throws -> Report {
        let raw = CPProcessSnapshot()
        if let message = raw["error"] as? String { throw NativeFileError("Process enumeration failed: " + message) }
        return try JSONDecoder().decode(Report.self, from: JSONSerialization.data(withJSONObject: raw))
    }
}

struct NativeProcessExplorerView: View {
    @State private var report: NativeProcessExplorer.Report?
    @State private var failure = ""
    @State private var filter = ""
    @State private var busy = false
    var body: some View {
        List {
            Section("Live process snapshot") {
                Button("Refresh processes") { Task { await refresh() } }.disabled(busy)
                NavigationLink("Service inventory") { NativeServiceInventoryView() }
                NavigationLink("ContextPort dependencies & services") {
                    NativeProcessDependenciesView(pid: Int(ProcessInfo.processInfo.processIdentifier), name: "ContextPort",
                        parent: report?.entries.first { $0.pid == Int(ProcessInfo.processInfo.processIdentifier) }?.parent_pid,
                        children: (report?.entries ?? []).filter { $0.parent_pid == Int(ProcessInfo.processInfo.processIdentifier) }.map { "\($0.name) · PID \($0.pid)" })
                }
                if busy { ProgressView() }
                if !failure.isEmpty { Text(verbatim: failure).foregroundColor(.red).textSelection(.enabled) }
                if let report {
                    Text("\(report.visible_count) visible processes · UID \(report.effective_uid)")
                    Text(report.coverage).font(.caption)
                    Text("Unavailable: " + report.unavailable_fields.joined(separator: ", ")).font(.caption)
                    if let rss = report.self_peak_rss_bytes {
                        Text("ContextPort peak memory: " + ByteCountFormatter.string(fromByteCount: rss, countStyle: .memory))
                    }
                    if let cpu = report.self_cpu_seconds { Text("ContextPort cumulative CPU seconds: " + String(format: "%.2f", cpu)) }
                }
            }
            if let report {
                Section("Processes") {
                    ForEach(report.entries.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) || String($0.pid).contains(filter) }) { item in
                        NavigationLink {
                            NativeProcessDependenciesView(pid: item.pid, name: item.name, parent: item.parent_pid,
                                children: report.entries.filter { $0.parent_pid == item.pid }.map { "\($0.name) · PID \($0.pid)" })
                        } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: item.name).font(.headline)
                                Text("PID \(item.pid) · parent \(item.parent_pid) · UID \(item.uid) · state \(item.state_code)").font(.caption)
                            }
                        }
                    }
                }
            }
        }.navigationTitle("Process Explorer").searchable(text: $filter).task { await refresh() }.refreshable { await refresh() }
    }
    @MainActor private func refresh() async {
        guard !busy else { return }
        busy = true; failure = ""; report = nil
        defer { busy = false }
        do { report = try await Task.detached { try NativeProcessExplorer.snapshot() }.value }
        catch { failure = error.localizedDescription }
    }
}

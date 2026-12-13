import Foundation
import SwiftUI

enum NativeProcessExplorer {
    struct Entry: Codable, Identifiable, Sendable {
        var id: Int { pid }
        let pid: Int
        let parent_pid: Int
        let uid: Int
        let name: String
        let state_code: Int
    }
    struct Report: Codable, Sendable {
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

@MainActor
struct NativeProcessExplorerView: View {
    enum Sort: String, CaseIterable, Identifiable {
        case pid = "PID", name = "Name", cpu = "CPU", memory = "Resident memory", footprint = "Footprint", threads = "Threads"
        var id: String { rawValue }
    }
    @Environment(\.scenePhase) private var scene
    @State private var report: NativeProcessExplorer.Report?
    @State private var failure = ""
    @State private var filter = ""
    @State private var busy = false
    @State private var live = false
    @State private var interval = 3
    @State private var sort: Sort = .pid
    @State private var descending = false
    @State private var metrics: [Int: ProcessResourceReader.Metric] = [:]
    @State private var started: Set<Int> = []
    @State private var disappeared: [NativeProcessExplorer.Entry] = []
    @State private var coverage = ""
    @State private var visible = false

    private var entries: [NativeProcessExplorer.Entry] {
        let rows = (report?.entries ?? []).filter {
            filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) || String($0.pid).contains(filter)
        }
        return rows.sorted { a, b in
            let ma = metrics[a.pid], mb = metrics[b.pid]
            var order: ComparisonResult
            switch sort {
            case .pid: order = compare(Double(a.pid), Double(b.pid))
            case .name: order = a.name.localizedStandardCompare(b.name)
            case .cpu: order = compare(ma?.cpuPercent, mb?.cpuPercent)
            case .memory: order = compare(ma?.resident.map(Double.init), mb?.resident.map(Double.init))
            case .footprint: order = compare(ma?.footprint.map(Double.init), mb?.footprint.map(Double.init))
            case .threads: order = compare(ma?.threads.map(Double.init), mb?.threads.map(Double.init))
            }
            if order == .orderedSame { return a.pid < b.pid }
            return descending ? order == .orderedDescending : order == .orderedAscending
        }
    }

    private func compare(_ a: Double?, _ b: Double?) -> ComparisonResult {
        switch (a,b) {
        case let (a?,b?): return a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
        case (nil,nil): return .orderedSame
        case (nil,_): return descending ? .orderedAscending : .orderedDescending
        case (_,nil): return descending ? .orderedDescending : .orderedAscending
        }
    }

    var body: some View {
        List {
            Section("Live process snapshot") {
                Button("Refresh processes") { Task { await refresh() } }.disabled(busy)
                Toggle("Live resource sampling", isOn: $live)
                Stepper("Refresh every \(interval)s", value: $interval, in: 2...10)
                Picker("Sort by", selection: $sort) {
                    ForEach(Sort.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Descending order", isOn: $descending)
                NavigationLink("Service inventory") { NativeServiceInventoryView() }
                NavigationLink("Installed IPA capabilities") { InstalledCapabilityView() }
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
                    Text(coverage).font(.caption)
                    if let rss = report.self_peak_rss_bytes {
                        Text("ContextPort peak memory: " + ByteCountFormatter.string(fromByteCount: rss, countStyle: .memory))
                    }
                    if let cpu = report.self_cpu_seconds { Text("ContextPort cumulative CPU seconds: " + String(format: "%.2f", cpu)) }
                    Text("CPU uses two samples of the same process identity. Missing metrics are not zero. Process appearance and disappearance are changes in visibility, not guaranteed launch or termination events.").font(.caption)
                }
            }
            if let report {
                Section("Processes") {
                    ForEach(entries) { item in
                        NavigationLink {
                            NativeProcessDependenciesView(pid: item.pid, name: item.name, parent: item.parent_pid,
                                children: report.entries.filter { $0.parent_pid == item.pid }.map { "\($0.name) · PID \($0.pid)" })
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: item.name).font(.headline)
                                Text("PID \(item.pid) · parent \(item.parent_pid) · UID \(item.uid) · state \(item.state_code)").font(.caption)
                                if let m = metrics[item.pid] {
                                    Text("CPU " + (m.cpuPercent.map { String(format: "%.1f%%", $0) } ?? "—") +
                                         " · RSS " + ProcessResourceReader.bytes(m.resident) +
                                         " · Threads " + (m.threads.map { String($0) } ?? "—"))
                                        .font(.caption.monospacedDigit())
                                    if let failure = m.failure { Text(verbatim: failure).font(.caption2).foregroundStyle(.secondary) }
                                } else { Text("Resource sample unavailable").font(.caption2) }
                                if started.contains(item.pid) { Text("Newly visible").font(.caption2).foregroundStyle(.green) }
                            }
                        }
                    }
                }
                if !disappeared.isEmpty {
                    Section("No longer visible since previous refresh") {
                        ForEach(disappeared) { item in Text("\(item.name) · PID \(item.pid)").foregroundStyle(.secondary) }
                    }
                }
            }
        }
        .navigationTitle("Process Explorer")
        .searchable(text: $filter)
        .onAppear { visible = true }
        .onDisappear { visible = false; live = false; metrics = [:]; started = []; disappeared = [] }
        .task { visible = true; await refresh() }
        .refreshable { await refresh() }
        .task(id: live && scene == .active && visible) {
            guard live, scene == .active, visible else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000) } catch { return }
                await refresh()
            }
        }
    }

    private func refresh() async {
        guard !busy, visible, scene == .active else { return }
        busy = true; failure = ""
        defer { busy = false }
        do {
            let previousMetrics = metrics
            let work = Task.detached(priority: .utility) {
                let snapshot = try NativeProcessExplorer.snapshot()
                let batch = ProcessResourceReader.sample(snapshot.entries.map(\.pid), previous: previousMetrics)
                return (snapshot,batch)
            }
            let (snapshot,batch) = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled, visible, scene == .active else { return }
            if let report {
                let prior = Set(report.entries.map(\.pid)), now = Set(snapshot.entries.map(\.pid))
                started = now.subtracting(prior)
                disappeared = report.entries.filter { !now.contains($0.pid) }
                for (pid, metric) in batch.metrics {
                    if let old = metrics[pid]?.identity, let new = metric.identity, old != new { started.insert(pid) }
                }
            }
            report = snapshot
            metrics = batch.metrics
            coverage = "Resource sampling: \(batch.examined) of \(batch.total) processes (two-second scan budget)."
        } catch { failure = error.localizedDescription }
    }
}

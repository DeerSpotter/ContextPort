import Foundation
import SwiftUI

enum ProcessResourceReader {
    struct Metric: Sendable {
        let pid: Int
        let time: Double
        let identity: String?
        let cpuSeconds: Double?
        let resident: UInt64?
        let footprint: UInt64?
        let threads: Int?
        let failure: String?
        let cpuPercent: Double?
        init(raw: [String: Any], previous: Metric? = nil) {
            pid = raw["pid"] as? Int ?? 0
            time = raw["sample_uptime"] as? Double ?? 0
            let usage = raw["usage"] as? [String: Any] ?? [:]
            let task = raw["task"] as? [String: Any] ?? [:]
            identity = (usage["start_token"] as? String).flatMap { $0 == "0" ? nil : $0 }
            if let user = usage["user_ns"] as? UInt64, let system = usage["system_ns"] as? UInt64 {
                cpuSeconds = (Double(user) + Double(system)) / 1_000_000_000
            } else { cpuSeconds = nil }
            resident = usage["resident_bytes"] as? UInt64 ?? task["resident_bytes"] as? UInt64
            footprint = usage["footprint_bytes"] as? UInt64
            threads = task["threads"] as? Int
            failure = raw["usage_error"] as? String ?? raw["task_error"] as? String
            if let previous, let identity, identity == previous.identity,
               let now = cpuSeconds, let before = previous.cpuSeconds,
               time > previous.time, now >= before {
                cpuPercent = (now - before) / (time - previous.time) * 100
            } else { cpuPercent = nil }
        }
    }

    struct Batch: Sendable {
        let metrics: [Int: Metric]
        let examined: Int
        let total: Int
    }

    static func sample(_ pids: [Int], previous: [Int: Metric]) -> Batch {
        var metrics: [Int: Metric] = [:]
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        for pid in pids {
            if Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline { break }
            guard let value = Int32(exactly: pid), value > 0 else { continue }
            metrics[pid] = Metric(raw: CPProcessResources(value, false), previous: previous[pid])
        }
        return Batch(metrics: metrics, examined: metrics.count, total: pids.count)
    }

    static func details(_ pid: Int) throws -> Data {
        guard let nativePID = Int32(exactly: pid), nativePID > 0 else {
            throw NativeFileError("Invalid PID.")
        }
        return try JSONSerialization.data(withJSONObject: CPProcessResources(nativePID, true), options: [.sortedKeys])
    }

    static func bytes(_ value: UInt64?) -> String {
        guard let value else { return "Unavailable" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .memory)
    }
}

@MainActor
struct NativeProcessResourcesView: View {
    let pid: Int
    let name: String
    @Environment(\.scenePhase) private var scene
    @State private var data = Data()
    @State private var metric: ProcessResourceReader.Metric?
    @State private var live = false
    @State private var busy = false
    @State private var failure = ""
    @State private var filter = ""
    @State private var visible = false
    @State private var runtimeData = Data()
    @State private var runtimeBusy = false
    @State private var confirmRuntime = false

    private var report: [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private var runtime: [String: Any] {
        (try? JSONSerialization.jsonObject(with: runtimeData)) as? [String: Any] ?? [:]
    }

    var body: some View {
        List {
            Section("Resource snapshot") {
                Text("\(name) · PID \(pid)").font(.headline)
                Button("Refresh now") { Task { await refresh() } }.disabled(busy)
                Toggle("Live refresh (3 seconds)", isOn: $live)
                if busy { ProgressView() }
                if !failure.isEmpty { Text(verbatim: failure).foregroundStyle(.red).textSelection(.enabled) }
                if let metric {
                    LabeledContent("CPU utilization", value: metric.cpuPercent.map { String(format: "%.1f%%", $0) } ?? "Needs two valid samples")
                    LabeledContent("Resident memory", value: ProcessResourceReader.bytes(metric.resident))
                    LabeledContent("Physical footprint", value: ProcessResourceReader.bytes(metric.footprint))
                    LabeledContent("Thread count", value: metric.threads.map { String($0) } ?? "Unavailable")
                    if let failure = metric.failure { Text(verbatim: failure).font(.caption).foregroundStyle(.secondary) }
                }
                Text("CPU percentage is relative to one CPU core. Values may exceed 100%. PID identity must match between samples.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            dictionarySection("Resource usage counters", values: report["usage"] as? [String: Any], error: report["usage_error"] as? String)
            dictionarySection("Task statistics", values: report["task"] as? [String: Any], error: report["task_error"] as? String)
            recordsSection("Threads", records: report["threads"] as? [[String: Any]], key: "id", error: report["threads_error"] as? String, truncated: report["threads_truncated"] as? Bool)
            recordsSection("Open files & sockets", records: report["descriptors"] as? [[String: Any]], key: "fd", error: report["descriptors_error"] as? String, truncated: report["descriptors_truncated"] as? Bool)
            if let ports = report["ports"] as? [String: Any] {
                recordsSection("Mach ports", records: ports["entries"] as? [[String: Any]], key: "name", error: ports["error"] as? String, truncated: ports["truncated"] as? Bool)
                if let evidence = ports["evidence"] as? String { Text(evidence).font(.caption) }
            }
            Section("OS-authorized runtime metadata") {
                Button("Inspect loaded modules & Mach namespace") { confirmRuntime = true }.disabled(runtimeBusy)
                if runtimeBusy { ProgressView() }
                if let error = runtime["error"] as? String { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
                Text("One selected process; local metadata only. If iOS denies the read-only inspection, the actual error is shown.").font(.caption)
            }
            if !runtimeData.isEmpty {
                recordsSection("Runtime loaded modules", records: runtime["loaded_images"] as? [[String: Any]], key: "path", error: runtime["loaded_error"] as? String, truncated: runtime["loaded_truncated"] as? Bool)
                recordsSection("Runtime Mach rights", records: runtime["ports"] as? [[String: Any]], key: "name", error: runtime["ports_error"] as? String, truncated: runtime["ports_truncated"] as? Bool)
                Text("Mach names are process-local and cannot be matched numerically across tasks. Rights alone do not prove active communication.").font(.caption)
            }
            Section("Coverage") {
                Text("Only metadata allowed by iOS is read. Foreign port rights, socket endpoints and loaded modules may be unavailable. Per-process network byte counters and launchd service names are not supplied by this reader. No process termination, arbitrary memory inspection, packet capture or permission changes.")
                    .font(.caption)
            }
        }
        .navigationTitle("Process Resources")
        .searchable(text: $filter, prompt: "Filter diagnostic rows")
        .onAppear { visible = true }
        .task { visible = true; await refresh() }
        .task(id: live && scene == .active) {
            guard live, scene == .active else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                await refresh()
            }
        }
        .confirmationDialog("Inspect this process using OS read-only authorization?", isPresented: $confirmRuntime, titleVisibility: .visible) {
            Button("Inspect selected PID") { Task { await inspectRuntime() } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Returns loaded module names and Mach port rights only. No task control or raw kernel addresses. Results stay in this view.") }
        .onDisappear { visible = false; live = false; data = Data(); runtimeData = Data(); metric = nil }
    }

    private func dictionarySection(_ title: String, values: [String: Any]?, error: String?) -> some View {
        Section(title) {
            if let error { Text(verbatim: error).foregroundStyle(.red).font(.caption).textSelection(.enabled) }
            if let values {
                ForEach(values.keys.sorted().filter { matches($0) }, id: \.self) { key in
                    LabeledContent(key.replacingOccurrences(of: "_", with: " "), value: String(describing: values[key] ?? "Unavailable"))
                        .font(.caption)
                }
            } else if error == nil { Text("Not sampled or unavailable.").font(.caption) }
        }
    }
    private func recordsSection(_ title: String, records: [[String: Any]]?, key: String, error: String?, truncated: Bool?) -> some View {
        Section(title) {
            if let error { Text(verbatim: error).foregroundStyle(.red).font(.caption).textSelection(.enabled) }
            if truncated == true { Text("Snapshot reached its enumeration limit.").font(.caption) }
            if let records {
                Text("\(records.count) returned").font(.caption)
                ForEach(Array(records.enumerated()).filter { matches(String(describing: $0.element)) }, id: \.offset) { _, record in
                    DisclosureGroup(String(describing: record[key] ?? "Entry") + " · " + String(describing: record["kind"] ?? record["rights"] ?? record["name"] ?? "")) {
                        ForEach(record.keys.sorted(), id: \.self) { field in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(field).font(.caption2).foregroundStyle(.secondary)
                                Text(String(describing: record[field] ?? "")).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                    }
                }
            } else if error == nil { Text("Not sampled or unavailable.").font(.caption) }
        }
    }
    private func matches(_ value: String) -> Bool {
        filter.isEmpty || value.localizedCaseInsensitiveContains(filter)
    }
    private func inspectRuntime() async {
        guard !runtimeBusy, visible, scene == .active, let nativePID = Int32(exactly: pid) else { return }
        runtimeBusy = true
        runtimeData = Data()
        defer { runtimeBusy = false }
        do {
            let result = try await Task.detached(priority: .utility) {
                try JSONSerialization.data(withJSONObject: CPProcessRuntimeMetadata(nativePID), options: [.sortedKeys])
            }.value
            guard visible, scene == .active, !Task.isCancelled else { return }
            runtimeData = result
        } catch { failure = error.localizedDescription }
    }
    private func refresh() async {
        guard !busy, visible, scene == .active else { return }
        busy = true; failure = ""
        defer { busy = false }
        do {
            let result = try await Task.detached(priority: .utility) { try ProcessResourceReader.details(pid) }.value
            guard !Task.isCancelled, visible, scene == .active else { return }
            if let raw = (try JSONSerialization.jsonObject(with: result)) as? [String: Any] {
                if let error = raw["error"] as? String { throw NativeFileError(error) }
                let next = ProcessResourceReader.Metric(raw: raw, previous: metric)
                if let old = metric?.identity, let new = next.identity, old != new {
                    data = Data(); runtimeData = Data(); metric = nil; live = false
                    throw NativeFileError("PID was reused by another process. Return to the process list and select it again.")
                }
                metric = next
                data = result
            }
        } catch { failure = error.localizedDescription }
    }
}

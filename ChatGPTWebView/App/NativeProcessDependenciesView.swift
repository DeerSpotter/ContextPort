import Foundation
import SwiftUI

private struct ProcessDependencyReport: Decodable, Sendable {
    struct Image: Decodable, Sendable {
        let path: String
        let kind: String
        let version: String
    }
    struct Linked: Decodable, Sendable {
        let entries: [Image]?
        let truncated: Bool?
        let evidence: String?
        let error: String?
    }
    let executable: String?
    let path_error: String?
    let loaded_images: [String]?
    let loaded_truncated: Bool?
    let loaded_evidence: String?
    let linked: Linked?
    let error: String?
}

private struct ProcessServiceDeclaration: Sendable {
    let bundle: String?
    let modes: [String]
    let taskIdentifiers: [String]
    let error: String?

    static func read(executable: String?) -> Self {
        guard let executable else {
            return Self(bundle: nil, modes: [], taskIdentifiers: [], error: "Executable path unavailable.")
        }
        let parts = URL(fileURLWithPath: executable).pathComponents
        guard let index = parts.lastIndex(where: { $0.hasSuffix(".app") || $0.hasSuffix(".appex") }) else {
            return Self(bundle: nil, modes: [], taskIdentifiers: [], error: "No application or extension bundle in executable path. Daemon relationships are not inferred.")
        }
        let bundle = NSString.path(withComponents: Array(parts.prefix(index + 1)))
        let plist = URL(fileURLWithPath: bundle).appendingPathComponent("Info.plist")
        do {
            let values = try plist.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size <= 256 * 1024 else {
                throw NativeFileError("Bundle metadata is not a bounded regular Info.plist.")
            }
            let handle = try FileHandle(forReadingFrom: plist)
            defer { try? handle.close() }
            guard let bytes = try handle.read(upToCount: 256 * 1024 + 1), bytes.count <= 256 * 1024,
                  let info = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any] else {
                throw NativeFileError("Cannot decode bundle metadata.")
            }
            return Self(bundle: info["CFBundleIdentifier"] as? String,
                        modes: info["UIBackgroundModes"] as? [String] ?? [],
                        taskIdentifiers: info["BGTaskSchedulerPermittedIdentifiers"] as? [String] ?? [], error: nil)
        } catch {
            return Self(bundle: nil, modes: [], taskIdentifiers: [], error: error.localizedDescription)
        }
    }

    static func description(_ mode: String) -> String {
        switch mode {
        case "location": return "Background location updates"
        case "audio": return "Background audio / AirPlay / picture-in-picture"
        case "voip": return "Voice over IP"
        case "fetch": return "Background fetch"
        case "processing": return "Background processing"
        case "remote-notification": return "Background remote notifications"
        case "bluetooth-central": return "Bluetooth central"
        case "bluetooth-peripheral": return "Bluetooth peripheral"
        case "external-accessory": return "External accessory communication"
        case "nearby-interaction": return "Nearby interaction"
        case "push-to-talk": return "Push to Talk"
        default: return mode
        }
    }
}

@MainActor
struct NativeProcessDependenciesView: View {
    let pid: Int
    let name: String
    let parent: Int?
    let children: [String]
    @ObservedObject private var capture = DiagnosticCapture.shared
    @State private var report: ProcessDependencyReport?
    @State private var declarations: ProcessServiceDeclaration?
    @State private var error = ""
    @State private var busy = false
    @State private var filter = ""

    private func matches(_ value: String) -> Bool {
        filter.isEmpty || value.localizedCaseInsensitiveContains(filter)
    }

    var body: some View {
        List {
            Section("Process identity") {
                Text("\(name) · PID \(pid)").font(.headline)
                Button("Refresh dependency evidence") { Task { await refresh() } }.disabled(busy)
                NavigationLink("CPU, memory, threads, open files & ports") {
                    NativeProcessResourcesView(pid: pid, name: name)
                }
                if busy { ProgressView() }
                if !error.isEmpty { Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled) }
                if let report {
                    if let path = report.executable { Text(verbatim: path).font(.caption).textSelection(.enabled) }
                    if let error = report.path_error { Text(verbatim: error).foregroundStyle(.secondary).textSelection(.enabled) }
                }
            }
            Section("Process relationships — observed snapshot") {
                if let parent { Text("Parent PID \(parent)") }
                else { Text("Parent unavailable") }
                if children.isEmpty { Text("No children visible in the selected snapshot.").foregroundStyle(.secondary) }
                ForEach(children, id: \.self) { child in Text(verbatim: child) }
                Text("Parent/child evidence is not proof of an active service subscription or a background assertion.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Background services — declared capabilities") {
                if let declarations {
                    if let bundle = declarations.bundle { Text(verbatim: bundle).font(.caption).textSelection(.enabled) }
                    if let error = declarations.error { Text(verbatim: error).foregroundStyle(.secondary) }
                    else if declarations.modes.isEmpty { Text("No UIBackgroundModes declared in readable bundle metadata.") }
                    ForEach(Array(declarations.modes.enumerated()), id: \.offset) { _, mode in
                        VStack(alignment: .leading) {
                            Text(ProcessServiceDeclaration.description(mode))
                            Text(mode + " · declared, not verified active").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(Array(declarations.taskIdentifiers.enumerated()), id: \.offset) { _, identifier in
                        Text(verbatim: identifier).font(.caption.monospaced())
                    }
                } else { Text("No declaration snapshot yet.") }
                Text("A declared mode is not permission, current activity, or evidence of keepalive abuse.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Active service evidence") {
                if pid == Int(ProcessInfo.processInfo.processIdentifier) {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        VStack(alignment: .leading) {
                            Text(capture.diagnosticBackgroundLeaseActive ? "Diagnostic background lease: held" : "Diagnostic background lease: not held")
                            Text(capture.status).font(.caption)
                        }
                    }
                    Text("This is ContextPort's own instrumented background-task lease, not a system-wide assertion list.").font(.caption)
                } else {
                    Text("Foreign-process service assertions and client subscriptions are not observable through this metadata reader.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                NavigationLink("Inspect diagnostic logs for this PID") {
                    LocalDiagnosticConsoleView(initialPID: pid)
                }
                Text("Logs can provide timestamped evidence of an explicitly identified service event. Coincident activity alone is not attribution.").font(.caption)
            }
            if let report {
                Section("Linked libraries / frameworks — executable metadata") {
                    if let linked = report.linked {
                        if let error = linked.error { Text(verbatim: error).foregroundStyle(.red) }
                        if let evidence = linked.evidence { Text(evidence).font(.caption).foregroundStyle(.secondary) }
                        if linked.truncated == true { Text("List truncated at 512 dependencies.") }
                        ForEach(Array((linked.entries ?? []).filter { matches($0.path) }.enumerated()), id: \.offset) { _, image in
                            VStack(alignment: .leading) {
                                Text(verbatim: image.path).font(.caption.monospaced()).textSelection(.enabled)
                                Text("\(image.kind) · Mach-O version \(image.version)").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    } else { Text("Unavailable.") }
                }
                Section("Runtime loaded images") {
                    Text(report.loaded_evidence ?? "Unavailable.").font(.caption).foregroundStyle(.secondary)
                    if report.loaded_truncated == true { Text("Image snapshot limited to 2,048 entries.") }
                    ForEach(Array((report.loaded_images ?? []).filter(matches).enumerated()), id: \.offset) { _, path in
                        Text(verbatim: path).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
            Section("CocoaPods / packages") {
                Text("Dynamic frameworks may be identifiable by name. Statically linked pods and exact dependency versions cannot be reconstructed from a running executable. No package-manager provenance is inferred.")
                    .font(.caption)
            }
        }
        .navigationTitle("Dependencies & Services")
        .searchable(text: $filter, prompt: "Filter libraries")
        .task { await refresh() }
    }

    private func refresh() async {
        guard !busy, let nativePID = Int32(exactly: pid) else { return }
        busy = true; error = ""; report = nil; declarations = nil
        defer { busy = false }
        do {
            let result = try await Task.detached(priority: .utility) {
                let raw = CPProcessDependencies(nativePID)
                let report = try JSONDecoder().decode(ProcessDependencyReport.self,
                    from: JSONSerialization.data(withJSONObject: raw))
                return (report, ProcessServiceDeclaration.read(executable: report.executable))
            }.value
            guard !Task.isCancelled else { return }
            report = result.0
            declarations = result.1
            if let detail = result.0.error { error = detail }
        } catch { self.error = error.localizedDescription }
    }
}


private struct ServiceInventory: Sendable {
    struct Item: Identifiable, Sendable {
        let id: Int
        let name: String
        let parent: Int
        let declaration: ProcessServiceDeclaration
    }
    let visible: Int
    let examined: Int
    let unavailable: Int
    let items: [Item]
    let complete: Bool

    static func read() throws -> Self {
        let snapshot = try NativeProcessExplorer.snapshot()
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        var examined = 0, unavailable = 0
        var items: [Item] = []
        for process in snapshot.entries {
            if Task.isCancelled || ProcessInfo.processInfo.systemUptime >= deadline { break }
            guard let pid = Int32(exactly: process.pid) else { continue }
            examined += 1
            let metadata = CPProcessExecutableMetadata(pid)
            let declaration = ProcessServiceDeclaration.read(executable: metadata["executable"] as? String)
            if declaration.error != nil { unavailable += 1; continue }
            if !declaration.modes.isEmpty || !declaration.taskIdentifiers.isEmpty {
                items.append(Item(id: process.pid, name: process.name, parent: process.parent_pid,
                                  declaration: declaration))
            }
        }
        return Self(visible: snapshot.visible_count, examined: examined, unavailable: unavailable,
                    items: items, complete: examined == snapshot.entries.count)
    }
}

@MainActor
struct NativeServiceInventoryView: View {
    @State private var inventory: ServiceInventory?
    @State private var failure = ""
    @State private var busy = false
    @State private var query = ""
    private var modes: [String] {
        Array(Set(inventory?.items.flatMap(\.declaration.modes) ?? [])).sorted()
    }
    var body: some View {
        List {
            Section("Evidence and coverage") {
                Button("Scan visible process service declarations") { Task { await refresh() } }.disabled(busy)
                if busy { ProgressView() }
                if !failure.isEmpty { Text(verbatim: failure).foregroundStyle(.red) }
                if let inventory {
                    Text("\(inventory.examined) of \(inventory.visible) processes examined")
                    Text("\(inventory.unavailable) with unavailable application metadata")
                        .font(.caption)
                    if !inventory.complete { Text("Partial snapshot: scan time limit reached or canceled.").font(.caption) }
                }
                Text("These groups show declared background capabilities, not verified active leases or service abuse. A live log event naming a client can supplement this evidence.").font(.caption)
            }
            if let inventory {
                ForEach(modes, id: \.self) { mode in
                    let items = inventory.items.filter {
                        $0.declaration.modes.contains(mode) &&
                        (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) ||
                         ($0.declaration.bundle ?? "").localizedCaseInsensitiveContains(query) ||
                         mode.localizedCaseInsensitiveContains(query))
                    }
                    if !items.isEmpty {
                        Section(ProcessServiceDeclaration.description(mode)) {
                            ForEach(items) { item in
                                NavigationLink {
                                    LocalDiagnosticConsoleView(initialPID: item.id)
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(verbatim: item.name)
                                        Text("PID \(item.id) · \(item.declaration.bundle ?? "Unknown bundle") · declared")
                                            .font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                Section("Scheduled background task declarations") {
                    ForEach(inventory.items.filter {
                        !$0.declaration.taskIdentifiers.isEmpty &&
                        (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) ||
                         $0.declaration.taskIdentifiers.contains(where: { $0.localizedCaseInsensitiveContains(query) }))
                    }) { item in
                        VStack(alignment: .leading) {
                            Text("\(item.name) · PID \(item.id)")
                            ForEach(Array(item.declaration.taskIdentifiers.enumerated()), id: \.offset) { _, identifier in
                                Text(verbatim: identifier).font(.caption.monospaced())
                            }
                        }
                    }
                }
                if inventory.items.isEmpty {
                    Text("No background service declarations found in the readable application metadata.")
                        .font(.caption)
                }
            }
        }
        .navigationTitle("Service Inventory")
        .searchable(text: $query, prompt: "Filter service or process")
        .refreshable { await refresh() }
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true; failure = ""
        defer { busy = false }
        do {
            let task = Task.detached(priority: .utility) { try ServiceInventory.read() }
            let result = try await withTaskCancellationHandler(operation: {
                try await task.value
            }, onCancel: { task.cancel() })
            guard !Task.isCancelled else { return }
            inventory = result
        } catch { failure = error.localizedDescription }
    }
}

import Foundation
import SwiftUI
import Darwin

// Metadata only, using the actual app identity. Never opens file contents,
// follows symbolic links, elevates privileges, or modifies the filesystem.
enum NativeStorageAnalyzer {
    struct Entry: Codable, Identifiable {
        var id: String { path }
        let path: String
        let size: Int64
        let allocated: Int64?
    }
    struct Failure: Codable {
        let path: String
        let error: String
    }
    struct Report: Codable {
        let root: String
        let backend: String
        let effective_uid: Int
        let scanned_entries: Int
        let regular_files: Int
        let logical_bytes: Int64
        let errors: Int
        let error_examples: [Failure]
        let skipped_symlinks: Int
        let skipped_special: Int
        let complete: Bool
        let stop_reason: String
        let largest_files: [Entry]
    }

    static func scan(root: URL, limit: Int = 25) throws -> Report {
        guard root.isFileURL, (1...50).contains(limit) else { throw NativeFileError("Invalid scan root or result limit.") }
        let folder = root.resolvingSymlinksInPath().standardizedFileURL
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .totalFileAllocatedSizeKey]
        let info = try folder.resourceValues(forKeys: keys)
        guard info.isDirectory == true else { throw NativeFileError("Select a directory.") }
        var failures: [Failure] = []
        var errorCount = 0
        func record(_ url: URL, _ error: Error) {
            errorCount += 1
            if failures.count < 20 {
                failures.append(Failure(path: url.path, error: error.localizedDescription))
            }
        }
        guard let enumeration = fm.enumerator(at: folder, includingPropertiesForKeys: Array(keys), options: [],
            errorHandler: { url, error in record(url, error); return true }) else {
            throw NativeFileError("Cannot enumerate " + folder.path)
        }
        var entries = 0, files = 0, symlinks = 0, special = 0
        var total: Int64 = 0
        var largest: [Entry] = []
        var stop = "finished"
        let deadline = ProcessInfo.processInfo.systemUptime + 45
        while let url = enumeration.nextObject() as? URL {
            if Task.isCancelled { stop = "cancelled"; break }
            if entries >= 250_000 { stop = "entry_limit"; break }
            if ProcessInfo.processInfo.systemUptime >= deadline { stop = "time_limit"; break }
            entries += 1
            // Never enter virtual device or process filesystems.
            if ["/dev", "/proc", "/sys"].contains(url.path) {
                enumeration.skipDescendants(); special += 1; continue
            }
            do {
                let values = try url.resourceValues(forKeys: keys)
                if values.isSymbolicLink == true {
                    symlinks += 1; enumeration.skipDescendants(); continue
                }
                if values.isDirectory == true { continue }
                guard values.isRegularFile == true, let size = values.fileSize, size >= 0 else {
                    special += 1; continue
                }
                files += 1
                let bytes = Int64(size)
                let sum = total.addingReportingOverflow(bytes)
                total = sum.overflow ? Int64.max : sum.partialValue
                if largest.count < limit || bytes > (largest.last?.size ?? 0) {
                    largest.append(Entry(path: url.path, size: bytes, allocated: values.totalFileAllocatedSize.map { Int64($0) }))
                    largest.sort { $0.size == $1.size ? $0.path < $1.path : $0.size > $1.size }
                    if largest.count > limit { largest.removeLast() }
                }
            } catch {
                record(url, error)
                enumeration.skipDescendants()
            }
        }
        return Report(root: folder.path, backend: "in_process_app_permissions", effective_uid: Int(geteuid()),
            scanned_entries: entries, regular_files: files, logical_bytes: total, errors: errorCount,
            error_examples: failures, skipped_symlinks: symlinks, skipped_special: special,
            complete: stop == "finished" && errorCount == 0 && special == 0,
            stop_reason: stop, largest_files: largest)
    }
}

struct NativeStorageAnalyzerView: View {
    @State private var root = "/"
    @State private var report: NativeStorageAnalyzer.Report?
    @State private var error = ""
    @State private var busy = false
    @State private var job: Task<Void, Never>?
    var body: some View {
        Form {
            Section("Device storage") {
                Text("Scan file sizes using ContextPort’s actual app permissions. No file contents are opened. Inaccessible paths are reported; a root scan is not proof of unrestricted access.")
                TextField("Absolute directory", text: $root).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Scan storage") {
                    let location = URL(fileURLWithPath: root, isDirectory: true)
                    busy = true; error = ""; report = nil
                    job = Task { @MainActor in
                        defer { busy = false; job = nil }
                        let scan = Task.detached { try NativeStorageAnalyzer.scan(root: location, limit: 50) }
                        do {
                            report = try await withTaskCancellationHandler(operation: { try await scan.value }, onCancel: { scan.cancel() })
                        } catch { self.error = error.localizedDescription }
                    }
                }.disabled(busy || !root.hasPrefix("/") || root.contains("\0"))
                if busy { ProgressView(); Button("Cancel scan") { job?.cancel() } }
                if !error.isEmpty { Text(verbatim: error).foregroundColor(.red) }
            }
            if let report {
                Section("Coverage") {
                    Text("Entries: \(report.scanned_entries) · Files: \(report.regular_files) · Errors: \(report.errors)")
                    Text("Result: " + report.stop_reason + (report.complete ? " · complete" : " · partial"))
                    Text("Logical bytes: \(report.logical_bytes). Hard links and APFS clones may share storage.")
                    Text("Symlinks skipped: \(report.skipped_symlinks); special entries: \(report.skipped_special)")
                    ForEach(report.error_examples.indices, id: \.self) { index in
                        Text(report.error_examples[index].path + ": " + report.error_examples[index].error).font(.caption)
                    }
                }
                Section("Largest files") {
                    ForEach(report.largest_files) { entry in
                        VStack(alignment: .leading) {
                            Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)).font(.headline)
                            Text(verbatim: entry.path).font(.caption).textSelection(.enabled)
                            NavigationLink("Browse containing folder") {
                                DeviceDirectory(url: URL(fileURLWithPath: entry.path).deletingLastPathComponent())
                            }
                        }
                    }
                }
            }
        }.navigationTitle("Storage Analyzer").onDisappear { job?.cancel() }
    }
}

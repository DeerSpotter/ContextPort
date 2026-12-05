import Darwin
import SwiftUI
import UniformTypeIdentifiers
import CryptoKit

// These preferences govern native actions. Imported Python shares the app process.
struct DevicePermissions: View {
    @AppStorage("device.install") private var install = false
    @AppStorage("device.replace") private var replace = false
    @AppStorage("device.delete") private var delete = false
    @AppStorage("device.python") private var python = false
    @State private var picking = false
    @State private var purpose = ""
    @State private var target = ""
    @State private var staged: URL?
    @State private var digest = ""
    @State private var pending = ""
    @State private var confirm = false
    @State private var status = ""
    @State private var busy = false

    var body: some View {
        Form {
            Section("Ask before each action") {
                Toggle("Open packages in an installer", isOn: $install)
                Toggle("Replace individual files", isOn: $replace)
                Toggle("Delete individual files", isOn: $delete)
                Toggle("Allow trusted Python extensions", isOn: $python)
                Text("Off blocks the corresponding tool. iOS still controls access. Trusted Python runs with all app permissions and can bypass these switches. Fully quit after disabling it to stop running code.")
            }
            Section("Install or update") {
                Button("Choose any package") { choose("package") }.disabled(!install)
                if let staged, purpose == "package", install {
                    Text(staged.lastPathComponent)
                    Text("SHA-256 " + digest).textSelection(.enabled)
                    ShareLink(item: staged) { Label("Choose installer", systemImage: "square.and.arrow.up") }
                }
                Text("Choose a compatible installer and confirm there. Use TrollStore for IPA files or a package manager for DEBs. Sharing alone does not install anything.")
                NavigationLink("Local Updates & Tools") { LocalToolsView() }
            }
            Section("Exact file access") {
                TextField("Absolute destination path", text: $target, axis: .vertical)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Select replacement contents") { choose("replacement") }.disabled(!replace)
                if let staged, purpose == "replacement" {
                    Text(staged.lastPathComponent + " · SHA-256 " + digest).textSelection(.enabled)
                    Button("Review replacement") { review("Replace") }.disabled(!replace || target.isEmpty)
                }
                Button("Review deletion", role: .destructive) { review("Delete") }
                    .disabled(!delete || target.isEmpty)
                Text("Only writable regular files are supported. A private backup is saved before each change. Restore by selecting an exported backup as replacement contents. Deleted files must first be recreated. Never remove installed apps by deleting their files.")
                if let backup { ShareLink(item: backup) { Text("Export last backup") } }
                NavigationLink("All backups") { DeviceBackupList() }
            }
            Section("Uninstall programs") {
                Text("Remove TrollStore apps in TrollStore, jailbreak packages in your package manager, and ordinary apps in iPhone Storage. ContextPort cannot unregister installed programs itself.")
            }
            if busy { ProgressView() }
            if !status.isEmpty { Text(verbatim: status).textSelection(.enabled) }
        }
        .disabled(busy)
        .navigationTitle("Device Permissions")
        .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { result in
            do {
                let url = try result.get()
                busy = true
                Task { @MainActor in
                    defer { busy = false }
                    do {
                        let pair = try await Task.detached { try DeviceFiles.stage(url) }.value
                        staged = pair.0
                        digest = pair.1
                        status = ""
                    } catch { status = error.localizedDescription }
                }
            } catch { status = error.localizedDescription }
        }
        .alert(pending + " this exact file?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button(pending, role: .destructive) { apply() }
        } message: {
            Text(target + (pending == "Replace" ? "\nSource SHA-256 " + digest : "") +
                 "\nChanging system files can prevent the device from starting.")
        }
    }

    @AppStorage("device.lastBackup") private var lastBackup = ""
    private var backup: URL? {
        guard !lastBackup.isEmpty, let folder = try? DeviceFiles.backups() else { return nil }
        return folder.appendingPathComponent(lastBackup)
    }

    private func choose(_ kind: String) {
        staged = nil
        purpose = kind
        picking = true
    }

    private func review(_ action: String) { pending = action; confirm = true }

    private func apply() {
        let removing = pending == "Delete"
        guard (removing ? delete : (replace && staged != nil && purpose == "replacement")) else { return }
        let path = target
        let source = removing ? nil : staged
        let hash = digest
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                lastBackup = try await Task.detached {
                    try DeviceFiles.change(path, source, hash)
                }.value
                status = "Completed. Backup: " + lastBackup
            } catch { status = error.localizedDescription }
        }
    }
}

private enum DeviceFiles {
    static let fm = FileManager.default
    static func backups() throws -> URL {
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                              appropriateFor: nil, create: true)
        let folder = base.appendingPathComponent("DeviceBackups", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        while let block = try handle.read(upToCount: 262144), !block.isEmpty { digest.update(data: block) }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func stage(_ url: URL) throws -> (URL, String) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        try fm.copyItem(at: url, to: copy)
        return (copy, try hash(copy))
    }

    static func change(_ path: String, _ source: URL?, _ digest: String) throws -> String {
        let canonical = path.hasPrefix("/var/") ? "/private" + path : path
        let url = URL(fileURLWithPath: canonical)
        let info = try fm.attributesOfItem(atPath: canonical)
        guard let resolved = realpath(canonical, nil) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { free(resolved) }
        guard canonical.hasPrefix("/"), String(cString: resolved) == canonical,
              info[.type] as? FileAttributeType == .typeRegular,
              (info[.referenceCount] as? NSNumber)?.intValue == 1,
              fm.isWritableFile(atPath: canonical),
              !canonical.contains(".app/"), !canonical.contains(".framework/") else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let name = UUID().uuidString + "-" + url.lastPathComponent
        let backup = try backups().appendingPathComponent(name)
        try fm.copyItem(at: url, to: backup)
        if let source {
            let temp = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            try fm.copyItem(at: source, to: temp)
            defer { if fm.fileExists(atPath: temp.path) { try? fm.removeItem(at: temp) } }
            guard try hash(temp) == digest else { throw CocoaError(.fileReadCorruptFile) }
            _ = try fm.replaceItemAt(url, withItemAt: temp)
        } else {
            guard unlink(canonical) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        return name
    }
}

private struct DeviceBackupList: View {
    @State private var files: [URL] = []
    @State private var error = ""
    var body: some View {
        List {
            if !error.isEmpty { Text(error) }
            ForEach(files, id: \.self) { file in
                ShareLink(item: file) { Text(verbatim: file.lastPathComponent) }
            }
        }
        .navigationTitle("Export backups")
        .onAppear {
            do {
                files = try FileManager.default.contentsOfDirectory(at: DeviceFiles.backups(),
                    includingPropertiesForKeys: nil)
            } catch { self.error = error.localizedDescription }
        }
    }
}

import Darwin
import SwiftUI
import UniformTypeIdentifiers
import CryptoKit

enum AIFilePermissions {
    static let operations = ["request_folder", "list_files", "read_file", "request_write", "request_delete"]
    static let customOperations = ["list_tools", "request_tool", "tool_result"]
    static let inspectionOperations = ["inspect_ui"]
    static let cloudOperations = ["cloud_watch_status"]
    static let agentOperations = ["agent_list", "agent_delegate", "agent_status"]
    static let approvalOperations = ["request_approval"]
    static let storageOperations = ["storage_scan"]
    static let processOperations = ["process_list"]
    static let terminalOperations = ["terminal_propose"]
    static let endpointOperations = ["endpoint_list", "endpoint_tools", "endpoint_call"]
    static let logCaptureOperations = ["log_capture_start", "log_capture_stop", "log_capture_status"]

    static func allowsReviewedSudo(defaults: UserDefaults = .standard) -> Bool {
        allows("terminal_propose", defaults: defaults) && defaults.bool(forKey: "device.ai.sudoTerminal")
    }

    static func allows(_ operation: String, defaults: UserDefaults = .standard) -> Bool {
        if operation == "diagnostics" { return true }
        func enabled(_ key: String, _ fallback: Bool) -> Bool {
            (defaults.object(forKey: key) as? Bool) ?? fallback
        }
        guard enabled("device.ai.enabled", true) else { return false }
        switch operation {
        case "request_folder": return enabled("device.ai.approvalPopup", true) && (enabled("device.ai.list", true) || enabled("device.ai.read", true) || enabled("device.ai.write", false))
        case "request_approval": return enabled("device.ai.approvalPopup", true)
        case "storage_scan": return enabled("device.ai.storageScan", true) && enabled("device.ai.approvalPopup", true)
        case "process_list": return enabled("device.ai.processList", true) && enabled("device.ai.approvalPopup", true)
        case "terminal_propose": return enabled("device.ai.terminal", false) && enabled("device.ai.approvalPopup", true) && !defaults.bool(forKey: "device.extensionSafeMode")
        case "endpoint_list", "endpoint_tools", "endpoint_call": return enabled("device.ai.endpoints", false) && enabled("device.ai.approvalPopup", true)
        case "log_capture_start", "log_capture_stop", "log_capture_status": return enabled("device.ai.logCapture", false) && enabled("device.ai.approvalPopup", true)
        case "inspect_ui": return enabled("device.ai.inspectUI", true)
        case "cloud_watch_status": return enabled("device.ai.cloudWatch", true)
        case "agent_list", "agent_delegate", "agent_status": return enabled("device.ai.agents", false)
        case "list_files": return enabled("device.ai.list", true)
        case "read_file": return enabled("device.ai.read", true)
        case "request_write": return enabled("device.ai.write", false)
        case "request_delete": return enabled("device.ai.delete", false) && enabled("device.delete", true)
        case "list_tools", "request_tool", "tool_result":
            return enabled("device.ai.custom", false) && enabled("device.python", true) && !defaults.bool(forKey: "device.extensionSafeMode")
        default: return false
        }
    }
}

struct AIFilePermissionControls: View {
    @ObservedObject private var folders = ChatFolderAccess.shared
    @AppStorage("device.ai.enabled") private var enabled = true
    @AppStorage("device.ai.list") private var list = true
    @AppStorage("device.ai.read") private var read = true
    @AppStorage("device.ai.write") private var write = false
    @AppStorage("device.ai.delete") private var delete = false
    @AppStorage("device.ai.custom") private var custom = false
    @AppStorage("device.ai.inspectUI") private var inspectUI = true
    @AppStorage("device.ai.cloudWatch") private var cloudWatch = true
    @AppStorage("device.ai.approvalPopup") private var approvalPopup = true
    @AppStorage("device.ai.storageScan") private var storageScan = true
    @AppStorage("device.ai.processList") private var processList = true
    @AppStorage("device.ai.endpoints") private var endpoints = false
    @AppStorage("device.ai.logCapture") private var logCapture = false
    @AppStorage("device.ai.terminal") private var terminal = false
    @AppStorage("device.ai.sudoTerminal") private var sudoTerminal = false
    @AppStorage("device.nativeFileGrant") private var grant = Data()
    @AppStorage("device.healthThread") private var thread = ""
    @AppStorage("device.automaticRequests") private var automaticRequests = true

    var body: some View {
        Section("AI file permissions") {
            Toggle("Allow file requests from the active authorized chat", isOn: $enabled)
            Group {
                Toggle("List folders", isOn: $list)
                Toggle("Read files", isOn: $read)
                Toggle("Request text creation or replacement", isOn: $write)
                Toggle("Request single-file deletion", isOn: $delete)
                Toggle("Allow reviewed custom tool requests", isOn: $custom)
                Toggle("Allow reviewed custom endpoint requests", isOn: $endpoints).disabled(!approvalPopup)
                Toggle("Allow reviewed temporary diagnostic captures", isOn: $logCapture).disabled(!approvalPopup)
                Toggle("Allow live UI structure inspection", isOn: $inspectUI)
                Toggle("Allow chat-bound cloud watch results", isOn: $cloudWatch)
                Toggle("Allow general approval requests", isOn: $approvalPopup)
                Toggle("Allow reviewed device storage scans", isOn: $storageScan)
                Toggle("Allow reviewed process snapshots", isOn: $processList)
                Toggle("Allow chat to propose shell commands for local approval", isOn: $terminal)
                Toggle("Allow individually approved sudo commands", isOn: $sudoTerminal).disabled(!terminal || !approvalPopup)
            }.disabled(!enabled)
            Text("Diagnostic capture is always off at launch. Each chat-triggered session requires local approval for source, duration, filters, optional background time and automatic return. Captured reports are held only in memory and discarded after delivery, expiry or revocation.").font(.caption)
            Text("Terminal proposals require exact-command approval. Ordinary commands use app permissions. Optional sudo commands require separate device authentication and OS sudo validation; they can change system files. Approved command output returns to the originating chat.").font(.caption)
            NavigationLink("Sudo Credentials") { SudoCredentialView() }
            Text("Live UI inspection returns current app and ChatGPT control geometry, structural markers and composer state. It does not return message text, draft text, credentials, screenshots or other apps.").font(.caption)
            Text(thread.isEmpty ? "No active saved chat." : "Active authorized chat " + String(thread.split(separator: "|").last ?? ""))
            AutomaticChatAuthorizationControl()
            Text("Switching saved chats automatically selects the new conversation and resets its shared folder to AI Files. Individual operation approvals remain required.")
            Button("Revoke chat and reset shared folder", role: .destructive) {
                ChatHealth.revokeAutomaticRequests()
            }.disabled(!automaticRequests)
            Text("Shared folder " + (ContextPortFileGrant.load(grant)?.name ?? "Documents/AI Files"))
            Text("Chat reads return file contents to the provider. Each change needs approval below. Protected changes require the separate helper switch. Replacement and deletion also require their individual device switches. Local WebDAV and MCP token holders retain read access until you revoke the folder or stop the service.")
            NavigationLink("Review pending file change") { PendingWriteView() }
            NavigationLink("Review custom tool request") { CustomToolReviewView() }
            ForEach(folders.active.keys.sorted(), id: \.self) { ticket in
                if let access = folders.active[ticket], access.grant.conversation == thread {
                    VStack(alignment: .leading) {
                        Text(verbatim: access.grant.name)
                        Text(access.expires, style: .time).font(.caption)
                        Button("Revoke temporary read access", role: .destructive) { folders.revoke(ticket) }
                    }
                }
            }
            .onChange(of: enabled) { if !$0 { folders.clear() } }
            .onChange(of: approvalPopup) { if !$0 { folders.clear() } }
            .onChange(of: logCapture) { if !$0 { DiagnosticCapture.shared.discard(reason: "Off — permission disabled") } }
            NavigationLink("Choose device folder") { BundledFolderPicker() }
            if !grant.isEmpty {
                Button("Return to AI Files", role: .destructive) { grant = Data() }
            }
        }
    }
}

// These preferences govern native actions. Imported Python shares the app process.
struct DevicePermissions: View {
    @AppStorage("device.protectedWrites") private var protectedWrites = false
    @AppStorage("device.editAttributes") private var editAttributes = true
    @AppStorage("device.install") private var install = true
    @AppStorage("device.replace") private var replace = true
    @AppStorage("device.delete") private var delete = true
    @AppStorage("device.python") private var python = true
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
            Section("Protected system writes") {
                Toggle("Use the TrollStore helper for approved changes", isOn: $protectedWrites)
                Text(protectedWrites ? "Enabled. Local file changes use the privileged helper. MCP and WebDAV shared-folder approvals use app permissions; the helper remains separate for explicitly reviewed local changes." : "Off. Changes use app permissions.")
                Text("Changing system files can prevent startup. Existing files are backed up before protected changes. Read-only volumes and iOS protections still apply.")
            }
            AIFilePermissionControls()
            Section("Ask before each action") {
                Toggle("Open packages in an installer", isOn: $install)
                Toggle("Replace individual files", isOn: $replace)
                Toggle("Edit file and folder attributes", isOn: $editAttributes)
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
                NavigationLink("Inspect ownership & permissions") { FilePropertiesView(path: target) }
                    .disabled(!target.hasPrefix("/") || target.utf8.contains(0))
                Button("Select replacement contents") { choose("replacement") }.disabled(!replace)
                if let staged, purpose == "replacement" {
                    Text(staged.lastPathComponent + " · SHA-256 " + digest).textSelection(.enabled)
                    Button("Review replacement") { review("Replace") }.disabled(!replace || target.isEmpty)
                }
                Button("Review deletion", role: .destructive) { review("Delete") }
                    .disabled(!delete || target.isEmpty)
                Text("Only individual regular files are supported. A private backup is saved before each change. Restore by selecting an exported backup as replacement contents. Deleted files must first be recreated. Never remove installed apps by deleting their files.")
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
            Text((protectedWrites ? "Protected helper enabled.\n" : "") + target + (pending == "Replace" ? "\nSource SHA-256 " + digest : "") +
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

enum DeviceFiles {
    static let fm = FileManager.default
    static func backups() throws -> URL {
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                              appropriateFor: nil, create: true)
        let folder = base.appendingPathComponent("DeviceBackups", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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
        let permission = source == nil ? "device.delete" : "device.replace"
        guard (UserDefaults.standard.object(forKey: permission) as? Bool) ?? true else {
            throw NativeFileError("This operation is disabled in Device Permissions.")
        }
        if ReviewedDeviceChange.enabled {
            return try ReviewedDeviceChange.local(path, source: source, digest: digest)
        }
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

struct LocalFileEditor: View {
    let path: String
    @AppStorage("device.replace") private var replace = true
    @AppStorage("device.delete") private var delete = true
    @AppStorage("device.lastBackup") private var backup = ""
    @State private var contents = ""
    @State private var originalHash: String?
    @State private var status = ""
    @State private var deleting = false
    @State private var confirming = false
    @State private var busy = false
    @State private var removed = false

    var body: some View {
        Form {
            Text(verbatim: path).textSelection(.enabled)
            NavigationLink("File properties & permissions") { FilePropertiesView(path: path) }
            Text(ReviewedDeviceChange.enabled ? "Protected helper enabled. A backup is saved before replacement or deletion." : "Local changes use app permissions. A backup is saved before replacement or deletion.")
            if originalHash != nil {
                TextEditor(text: $contents)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 240)
                    .disabled(!replace || removed)
                Button("Review replacement") { deleting = false; confirming = true }
                    .disabled(!replace || removed)
            }
            Button("Review deletion", role: .destructive) { deleting = true; confirming = true }
                .disabled(!delete || removed)
            if !status.isEmpty { Text(verbatim: status) }
        }
        .disabled(busy)
        .navigationTitle("Manage file")
        .task {
            guard originalHash == nil, !removed else { return }
            do {
                let result = try await Task.detached { () throws -> (String, String) in
                    if ReviewedDeviceChange.enabled {
                        let bytes = try ReviewedDeviceChange.readTextBytes(path)
                        guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
                            throw NativeFileError("This file is not UTF-8 text.")
                        }
                        return (text, DeviceFiles.digest(bytes))
                    }
                    let url = URL(fileURLWithPath: path)
                    let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard info.isRegularFile == true, info.isSymbolicLink != true,
                          let size = info.fileSize, size <= 1_048_576 else {
                        throw NativeFileError("Editing supports regular UTF-8 files up to 1 MiB.")
                    }
                    let bytes = try Data(contentsOf: url)
                    guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
                        throw NativeFileError("This file is not UTF-8 text.")
                    }
                    return (text, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
                }.value
                contents = result.0
                originalHash = result.1
            } catch { status = error.localizedDescription }
        }
        .confirmationDialog(deleting ? "Delete this file?" : "Replace this file?", isPresented: $confirming, titleVisibility: .visible) {
            Button(deleting ? "Back up and delete" : "Back up and replace", role: .destructive) { apply() }
        } message: { Text(verbatim: path) }
    }

    private func apply() {
        guard !busy, !removed, (deleting ? delete : replace) else { return }
        busy = true
        let target = path
        let removing = deleting
        let expected = originalHash
        let bytes = Data(contents.utf8)
        Task { @MainActor in
            defer { busy = false }
            do {
                let result = try await Task.detached { () throws -> (String, String?) in
                    if let expected {
                        let current: String
                        if ReviewedDeviceChange.enabled {
                            current = DeviceFiles.digest(try ReviewedDeviceChange.readTextBytes(target))
                        } else {
                            current = try DeviceFiles.hash(URL(fileURLWithPath: target))
                        }
                        guard current == expected else { throw NativeFileError("File changed. Reopen it before continuing.") }
                    }
                    if removing { return (try DeviceFiles.change(target, nil, ""), nil) }
                    guard expected != nil, bytes.count <= 1_048_576 else { throw NativeFileError("Invalid edit size.") }
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    try bytes.write(to: temp, options: .atomic)
                    defer { try? FileManager.default.removeItem(at: temp) }
                    let hash = try DeviceFiles.hash(temp)
                    return (try DeviceFiles.change(target, temp, hash), hash)
                }.value
                backup = result.0
                originalHash = result.1
                removed = removing
                status = removing ? "Deleted. Backup saved." : "Saved. Backup retained."
            } catch { status = error.localizedDescription }
        }
    }
}


// One persistent preference for every authorization surface. The current
// conversation ID is runtime scope, never a second user opt-in.
struct AutomaticChatAuthorizationControl: View {
    @AppStorage("device.automaticRequests") private var automaticRequests = true
    @AppStorage("device.autoStart") private var autoStart = true
    @AppStorage("device.healthThread") private var thread = ""

    var body: some View {
        Toggle("Automatically authorize saved chats", isOn: Binding(
            get: { automaticRequests },
            set: { enabled in
                if enabled {
                    automaticRequests = true
                } else {
                    ChatHealth.revokeAutomaticRequests()
                }
            }))
            .accessibilityIdentifier("persistentAutomaticChatAuthorization")
        if !automaticRequests {
            Label("Automatic chat authorization is off", systemImage: "lock")
                .font(.caption)
        } else if !autoStart {
            Label("Enable automatic startup to run automatic requests", systemImage: "exclamationmark.circle")
                .font(.caption)
        } else if thread.isEmpty {
            Label("Ready — awaiting an eligible saved chat", systemImage: "checkmark.circle")
                .font(.caption)
        } else {
            Label("Automatic authorization enabled", systemImage: "checkmark.circle")
                .font(.caption)
        }
        Text("This setting persists across app restarts and saved ChatGPT conversations. Return to a loaded saved chat to activate its scope automatically. No per-chat authorization button is needed. Temporary chats and dedicated agent targets are not automatically authorized.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

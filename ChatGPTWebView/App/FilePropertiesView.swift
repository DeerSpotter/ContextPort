import Foundation
import SwiftUI
import Darwin

// Local metadata operations only. Never forward these changes through MCP,
// chat requests, WebDAV or the optional elevated helper.
private struct FileMetadata: Equatable {
    let device: dev_t
    let inode: ino_t
    let kind: mode_t
    let mode: UInt16
    let uid: uid_t
    let gid: gid_t
    let size: Int64
    let flags: UInt32
    let modified: Date
    let created: Date
    let accessed: Date
    let links: UInt64
    let changedSeconds: Int
    let changedNanos: Int

    init(_ st: stat) {
        device = st.st_dev
        inode = st.st_ino
        kind = st.st_mode & mode_t(S_IFMT)
        mode = UInt16(st.st_mode & 0o7777)
        uid = st.st_uid
        gid = st.st_gid
        size = Int64(st.st_size)
        flags = st.st_flags
        modified = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))
        created = Date(timeIntervalSince1970: Double(st.st_birthtimespec.tv_sec))
        accessed = Date(timeIntervalSince1970: Double(st.st_atimespec.tv_sec))
        links = UInt64(st.st_nlink)
        changedSeconds = st.st_ctimespec.tv_sec
        changedNanos = st.st_ctimespec.tv_nsec
    }
    static func load(_ path: String) throws -> Self {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw NativeFileError("An absolute file or folder path is required.")
        }
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { throw NativeFileError.posix() }
        return Self(st)
    }
    static func load(fd: Int32) throws -> Self {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else { throw NativeFileError.posix() }
        return Self(st)
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.kind == rhs.kind &&
        lhs.mode == rhs.mode && lhs.uid == rhs.uid && lhs.gid == rhs.gid &&
        lhs.size == rhs.size && lhs.flags == rhs.flags && lhs.links == rhs.links &&
        lhs.modified == rhs.modified && lhs.changedSeconds == rhs.changedSeconds &&
        lhs.changedNanos == rhs.changedNanos
    }
    var editable: Bool { kind == mode_t(S_IFREG) || kind == mode_t(S_IFDIR) }
    var typeName: String {
        switch kind {
        case mode_t(S_IFREG): return "Regular file"
        case mode_t(S_IFDIR): return "Directory"
        case mode_t(S_IFLNK): return "Symbolic link"
        case mode_t(S_IFSOCK): return "Socket"
        case mode_t(S_IFIFO): return "Named pipe"
        case mode_t(S_IFCHR): return "Character device"
        case mode_t(S_IFBLK): return "Block device"
        default: return "Other"
        }
    }
    var octal: String { String(format: "%04o", UInt32(mode)) }
    var symbolic: String {
        var chars: [String] = [kind == mode_t(S_IFDIR) ? "d" : kind == mode_t(S_IFLNK) ? "l" : "-"]
        for shift in [6, 3, 0] {
            let bits = (mode >> shift) & 7
            chars.append(bits & 4 != 0 ? "r" : "-")
            chars.append(bits & 2 != 0 ? "w" : "-")
            let special: UInt16 = shift == 6 ? 0o4000 : shift == 3 ? 0o2000 : 0o1000
            if mode & special != 0 {
                chars.append(shift == 0 ? (bits & 1 != 0 ? "t" : "T") : (bits & 1 != 0 ? "s" : "S"))
            } else { chars.append(bits & 1 != 0 ? "x" : "-") }
        }
        return chars.joined()
    }
}

private struct FilePermissionChange {
    let before: FileMetadata
    let mode: UInt16
    let uid: uid_t
    let gid: gid_t
    let flags: UInt32
    // Only user-changeable ordinary flags. Preserve all system flags.
    static let editableFlags: UInt32 = 0x00008007

    func apply(path: String) throws -> String {
        guard UserDefaults.standard.object(forKey: "device.editAttributes") as? Bool ?? true,
              before.editable, path != "/",
              (flags ^ before.flags) & ~Self.editableFlags == 0 else {
            throw NativeFileError("Local attribute editing is disabled or this target is not editable.")
        }
        // Hold the exact object reviewed, reject symlinks and replacement races.
        // O_NONBLOCK avoids waiting if an unexpected special file appears.
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw NativeFileError.posix() }
        defer { Darwin.close(fd) }
        let current = try FileMetadata.load(fd: fd)
        guard current == before, current.editable else {
            throw NativeFileError("File attributes or identity changed. Reload and review again.")
        }
        var completed: [String] = []
        if uid != before.uid || gid != before.gid {
            guard Darwin.fchown(fd, uid, gid) == 0 else { throw NativeFileError.posix() }
            completed.append("ownership")
        }
        if mode != before.mode || !completed.isEmpty {
            // Ownership changes can clear special bits. Apply the explicitly
            // reviewed mode after ownership, then verify the actual result.
            if Darwin.fchmod(fd, mode_t(mode)) != 0 {
                let code = errno
                throw NativeFileError((completed.isEmpty ? "" : "Ownership changed; ") +
                    "chmod failed (errno \(code)): " + NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription)
            }
            completed.append("permissions")
        }
        if flags != before.flags {
            if Darwin.fchflags(fd, flags) != 0 {
                let code = errno
                throw NativeFileError((completed.isEmpty ? "" : completed.joined(separator: ", ") + " changed; ") +
                    "chflags failed (errno \(code)): " + NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription)
            }
            completed.append("flags")
        }
        let after = try FileMetadata.load(fd: fd)
        guard after.mode == mode, after.uid == uid, after.gid == gid, after.flags == flags else {
            throw NativeFileError("The OS did not retain the requested attributes. Actual mode \(after.octal), UID \(after.uid), GID \(after.gid), flags \(String(format: "%08X", after.flags)).")
        }
        return "Verified " + completed.joined(separator: " and ") + ": \(after.octal), UID \(after.uid), GID \(after.gid)."
    }
}

struct FilePropertiesView: View {
    let path: String
    @AppStorage("device.editAttributes") private var enabled = true
    @State private var metadata: FileMetadata?
    @State private var octal = ""
    @State private var owner = ""
    @State private var group = ""
    @State private var flags: UInt32 = 0
    @State private var ownerName = ""
    @State private var groupName = ""
    @State private var status = ""
    @State private var review: FilePermissionChange?
    @State private var confirming = false

    private var proposedMode: UInt16? {
        guard (3...4).contains(octal.count), octal.allSatisfy({ "01234567".contains($0) }) else { return nil }
        return UInt16(octal, radix: 8)
    }
    private var proposal: FilePermissionChange? {
        guard enabled, path != "/", let before = metadata, before.editable,
              let mode = proposedMode, let uid = uid_t(owner), let gid = gid_t(group),
              uid != uid_t.max, gid != gid_t.max,
              mode != before.mode || uid != before.uid || gid != before.gid || flags != before.flags else { return nil }
        return FilePermissionChange(before: before, mode: mode, uid: uid, gid: gid, flags: flags)
    }

    var body: some View {
        Form {
            Section("File information") {
                Text(verbatim: path).textSelection(.enabled)
                if let metadata {
                    LabeledContent("Type", value: metadata.typeName)
                    LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: metadata.size, countStyle: .file))
                    LabeledContent("Modified", value: metadata.modified.formatted())
                    LabeledContent("Created", value: metadata.created.formatted())
                    LabeledContent("Accessed", value: metadata.accessed.formatted())
                    LabeledContent("Hard links", value: String(metadata.links))
                    LabeledContent("Filesystem flags", value: String(format: "0x%08X", metadata.flags))
                    LabeledContent("Effective UID / GID", value: "\(geteuid()) / \(getegid())")
                    NavigationLink("Extended attributes") { ExtendedAttributesView(path: path, expected: metadata) }
                    if metadata.kind == mode_t(S_IFDIR), path != "/" {
                        NavigationLink("Batch permissions & ownership") { BatchFilePermissionsView(path: path, expected: metadata) }
                    }
                    LabeledContent("Owner", value: ownerName.isEmpty ? String(metadata.uid) : "\(ownerName) (\(metadata.uid))")
                    LabeledContent("Group", value: groupName.isEmpty ? String(metadata.gid) : "\(groupName) (\(metadata.gid))")
                    LabeledContent("Permissions", value: metadata.octal + " · " + metadata.symbolic)
                    LabeledContent("Inode", value: String(metadata.inode))
                }
                Button("Reload attributes") { reload() }
            }
            if let metadata, metadata.editable, path != "/" {
                Section("Access permissions") {
                    TextField("Octal mode (e.g. 0755)", text: $octal).keyboardType(.numberPad)
                    HStack {
                        Text("Class").frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(["Read", "Write", "Execute"], id: \.self) { name in
                            Text(name).font(.caption).frame(maxWidth: .infinity)
                        }
                    }
                    permissionRow("Owner", shift: 6)
                    permissionRow("Group", shift: 3)
                    permissionRow("Other", shift: 0)
                    Toggle("Set UID", isOn: bit(0o4000))
                    Toggle("Set GID", isOn: bit(0o2000))
                    Toggle("Sticky bit", isOn: bit(0o1000))
                }.disabled(!enabled)
                Section("Filesystem flags") {
                    Toggle("Do not dump", isOn: flagBit(0x1))
                    Toggle("User immutable", isOn: flagBit(0x2))
                    Toggle("User append-only", isOn: flagBit(0x4))
                    Toggle("Hidden", isOn: flagBit(0x8000))
                    Text("Other filesystem flags remain unchanged. iOS can reject changes to protected files.").font(.caption)
                }.disabled(!enabled)
                Section("Ownership") {
                    TextField("Owner UID", text: $owner).keyboardType(.numberPad)
                    TextField("Group GID", text: $group).keyboardType(.numberPad)
                    Text("Changes use the application's actual OS permissions. Changing ownership or special bits may be rejected. Single-item changes are local. Use Batch permissions & ownership for reviewed directory operations.").font(.caption)
                }.disabled(!enabled)
                Section {
                    Button("Review and apply attributes") {
                        review = proposal
                        confirming = review != nil
                    }.disabled(proposal == nil)
                }
            } else if metadata != nil {
                Text("This item is inspectable only. Links, special files and the filesystem root are not modified.")
                    .font(.caption)
            }
            if !status.isEmpty { Text(verbatim: status).textSelection(.enabled).font(.footnote) }
        }
        .navigationTitle("File Properties")
        .task(id: path) { reload() }
        .confirmationDialog("Change this item's ownership and permissions?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Apply reviewed changes") { apply() }
            Button("Cancel", role: .cancel) { review = nil }
        } message: {
            if let review {
                Text(verbatim: permissionReviewMessage(review))
            }
        }
    }
    // Build plain strings outside SwiftUI's result builder to keep overload
    // resolution bounded and retain every reviewed attribute.
    private func permissionReviewMessage(_ change: FilePermissionChange) -> String {
        let newMode: String = String(format: "%04o", UInt32(change.mode))
        let modeLine: String = "Mode: \(change.before.octal) → \(newMode)"
        let ownerLine: String = "UID: \(change.before.uid) → \(change.uid)"
        let groupLine: String = "GID: \(change.before.gid) → \(change.gid)"
        let flagValues: String = String(format: "%08X → %08X", change.before.flags, change.flags)
        let flagLine: String = "Flags: \(flagValues)"
        let lines: [String] = [path, modeLine, ownerLine, groupLine, flagLine]
        return lines.joined(separator: "\n")
    }

    private func permissionRow(_ title: String, shift: Int) -> some View {
        HStack {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            ForEach([4, 2, 1], id: \.self) { value in
                Toggle("", isOn: bit(UInt16(value << shift)))
                    .labelsHidden().toggleStyle(.switch)
                    .accessibilityLabel(title + " " + (value == 4 ? "read" : value == 2 ? "write" : "execute"))
                    .frame(maxWidth: .infinity)
            }
        }
    }
    private func bit(_ flag: UInt16) -> Binding<Bool> {
        Binding(get: { (proposedMode ?? 0) & flag != 0 }, set: { value in
            guard let mode = proposedMode else { return }
            octal = String(format: "%04o", UInt32(value ? mode | flag : mode & ~flag))
        })
    }
    private func flagBit(_ mask: UInt32) -> Binding<Bool> {
        Binding(get: { flags & mask != 0 }, set: { on in
            flags = on ? flags | mask : flags & ~mask
        })
    }
    private func reload(keepStatus: Bool = false) {
        if !keepStatus { status = "" }
        do {
            let value = try FileMetadata.load(path)
            metadata = value
            octal = value.octal
            owner = String(value.uid)
            group = String(value.gid)
            flags = value.flags
            let attrs = try? FileManager.default.attributesOfItem(atPath: path)
            ownerName = attrs?[.ownerAccountName] as? String ?? ""
            groupName = attrs?[.groupOwnerAccountName] as? String ?? ""
        } catch {
            metadata = nil
            status = (status.isEmpty ? "" : status + "\n") + error.localizedDescription
        }
    }
    private func apply() {
        guard let review, enabled, let current = proposal,
              current.before == review.before, current.mode == review.mode,
              current.uid == review.uid, current.gid == review.gid, current.flags == review.flags else {
            status = "The requested change changed. Review it again."
            return
        }
        self.review = nil
        do { status = try review.apply(path: path) }
        catch { status = error.localizedDescription }
        reload(keepStatus: true)
    }
}

 // Extended attributes use the same reviewed inode, not a symlink target.
 // User-defined values can be changed. OS-managed security metadata is listed
 // but is not altered by this interface.
private struct ExtendedAttributesView: View {
    let path: String
    let expected: FileMetadata
    @AppStorage("device.editAttributes") private var enabled = true
    @State private var names: [String] = []
    @State private var name = ""
    @State private var value = ""
    @State private var original: Data?
    @State private var loaded = false
    @State private var loadedName = ""
    @State private var removing = false
    @State private var reviewing = false
    @State private var status = ""
    @State private var baseline: FileMetadata?
    @State private var request: Edit?
    private struct Edit {
        let name: String
        let before: Data?
        let after: Data?
        let metadata: FileMetadata
    }
    private var editableName: Bool {
        (name.hasPrefix("user.") || name.hasPrefix("com.contextport.")) &&
            name.utf8.count <= 127 && !name.utf8.contains(0)
    }
    var body: some View {
        Form {
            Text(path).textSelection(.enabled)
            Section("Attribute names") {
                ForEach(names, id: \.self) { item in
                    Button(item) { name = item; readValue() }
                }
                if names.isEmpty { Text("No listed attributes.").foregroundStyle(.secondary) }
                Button("Reload") { reload() }
            }
            Section("Inspect or edit") {
                TextField("Attribute name", text: $name)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .onChange(of: name) { next in
                        if next != loadedName { loaded = false; original = nil }
                    }
                Button("Read attribute") { readValue() }
                TextEditor(text: $value).font(.system(.footnote, design: .monospaced))
                    .frame(minHeight: 100).disabled(!loaded || !editableName || !enabled)
                Text("Values are Base64 (including binary attributes). Only user.* and com.contextport.* may be written; system metadata is read-only.").font(.caption)
                Button("Review save") { prepare(remove: false) }
                    .disabled(!enabled || !loaded || !editableName || Data(base64Encoded: value) == nil)
                Button("Review removal", role: .destructive) { prepare(remove: true) }
                    .disabled(!enabled || !loaded || !editableName || original == nil)
            }
            if !status.isEmpty { Text(status).textSelection(.enabled) }
        }
        .navigationTitle("Extended Attributes")
        .task { reload() }
        .confirmationDialog("Apply reviewed attribute change?", isPresented: $reviewing, titleVisibility: .visible) {
            Button(removing ? "Remove attribute" : "Save attribute") { apply() }
            Button("Cancel", role: .cancel) { request = nil }
        } message: {
            if let request {
                Text(verbatim: attributeReviewMessage(request))
            }
        }
    }
    private func attributeReviewMessage(_ edit: Edit) -> String {
        let oldValue: String = edit.before?.base64EncodedString() ?? "(absent)"
        let newValue: String = edit.after?.base64EncodedString() ?? "(remove)"
        let oldLine: String = "Old: \(oldValue)"
        let newLine: String = "New: \(newValue)"
        let lines: [String] = [path, edit.name, oldLine, newLine]
        return lines.joined(separator: "\n")
    }

    private func withFD<T>(_ work: (Int32, FileMetadata) throws -> T) throws -> T {
        guard expected.editable, path != "/" else { throw NativeFileError("Only regular files and directories are supported.") }
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw NativeFileError.posix() }
        defer { Darwin.close(fd) }
        let now = try FileMetadata.load(fd: fd)
        guard now.device == expected.device, now.inode == expected.inode, now.editable else {
            throw NativeFileError("Item identity changed. Reopen properties.")
        }
        return try work(fd, now)
    }
    private func list(_ fd: Int32) throws -> [String] {
        let size = Darwin.flistxattr(fd, nil, 0, 0)
        guard size >= 0 else { throw NativeFileError.posix() }
        guard size <= 65536 else { throw NativeFileError("Attribute list exceeds 64 KiB.") }
        if size == 0 { return [] }
        var bytes = [CChar](repeating: 0, count: size)
        let count = bytes.withUnsafeMutableBufferPointer { Darwin.flistxattr(fd, $0.baseAddress, $0.count, 0) }
        guard count >= 0 else { throw NativeFileError.posix() }
        return bytes.prefix(count).split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }.sorted()
    }
    private func get(_ fd: Int32, _ key: String) throws -> Data? {
        guard !key.isEmpty, key.utf8.count <= 127, !key.utf8.contains(0) else { throw NativeFileError("Invalid attribute name.") }
        let size = Darwin.fgetxattr(fd, key, nil, 0, 0, 0)
        if size < 0 {
            if errno == ENOATTR { return nil }
            throw NativeFileError.posix()
        }
        guard size <= 65536 else { throw NativeFileError("Attribute value exceeds 64 KiB.") }
        if size == 0 { return Data() }
        var bytes = Data(count: size)
        let count = bytes.withUnsafeMutableBytes { Darwin.fgetxattr(fd, key, $0.baseAddress, $0.count, 0, 0) }
        guard count >= 0 else { throw NativeFileError.posix() }
        return Data(bytes.prefix(count))
    }
    private func reload() {
        do { names = try withFD { fd, _ in try list(fd) }; status = "Attribute names loaded." }
        catch { names = []; status = error.localizedDescription }
    }
    private func readValue() {
        loaded = false
        do {
            let result = try withFD { fd, now in (try get(fd, name), now) }
            original = result.0
            baseline = result.1
            value = result.0?.base64EncodedString() ?? ""
            loadedName = name
            loaded = true
            status = result.0 == nil ? "Attribute absent; a user-defined value may be created." : "Value loaded."
        } catch { status = error.localizedDescription }
    }
    private func prepare(remove: Bool) {
        guard enabled, editableName, loaded, let baseline else { return }
        let after = remove ? nil : Data(base64Encoded: value)
        guard remove ? original != nil : (after != nil && after!.count <= 65536) else { status = "Invalid or oversized attribute."; return }
        request = Edit(name: name, before: original, after: after, metadata: baseline)
        removing = remove
        reviewing = true
    }
    private func apply() {
        guard let request, enabled, editableName, name == request.name,
              (removing ? nil : Data(base64Encoded: value)) == request.after else { status = "Review changed."; return }
        self.request = nil
        do {
            try withFD { fd, now in
                guard now == request.metadata, try get(fd, request.name) == request.before else {
                    throw NativeFileError("Attribute or item changed; read it again.")
                }
                let rc: Int32
                if let after = request.after {
                    rc = after.withUnsafeBytes { Darwin.fsetxattr(fd, request.name, $0.baseAddress, $0.count, 0, request.before == nil ? XATTR_CREATE : XATTR_REPLACE) }
                } else {
                    rc = Darwin.fremovexattr(fd, request.name, 0)
                }
                guard rc == 0 else { throw NativeFileError.posix() }
                guard try get(fd, request.name) == request.after else { throw NativeFileError("Attribute read-back did not match.") }
            }
            reload()
            readValue()
            status = "Verified attribute change."
        } catch { status = error.localizedDescription }
    }
}

private struct BatchFilePermissionsView: View {
    let path: String
    let expected: FileMetadata
    @AppStorage("device.editAttributes") private var enabled = true
    @State private var changeMode = true
    @State private var fileMode = "0644"
    @State private var directoryMode = "0755"
    @State private var changeOwner = false
    @State private var owner = ""
    @State private var changeGroup = false
    @State private var group = ""
    @State private var busy = false
    @State private var confirming = false
    @State private var plan: Plan?
    @State private var status = ""
    @State private var results: [String] = []

    private struct Options: Equatable {
        let fileMode: UInt16?
        let directoryMode: UInt16?
        let owner: uid_t?
        let group: gid_t?
    }
    private struct Item: Identifiable {
        let path: String
        let change: FilePermissionChange
        var id: String { path }
    }
    private struct Plan {
        let options: Options
        let items: [Item]
        let skipped: [String]
    }
    private func itemReviewMessage(_ change: FilePermissionChange) -> String {
        let newMode: String = String(format: "%04o", UInt32(change.mode))
        let mode: String = "\(change.before.octal) → \(newMode)"
        let owner: String = "UID \(change.before.uid) → \(change.uid)"
        let group: String = "GID \(change.before.gid) → \(change.gid)"
        let fields: [String] = [mode, owner, group]
        return fields.joined(separator: " · ")
    }

    private static func parseMode(_ text: String) -> UInt16? {
        // Do not apply setuid/setgid/sticky bits across a directory tree.
        guard (3...4).contains(text.count), text.allSatisfy({ "01234567".contains($0) }),
              let mode = UInt16(text, radix: 8), mode <= 0o777 else { return nil }
        return mode
    }
    private var options: Options? {
        guard changeMode || changeOwner || changeGroup else { return nil }
        let f = changeMode ? Self.parseMode(fileMode) : nil
        let d = changeMode ? Self.parseMode(directoryMode) : nil
        let u = changeOwner ? uid_t(owner) : nil
        let g = changeGroup ? gid_t(group) : nil
        guard !changeMode || (f != nil && d != nil),
              !changeOwner || (u != nil && u != uid_t.max),
              !changeGroup || (g != nil && g != gid_t.max) else { return nil }
        return Options(fileMode: f, directoryMode: d, owner: u, group: g)
    }

    var body: some View {
        Form {
            Section("Selected directory") {
                Text(path).textSelection(.enabled)
                Text("Review one bounded tree of accessible files. No links are followed; no filesystem boundaries are crossed. Existing special mode bits and filesystem flags are preserved. Maximum 200 visited items per plan.").font(.caption)
            }
            Section("Requested attributes") {
                Toggle("Change ordinary permissions", isOn: $changeMode)
                if changeMode {
                    TextField("Regular files", text: $fileMode).keyboardType(.numberPad)
                    TextField("Directories", text: $directoryMode).keyboardType(.numberPad)
                }
                Toggle("Change owner UID", isOn: $changeOwner)
                if changeOwner { TextField("UID", text: $owner).keyboardType(.numberPad) }
                Toggle("Change group GID", isOn: $changeGroup)
                if changeGroup { TextField("GID", text: $group).keyboardType(.numberPad) }
                Button("Prepare exact change list") { prepare() }
                    .disabled(!enabled || options == nil || busy)
            }.disabled(busy)
            if let plan {
                Section("Review: \(plan.items.count) changes") {
                    ForEach(plan.items) { item in
                        VStack(alignment: .leading) {
                            Text(item.path).font(.caption).textSelection(.enabled)
                            Text(verbatim: itemReviewMessage(item.change)).font(.caption2)
                        }
                    }
                    if plan.items.isEmpty { Text("No attribute changes needed.") }
                    Button("Review and apply listed items") { confirming = true }
                        .disabled(busy || !enabled || plan.items.isEmpty || plan.options != options)
                }
                if !plan.skipped.isEmpty {
                    Section("Excluded items (\(plan.skipped.count))") {
                        ForEach(Array(plan.skipped.enumerated()), id: \.offset) { item in
                            Text(item.element).font(.caption).textSelection(.enabled)
                        }
                    }
                }
            }
            if busy { ProgressView() }
            if !status.isEmpty { Text(status).textSelection(.enabled) }
            if !results.isEmpty {
                Section("Actual results") {
                    ForEach(Array(results.enumerated()), id: \.offset) { item in
                        Text(item.element).font(.caption).textSelection(.enabled)
                    }
                }
            }
        }
        .navigationTitle("Batch Permissions")
        .onAppear {
            if owner.isEmpty { owner = String(expected.uid) }
            if group.isEmpty { group = String(expected.gid) }
        }
        .confirmationDialog("Apply the reviewed list of \(plan?.items.count ?? 0) changes?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Apply exact list") { apply() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Changes are not atomic across a directory tree. Any denied, changed or failed item will be reported. The local permissions toggle and OS enforcement remain in effect.")
        }
    }

    private func prepare() {
        guard enabled, !busy, let options else { return }
        busy = true
        plan = nil
        results = []
        status = "Inspecting selected directory…"
        let root = path, original = expected
        Task { @MainActor in
            defer { busy = false }
            do {
                let result = try await Task.detached(priority: .utility) {
                    try Self.buildPlan(root: root, expected: original, options: options)
                }.value
                plan = result
                status = "Plan ready; no changes applied."
            } catch { status = error.localizedDescription }
        }
    }

    private static func buildPlan(root: String, expected: FileMetadata, options: Options) throws -> Plan {
        let rootInfo = try FileMetadata.load(root)
        guard root != "/", rootInfo == expected, rootInfo.kind == mode_t(S_IFDIR) else {
            throw NativeFileError("The selected directory changed. Reopen properties.")
        }
        var items: [Item] = []
        var skipped: [String] = []
        var visited = 0
        var enumerationError: String?
        let url = URL(fileURLWithPath: root, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil,
                options: [], errorHandler: { child, error in
                    enumerationError = child.path + ": " + error.localizedDescription
                    return false
                }) else { throw NativeFileError("Cannot enumerate directory.") }
        func inspect(_ child: String, _ info: FileMetadata) throws {
            visited += 1
            guard visited <= 200 else {
                throw NativeFileError("Directory exceeds 200 items. Choose a smaller subfolder.")
            }
            if info.device != rootInfo.device || !info.editable {
                skipped.append(child + ": link, special item or different filesystem")
                enumerator.skipDescendants()
                return
            }
            if info.kind == mode_t(S_IFREG), info.links > 1 {
                skipped.append(child + ": hard-linked file; inspect and edit individually")
                return
            }
            let ordinary = info.kind == mode_t(S_IFDIR) ? options.directoryMode : options.fileMode
            let mode = ordinary.map { (info.mode & 0o7000) | $0 } ?? info.mode
            let uid = options.owner ?? info.uid, gid = options.group ?? info.gid
            if mode != info.mode || uid != info.uid || gid != info.gid {
                items.append(Item(path: child, change: FilePermissionChange(before: info, mode: mode, uid: uid, gid: gid, flags: info.flags)))
            }
        }
        try inspect(root, rootInfo)
        for case let child as URL in enumerator {
            let info = try FileMetadata.load(child.path)
            try inspect(child.path, info)
        }
        if let enumerationError { throw NativeFileError(enumerationError) }
        // Change descendants first, so a directory's new mode does not block
        // access to the already-reviewed items inside it.
        items.sort {
            let left = $0.path.split(separator: "/").count
            let right = $1.path.split(separator: "/").count
            return left == right ? $0.path < $1.path : left > right
        }
        return Plan(options: options, items: items, skipped: skipped)
    }

    private func apply() {
        guard enabled, !busy, let plan, plan.options == options, !plan.items.isEmpty else { return }
        busy = true
        results = []
        status = "Applying reviewed attributes…"
        self.plan = nil
        Task { @MainActor in
            let entries = plan.items
            let output = await Task.detached(priority: .utility) { () -> ([String], Int) in
                var lines: [String] = []
                var verified = 0
                for item in entries {
                    do {
                        let message = try item.change.apply(path: item.path)
                        lines.append(item.path + ": " + message)
                        verified += 1
                    } catch { lines.append(item.path + ": FAILED — " + error.localizedDescription) }
                }
                return (lines, verified)
            }.value
            results = output.0
            status = "\(output.1) of \(entries.count) items verified. \(entries.count - output.1) failed or changed."
            busy = false
        }
    }
}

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
    let modified: Date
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
        modified = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))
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

    func apply(path: String) throws -> String {
        guard UserDefaults.standard.object(forKey: "device.editAttributes") as? Bool ?? true,
              before.editable, path != "/" else {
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
        let after = try FileMetadata.load(fd: fd)
        guard after.mode == mode, after.uid == uid, after.gid == gid else {
            throw NativeFileError("The OS did not retain the requested attributes. Actual mode \(after.octal), UID \(after.uid), GID \(after.gid).")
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
              mode != before.mode || uid != before.uid || gid != before.gid else { return nil }
        return FilePermissionChange(before: before, mode: mode, uid: uid, gid: gid)
    }

    var body: some View {
        Form {
            Section("File information") {
                Text(verbatim: path).textSelection(.enabled)
                if let metadata {
                    LabeledContent("Type", value: metadata.typeName)
                    LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: metadata.size, countStyle: .file))
                    LabeledContent("Modified", value: metadata.modified.formatted())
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
                Section("Ownership") {
                    TextField("Owner UID", text: $owner).keyboardType(.numberPad)
                    TextField("Group GID", text: $group).keyboardType(.numberPad)
                    Text("Changes use the application's actual OS permissions. Changing ownership or special bits may be rejected. No recursive changes or elevated helper are used.").font(.caption)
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
                Text(path + "\nMode: " + review.before.octal + " → " + String(format: "%04o", UInt32(review.mode)) +
                     "\nUID: \(review.before.uid) → \(review.uid)\nGID: \(review.before.gid) → \(review.gid)")
            }
        }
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
    private func reload(keepStatus: Bool = false) {
        if !keepStatus { status = "" }
        do {
            let value = try FileMetadata.load(path)
            metadata = value
            octal = value.octal
            owner = String(value.uid)
            group = String(value.gid)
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
              current.uid == review.uid, current.gid == review.gid else {
            status = "The requested change changed. Review it again."
            return
        }
        self.review = nil
        do { status = try review.apply(path: path) }
        catch { status = error.localizedDescription }
        reload(keepStatus: true)
    }
}

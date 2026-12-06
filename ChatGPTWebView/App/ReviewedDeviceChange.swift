import Darwin
import Foundation

// Invoked only by the local confirmation screens. No network operation can
// select this execution mode or pass a descriptor to the writer.
enum ReviewedDeviceChange {
    static let key = "device.protectedWrites"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }

    static func checkPermission(deleting: Bool, replacing: Bool) throws {
        let defaults = UserDefaults.standard
        guard enabled else { throw NativeFileError("Protected writes are disabled.") }
        if deleting || replacing {
            let permission = deleting ? "device.delete" : "device.replace"
            guard (defaults.object(forKey: permission) as? Bool) ?? true else {
                throw NativeFileError("This change is disabled in Device Permissions.")
            }
        }
    }

    static func apply(root: Int32, relative: String, expected: String?, contents: Data?, stillAllowed: () -> Bool = { true }) throws -> String? {
        let parts = relative.components(separatedBy: "/")
        guard let name = parts.last, !parts.contains(where: {
            $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\0")
        }) else { throw NativeFileError("Invalid destination.") }
        let creating = expected == "new"
        try checkPermission(deleting: contents == nil, replacing: !creating)
        let parent = CPScopedOpen(root, "/" + parts.dropLast().joined(separator: "/"))
        guard parent >= 0 else { throw NativeFileError.posix() }
        defer { Darwin.close(parent) }
        var identity = "new"
        var backupName: String?
        if !creating {
            let source = CPScopedOpen(parent, "/" + name)
            guard source >= 0 else { throw NativeFileError.posix() }
            let input = FileHandle(fileDescriptor: source, closeOnDealloc: true)
            defer { try? input.close() }
            guard let actual = CPFileIdentity(source), expected == nil || actual == expected else {
                throw NativeFileError("The destination changed. Review it again.")
            }
            identity = actual
            let backup = try DeviceFiles.backups().appendingPathComponent(UUID().uuidString + "-" + name)
            let fd = open(backup.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw NativeFileError.posix() }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                while let block = try input.read(upToCount: 262144), !block.isEmpty {
                    try output.write(contentsOf: block)
                }
                try output.synchronize()
                try output.close()
                guard CPFileIdentity(source) == actual else { throw NativeFileError("File changed during backup.") }
            } catch {
                try FileManager.default.removeItem(at: backup)
                throw error
            }
            backupName = backup.lastPathComponent
            UserDefaults.standard.set(backup.lastPathComponent, forKey: "device.lastBackup")
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fd = open(temp.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NativeFileError.posix() }
        let payload = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? payload.close() }
        guard unlink(temp.path) == 0 else { throw NativeFileError.posix() }
        try payload.write(contentsOf: Data((identity + "\n").utf8))
        if let contents { try payload.write(contentsOf: contents) }
        try payload.seek(toOffset: 0)
        try checkPermission(deleting: contents == nil, replacing: !creating)
        guard stillAllowed() else { throw NativeFileError("Permission changed before the protected operation.") }
        let code = CPReviewedChange(parent, name, fd, contents == nil)
        guard code == 0 else {
            throw NativeFileError("Protected change failed (errno \(code)). " +
                NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription)
        }
        return backupName
    }

    static func readTextBytes(_ path: String) throws -> Data {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        let grant = ContextPortFileGrant(conversation: "", name: parent, bookmark: Data(), devicePath: parent)
        return try grant.withDeviceFolder { root in
            let fd = CPScopedOpen(root, "/" + url.lastPathComponent)
            guard fd >= 0 else { throw NativeFileError.posix() }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            guard CPFileIdentity(fd) != nil, try file.seekToEnd() <= 1_048_576 else {
                throw NativeFileError("Editing supports regular UTF-8 files up to 1 MiB.")
            }
            try file.seek(toOffset: 0)
            return try file.readToEnd() ?? Data()
        }
    }

    static func local(_ path: String, source: URL?, digest: String) throws -> String {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw NativeFileError("Expected an absolute path.") }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        let grant = ContextPortFileGrant(conversation: "", name: parent, bookmark: Data(), devicePath: parent)
        let data = try source.map { try Data(contentsOf: $0) }
        if let data, DeviceFiles.digest(data) != digest { throw NativeFileError("Replacement contents changed.") }
        return try grant.withDeviceFolder { root in
            guard let backup = try apply(root: root, relative: url.lastPathComponent, expected: nil, contents: data)
            else { throw NativeFileError("Missing backup.") }
            return backup
        }
    }
}

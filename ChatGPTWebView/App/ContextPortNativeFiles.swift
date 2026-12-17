import Foundation
import Darwin

// In-process filesystem access: the browser and explicit device-folder grants
// use the same app identity. No helper process or privilege escalation.
enum NativeDeviceFilesystem {
    static func list(_ directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    static func canonicalFolder(_ url: URL) throws -> URL {
        guard url.isFileURL else { throw NativeFileError("Choose a local filesystem folder.") }
        let folder = url.resolvingSymlinksInPath().standardizedFileURL
        guard folder.path != "/" else {
            throw NativeFileError("Select a specific folder to share, not the entire filesystem root.")
        }
        return folder
    }

    static func withFolder<T>(_ url: URL, _ work: (Int32) throws -> T) throws -> T {
        let folder = try canonicalFolder(url)
        // Open the selected directory directly, just as the app browser does.
        // Do not enumerate inaccessible ancestors or invoke the privileged reader.
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NativeFileError.posix() }
        defer { Darwin.close(fd) }
        return try work(fd)
    }

    static func rootListingDiagnostic() async -> String {
        do {
            let count = try await Task.detached {
                try list(URL(fileURLWithPath: "/", isDirectory: true)).count
            }.value
            return "passed: app UID \(geteuid()) listed / (\(count) entries); not proof of unrestricted file access"
        } catch {
            return "failed: " + error.localizedDescription
        }
    }
}

// A saved Files bookmark or explicitly approved native folder replaces the default AI Files share for its authorized chat.
struct ContextPortFileGrant: Codable {
    static let key = "device.nativeFileGrant"
    let conversation: String
    let name: String
    let bookmark: Data
    var devicePath: String? = nil

    static func load(_ data: Data) -> Self? {
        try? JSONDecoder().decode(Self.self, from: data)
    }

    static func select(_ url: URL, conversation: String) throws -> Data {
        guard !conversation.isEmpty else { throw NativeFileError("Authorize a saved conversation first.") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw NativeFileError("Select a folder.")
        }
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        return try JSONEncoder().encode(Self(conversation: conversation, name: url.lastPathComponent, bookmark: bookmark))
    }

    static func device(_ url: URL, conversation: String) throws -> Data {
        guard !conversation.isEmpty else { throw NativeFileError("Authorize a saved chat first.") }
        let folder = try NativeDeviceFilesystem.canonicalFolder(url)
        let path = folder.path
        let grant = Self(conversation: conversation, name: path, bookmark: Data(), devicePath: path)
        _ = try NativeDeviceFilesystem.list(folder)
        try grant.withDeviceFolder { _ in () }
        return try JSONEncoder().encode(grant)
    }

    func withDeviceFolder<T>(_ work: (Int32) throws -> T) throws -> T {
        guard let devicePath, devicePath.hasPrefix("/") else { throw NativeFileError("Invalid device folder.") }
        let folder = URL(fileURLWithPath: devicePath, isDirectory: true)
        // A saved canonical path must still refer to the same canonical location.
        guard try NativeDeviceFilesystem.canonicalFolder(folder).path == devicePath else {
            throw NativeFileError("Selected folder path changed. Choose it again.")
        }
        return try NativeDeviceFilesystem.withFolder(folder, work)
    }

    func resolvedFolder() throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale else { throw NativeFileError("Folder grant expired. Select the folder again.") }
        return url
    }

    func withFolder<T>(_ work: (Int32) throws -> T) throws -> T {
        if devicePath != nil { return try withDeviceFolder(work) }
        let url = try resolvedFolder()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let root = url.resolvingSymlinksInPath().path
        let fd = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NativeFileError.posix() }
        defer { Darwin.close(fd) }
        return try work(fd)
    }
}

struct NativeFileError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    static func posix() -> Self {
        let code = errno
        return Self(String(cString: strerror(code)) + " (errno \(code))")
    }
}

enum ContextPortNativeFiles {
    static let listingPageSize = 100
    struct Parameters: Decodable {
        let path: String?
        let offset: Int?
        let limit: Int?
        var text: String? = nil
        var tool: String? = nil
        var request_id: String? = nil
        var agent_id: String? = nil
    }

    struct Result: Encodable {
        let path: String
        var entries: [String]? = nil
        var text: String? = nil
        var base64: String? = nil
        var size: Int64? = nil
        var next_offset: Int? = nil
        var eof: Bool? = nil
    }

    private static func parts(_ path: String, allowRoot: Bool) throws -> [String] {
        if allowRoot && (path == "." || path.isEmpty) { return [] }
        let pieces = path.components(separatedBy: "/")
        guard !path.hasPrefix("/"), path.utf8.count <= 4096,
              !pieces.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\0") })
        else { throw NativeFileError("Use a relative path inside the selected folder; no traversal.") }
        return pieces
    }

    // Walk descriptors rather than trusting a string prefix or following symlinks.
    private static func openRelative(_ root: Int32, _ parts: [String], directory: Bool) throws -> Int32 {
        var current = dup(root)
        guard current >= 0 else { throw NativeFileError.posix() }
        for (index, part) in parts.enumerated() {
            let needsDirectory = directory || index < parts.count - 1
            let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (needsDirectory ? O_DIRECTORY : 0)
            let next = part.withCString { openat(current, $0, flags) }
            if next < 0 {
                let failure = NativeFileError.posix()
                Darwin.close(current)
                throw failure
            }
            Darwin.close(current)
            current = next
        }
        return current
    }

    static func run(_ operation: String, _ args: Parameters, grant: ContextPortFileGrant) throws -> Result {
        let path = args.path ?? "."
        let listing = operation == "list_files"
        guard listing || operation == "read_file" else { throw NativeFileError("Unknown file operation.") }
        let relative = try parts(path, allowRoot: listing)
        let offset = args.offset ?? 0
        let limit = args.limit ?? (listing ? listingPageSize : 8192)
        guard offset >= 0, limit > 0, limit <= (listing ? listingPageSize : 16384) else {
            throw NativeFileError("Invalid offset or limit.")
        }
        return try grant.withFolder { root in
            let fd = try openRelative(root, relative, directory: listing)
            if listing {
                guard let dir = fdopendir(fd) else {
                    let error = NativeFileError.posix()
                    Darwin.close(fd)
                    throw error
                }
                defer { closedir(dir) }
                var names: [String] = []
                while true {
                    errno = 0
                    guard let entry = readdir(dir) else {
                        if errno != 0 { throw NativeFileError.posix() }
                        break
                    }
                    let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                        String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
                    }
                    if name == "." || name == ".." { continue }
                    if entry.pointee.d_type == UInt8(DT_LNK) { continue }
                    names.append(name + (entry.pointee.d_type == UInt8(DT_DIR) ? "/" : ""))
                    guard names.count <= 10000 else { throw NativeFileError("Folder has over 10,000 entries; select a smaller folder.") }
                }
                names.sort()
                let start = min(offset, names.count)
                let end = min(start + limit, names.count)
                return Result(path: path, entries: Array(names[start..<end]), next_offset: end, eof: end == names.count)
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw NativeFileError.posix() }
            guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_nlink == 1 else {
                throw NativeFileError("Only regular single-link files are supported.")
            }
            let size = Int64(info.st_size)
            guard Int64(offset) <= size else { throw NativeFileError("Offset exceeds file size.") }
            try handle.seek(toOffset: UInt64(offset))
            let bytes = try handle.read(upToCount: limit) ?? Data()
            let end = offset + bytes.count
            let text = bytes.contains(0) ? nil : String(data: bytes, encoding: .utf8)
            return Result(path: path, text: text, base64: text == nil ? bytes.base64EncodedString() : nil,
                          size: size, next_offset: end, eof: Int64(end) >= size || bytes.isEmpty)
        }
    }
}

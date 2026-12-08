import Foundation
import CryptoKit
import ZIPFoundation

// Exact, user-supplied Filza beta 6 runtime; no Filza application code or
// privileged helper is copied. No executable is fetched from chat or the web.
enum NativeFishRuntime {
    static let archiveSHA = "f901700dc020fd93a4aaaf4ac9a284c0c3db9044c7d80d00e33d77f9108a8dd8"
    static let fishSHA = "654d7697aa4f3eac2ec0485bc301b7954b9973bd0349bed4221b0463a33b40ee"
    private static let prefix = "Payload/Filza.app/bins/"
    private static let utilities: Set<String> = [
        "fish", "cat", "7zz", "pwd", "sleep", "stty", "unzip", "date", "gzip",
        "xz", "kill", "zip", "dd", "mkdir", "hostname", "rmdir", "mv", "ln",
        "ls", "cp", "sync", "chmod", "tar", "rm", "bzip2", "tee", "split", "du",
        "renice", "xxd", "sed", "tset", "seq", "uname", "wc", "printf", "tail",
        "script", "time", "head", "clear", "killall", "stat", "arch", "cut",
        "xargs", "what", "chflags", "id", "find", "true", "false", "which", "nohup", "w",
        "hostinfo", "vm_stat", "lsmp", "sc_usage", "chown"
    ]
    static func location() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("NativeFish-3.5.1-b6-v2", isDirectory: true)
    }
    private static func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    static func verifiedLocation() throws -> URL {
        // Installer signing can change executable bytes. Packaged sources
        // are verified at packaging; local imports retain the original hash.
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("NativeFish", isDirectory: true),
           FileManager.default.fileExists(atPath: bundled.path) {
            try verifyLayout(bundled)
            return bundled
        }
        let root = try location()
        let executable = root.appendingPathComponent("bin/fish")
        guard FileManager.default.fileExists(atPath: executable.path) else {
            throw NativeFileError("Import your Filza 5.0.1 beta 6 IPA first.")
        }
        guard sha(try Data(contentsOf: executable)) == fishSHA else {
            throw NativeFileError("Installed Fish executable does not match the reviewed IPA.")
        }
        try verifyLayout(root)
        return root
    }
    static func sourceDescription() throws -> String {
        let root = try verifiedLocation()
        return root.path.hasPrefix(Bundle.main.bundlePath + "/") ?
            "Packaged runtime (installed with the app)" : "Locally imported runtime"
    }
    private static func verifyLayout(_ root: URL) throws {
        for relative in ["bin/fish", "share/fish/config.fish", "etc/fish/config.fish",
                         "share/terminfo/78/xterm-256color", "share/licenses/fish-COPYING.txt"] {
            guard FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path) else {
                throw NativeFileError("Fish runtime missing " + relative + ". Import the reviewed IPA or rebuild the packaged runtime.")
            }
        }
    }
    static func install(from url: URL) throws -> URL {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard size == 20691850 else { throw NativeFileError("Expected the reviewed 20,691,850-byte Filza beta 6 IPA.") }
        let bytes = try Data(contentsOf: url)
        guard bytes.count == 20691850, sha(bytes) == archiveSHA else {
            throw NativeFileError("IPA SHA-256 does not match the reviewed Filza beta 6 file.")
        }
        let fm = FileManager.default
        let target = try location()
        if fm.fileExists(atPath: target.path) { return try verifiedLocation() }
        let stage = target.deletingLastPathComponent().appendingPathComponent("NativeFish-import-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let archive = try ZIPFoundation.Archive(data: bytes, accessMode: .read)
        var total: UInt64 = 0
        var seen = Set<String>()
        for entry in archive {
            guard entry.path.hasPrefix(prefix), entry.type == .file else { continue }
            let relative = String(entry.path.dropFirst(prefix.count))
            let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.hasPrefix(".") || $0.contains("\\") }) else { continue }
            let executable = (parts.count == 2 && parts[0] == "bin" && utilities.contains(parts[1])) ||
                (parts.count == 3 && parts[0] == "usr" && ["bin", "sbin"].contains(parts[1]) && utilities.contains(parts[2]))
            let support = relative.hasPrefix("share/fish/") || relative.hasPrefix("etc/fish/") ||
                relative.hasPrefix("share/licenses/") || relative.hasPrefix("share/terminfo/") || relative == "README.txt"
            guard executable || support else { continue }
            guard seen.insert(relative).inserted, entry.uncompressedSize <= 12 * 1024 * 1024,
                  total + entry.uncompressedSize <= 80 * 1024 * 1024 else {
                throw NativeFileError("Unexpected duplicate or oversized runtime entry.")
            }
            total += entry.uncompressedSize
            let destination = stage.appendingPathComponent(relative)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try archive.extract(entry, to: destination)
            try fm.setAttributes([.posixPermissions: NSNumber(value: executable ? 0o755 : 0o644)],
                                 ofItemAtPath: destination.path)
        }
        guard sha(try Data(contentsOf: stage.appendingPathComponent("bin/fish"))) == fishSHA,
              fm.fileExists(atPath: stage.appendingPathComponent("share/fish/config.fish").path) else {
            throw NativeFileError("Required Fish executable or support files are missing.")
        }
        try verifyLayout(stage)
        if let notice = archive["Payload/Filza.app/THIRD_PARTY_NOTICES.md"], notice.type == .file {
            _ = try archive.extract(notice, to: stage.appendingPathComponent("THIRD_PARTY_NOTICES.md"))
        }
        try fm.moveItem(at: stage, to: target)
        return target
    }
}

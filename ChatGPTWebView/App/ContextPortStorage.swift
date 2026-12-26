import Darwin
import Foundation

// Stable per-app paths outside MCM's per-install data container. The roots are
// private to the mobile user and remain stable across IPA and rootless installs.
enum ContextPortStorage {
    private static let rootUser = "/var/mobile"
    private static let originalBundleID = "com.deerspotter.ChatGPTWebView"
    private static let rootlessBundleID = originalBundleID + ".rootless"
    private static let legacyIDs: Set<String> = [originalBundleID, rootlessBundleID]
    private static let migrationFileName = "ContainerMigration-v1.json"
    private static let maximumContainerEntries = 4096
    private static let maximumMigrationNodes = 200_000
    private static let maximumMigrationBytes: Int64 = 64 * 1024 * 1024 * 1024

    static func applicationSupportURL(fileManager _: FileManager = .default) -> URL {
        URL(fileURLWithPath: CPContextPortApplicationSupportPath(), isDirectory: true)
    }

    static func documentsURL(fileManager _: FileManager = .default) -> URL {
        URL(fileURLWithPath: CPContextPortDocumentsPath(), isDirectory: true)
    }

    static func cachesURL(fileManager _: FileManager = .default) -> URL {
        URL(fileURLWithPath: CPContextPortCachesPath(), isDirectory: true)
    }

    static func temporaryURL(fileManager _: FileManager = .default) -> URL {
        URL(fileURLWithPath: CPContextPortTemporaryPath(), isDirectory: true)
    }

    static func applicationSupportDirectory(fileManager: FileManager = .default) throws -> URL {
        let url = applicationSupportURL()
        try preparePrivateDirectory(url, using: fileManager)
        return url
    }

    static func documentsDirectory(fileManager: FileManager = .default) throws -> URL {
        let url = documentsURL()
        try preparePrivateDirectory(url, using: fileManager)
        return url
    }

    static func cachesDirectory(fileManager: FileManager = .default) throws -> URL {
        let url = cachesURL()
        try preparePrivateDirectory(url, using: fileManager)
        return url
    }

    static func bootstrap(fileManager: FileManager = .default) {
        do {
            let support = try applicationSupportDirectory(fileManager: fileManager)
            _ = try documentsDirectory(fileManager: fileManager)
            _ = try? cachesDirectory(fileManager: fileManager)
            let temporary = temporaryURL()
            try? fileManager.createDirectory(
                at: temporary,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            let statusURL = support.appendingPathComponent(migrationFileName)
            if migrationIsComplete(at: statusURL) { return }

            var progress = MigrationProgress()
            var status: [String: Any] = [
                "state": "incomplete",
                "checked_at": ISO8601DateFormatter().string(from: Date()),
                "copied_files": 0,
                "copied_bytes": 0,
                "skipped_existing": 0,
                "skipped_unsupported": 0,
                "preference_keys_imported": 0
            ]
            do {
                let containers = try legacyContainers(using: fileManager)
                status["matched_legacy_containers"] = containers.count
                for container in containers {
                    try mergeIfPresent(
                        container.url.appendingPathComponent("Library/Application Support", isDirectory: true),
                        into: applicationSupportURL(),
                        using: fileManager,
                        progress: &progress
                    )
                    try mergeIfPresent(
                        container.url.appendingPathComponent("Documents", isDirectory: true),
                        into: documentsURL(),
                        using: fileManager,
                        progress: &progress
                    )
                }
                let imported = try importLegacyPreferences(from: containers)
                status["preference_keys_imported"] = imported
                status["copied_files"] = progress.copiedFiles
                status["copied_bytes"] = progress.copiedBytes
                status["skipped_existing"] = progress.skippedExisting
                status["skipped_unsupported"] = progress.skippedUnsupported
                status["state"] = progress.skippedUnsupported == 0
                    ? (containers.isEmpty ? "no_legacy_container_found" : "completed")
                    : "completed_with_skips"
                status["completed_at"] = ISO8601DateFormatter().string(from: Date())
            } catch {
                status["copied_files"] = progress.copiedFiles
                status["copied_bytes"] = progress.copiedBytes
                status["skipped_existing"] = progress.skippedExisting
                status["skipped_unsupported"] = progress.skippedUnsupported
                status["error"] = publicError(error)
            }
            try writeStatus(status, to: statusURL)
        } catch {
            // Keep launching so the installed-capability report can expose the
            // failed storage probe instead of hiding the real device result.
        }
    }

    private static func preparePrivateDirectory(_ url: URL, using fileManager: FileManager) throws {
        try fileManager.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        guard let info = try lstatInfo(url), isDirectory(info.st_mode), info.st_uid == geteuid() else {
            throw StorageFailure.unavailable
        }
        let result = url.path.withCString { Darwin.chmod($0, mode_t(0o700)) }
        guard result == 0 else { throw posixError(errno) }
    }

    private static func migrationIsComplete(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = object["state"] as? String else { return false }
        return ["completed", "completed_with_skips", "no_legacy_container_found"].contains(state)
    }

    private static func writeStatus(_ status: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    private struct LegacyContainer {
        let url: URL
        let bundleID: String
        let modifiedAt: Date
    }

    private struct MigrationProgress {
        var visitedNodes = 0
        var copiedFiles = 0
        var copiedBytes: Int64 = 0
        var skippedExisting = 0
        var skippedUnsupported = 0
    }

    private enum StorageFailure: Error {
        case unavailable
        case containerLimit
        case metadataUnreadable
        case metadataInvalid
        case migrationLimit
    }

    private static func legacyContainers(using fileManager: FileManager) throws -> [LegacyContainer] {
        let parent = URL(fileURLWithPath: rootUser + "/Containers/Data/Application", isDirectory: true)
        guard let parentInfo = try lstatInfo(parent) else { return [] }
        guard isDirectory(parentInfo.st_mode) else { throw StorageFailure.metadataUnreadable }

        let children = try fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        guard children.count <= maximumContainerEntries else { throw StorageFailure.containerLimit }

        var matches: [LegacyContainer] = []
        var unreadableMetadata = 0
        for child in children {
            guard let childInfo = try lstatInfo(child), isDirectory(childInfo.st_mode) else { continue }
            let metadataURL = child.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
            guard let metadataInfo = try lstatInfo(metadataURL) else { continue }
            guard isRegularFile(metadataInfo.st_mode) else { continue }
            let data: Data
            do { data = try Data(contentsOf: metadataURL) }
            catch { unreadableMetadata += 1; continue }
            guard data.count <= 1_048_576,
                  let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                  let metadata = raw as? [String: Any],
                  let bundleID = metadata["MCMMetadataIdentifier"] as? String else {
                unreadableMetadata += 1
                continue
            }
            guard legacyIDs.contains(bundleID) else { continue }
            let attributes = try? fileManager.attributesOfItem(atPath: child.path)
            let modifiedAt = attributes?[.modificationDate] as? Date ?? .distantPast
            matches.append(LegacyContainer(url: child, bundleID: bundleID, modifiedAt: modifiedAt))
        }
        if matches.isEmpty && unreadableMetadata > 0 {
            throw StorageFailure.metadataUnreadable
        }
        return matches.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    private static func mergeIfPresent(
        _ source: URL,
        into destination: URL,
        using fileManager: FileManager,
        progress: inout MigrationProgress
    ) throws {
        guard let sourceInfo = try lstatInfo(source) else { return }
        guard isDirectory(sourceInfo.st_mode) else {
            progress.skippedUnsupported += 1
            return
        }
        try mergeDirectory(source, into: destination, using: fileManager, progress: &progress)
    }

    private static func mergeDirectory(
        _ source: URL,
        into destination: URL,
        using fileManager: FileManager,
        progress: inout MigrationProgress
    ) throws {
        progress.visitedNodes += 1
        guard progress.visitedNodes <= maximumMigrationNodes else { throw StorageFailure.migrationLimit }
        guard let sourceInfo = try lstatInfo(source) else { return }
        guard isDirectory(sourceInfo.st_mode) else {
            progress.skippedUnsupported += 1
            return
        }

        if let destinationInfo = try lstatInfo(destination) {
            guard isDirectory(destinationInfo.st_mode) else {
                progress.skippedExisting += 1
                return
            }
        } else {
            try fileManager.createDirectory(
                at: destination,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        }

        let names = try fileManager.contentsOfDirectory(atPath: source.path).sorted()
        for name in names {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
                progress.skippedUnsupported += 1
                continue
            }
            let sourceChild = source.appendingPathComponent(name, isDirectory: false)
            let destinationChild = destination.appendingPathComponent(name, isDirectory: false)
            guard let info = try lstatInfo(sourceChild) else { continue }
            progress.visitedNodes += 1
            guard progress.visitedNodes <= maximumMigrationNodes else { throw StorageFailure.migrationLimit }

            if isDirectory(info.st_mode) {
                try mergeDirectory(sourceChild, into: destinationChild, using: fileManager, progress: &progress)
            } else if isRegularFile(info.st_mode) {
                try copyRegularFile(sourceChild, to: destinationChild, size: Int64(info.st_size), using: fileManager, progress: &progress)
            } else {
                progress.skippedUnsupported += 1
            }
        }
    }

    private static func copyRegularFile(
        _ source: URL,
        to destination: URL,
        size: Int64,
        using fileManager: FileManager,
        progress: inout MigrationProgress
    ) throws {
        guard size >= 0,
              progress.copiedFiles < 100_000,
              size <= maximumMigrationBytes - progress.copiedBytes else {
            throw StorageFailure.migrationLimit
        }
        if try lstatInfo(destination) != nil {
            progress.skippedExisting += 1
            return
        }

        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".contextport-migration-" + UUID().uuidString)
        defer { try? fileManager.removeItem(at: staging) }
        try fileManager.copyItem(at: source, to: staging)
        if try lstatInfo(destination) != nil {
            progress.skippedExisting += 1
            return
        }
        try fileManager.moveItem(at: staging, to: destination)
        progress.copiedFiles += 1
        progress.copiedBytes += size
    }

    private static func importLegacyPreferences(from containers: [LegacyContainer]) throws -> Int {
        guard let destinationDomain = Bundle.main.bundleIdentifier else { return 0 }
        var destination = UserDefaults.standard.persistentDomain(forName: destinationDomain) ?? [:]
        var imported = 0
        for container in containers {
            let identifiers = Array(Set([container.bundleID, originalBundleID, rootlessBundleID])).sorted()
            for identifier in identifiers {
                let plist = container.url
                    .appendingPathComponent("Library/Preferences", isDirectory: true)
                    .appendingPathComponent(identifier + ".plist")
                guard let info = try lstatInfo(plist) else { continue }
                guard isRegularFile(info.st_mode) else { throw StorageFailure.metadataUnreadable }
                let data: Data
                do { data = try Data(contentsOf: plist) }
                catch { throw StorageFailure.metadataUnreadable }
                guard let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                      let values = raw as? [String: Any] else {
                    throw StorageFailure.metadataInvalid
                }
                for (key, value) in values where destination[key] == nil {
                    destination[key] = value
                    imported += 1
                }
            }
        }
        if imported > 0 {
            UserDefaults.standard.setPersistentDomain(destination, forName: destinationDomain)
        }
        return imported
    }

    private static func lstatInfo(_ url: URL) throws -> stat? {
        var info = stat()
        let result = url.path.withCString { Darwin.lstat($0, &info) }
        if result == 0 { return info }
        let code = errno
        if code == ENOENT { return nil }
        throw posixError(code)
    }

    private static func isDirectory(_ mode: mode_t) -> Bool {
        (mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
    }

    private static func isRegularFile(_ mode: mode_t) -> Bool {
        (mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
    }

    private static func posixError(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    private static func publicError(_ error: Error) -> String {
        if let failure = error as? StorageFailure {
            switch failure {
            case .unavailable: return "The private no-container storage directory could not be prepared."
            case .containerLimit: return "Legacy container search exceeded its safety limit."
            case .metadataUnreadable: return "Legacy app metadata or preferences could not be read."
            case .metadataInvalid: return "Legacy app metadata or preferences were not valid property lists."
            case .migrationLimit: return "Legacy data migration reached its file or size safety limit."
            }
        }
        let value = error as NSError
        return "Legacy data migration failed (domain \(value.domain), code \(value.code))."
    }
}

import Foundation

// Data-only registry: IDs map to native destinations at compile time.
// Configuration cannot grant permission, execute code or introduce new actions.
enum WorkspaceComponent: String, Codable, CaseIterable, Identifiable {
    case files, approvals, customReview, tools, permissions, services, recovery, receipts, providerRules

    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: return "Files"
        case .approvals: return "File approvals"
        case .customReview: return "Tool approvals"
        case .tools: return "Local tools"
        case .permissions: return "Permissions"
        case .services: return "MCP & WebDAV"
        case .recovery: return "Recovery & tests"
        case .receipts: return "Command receipts"
        case .providerRules: return "Provider rules"
        }
    }

    var symbol: String {
        switch self {
        case .files: return "folder"
        case .approvals: return "doc.badge.ellipsis"
        case .customReview: return "checkmark.seal"
        case .tools: return "hammer"
        case .permissions: return "lock.shield"
        case .services: return "externaldrive.connected.to.line.below"
        case .recovery: return "wrench.and.screwdriver"
        case .receipts: return "list.bullet.rectangle"
        case .providerRules: return "slider.horizontal.3"
        }
    }

    var detail: String {
        switch self {
        case .files: return "Browse using app permissions"
        case .approvals: return "Review pending file changes"
        case .customReview: return "Review and release tool results"
        case .tools: return "Manage installed local tools"
        case .permissions: return "Scope and local authorization"
        case .services: return "Connection and share management"
        case .recovery: return "Independent checks and repair"
        case .receipts: return "Durable request history"
        case .providerRules: return "Calibrated provider configuration"
        }
    }
}

enum WorkspaceDensity: String, Codable, CaseIterable, Identifiable {
    case compact, comfortable
    var id: String { rawValue }
}

struct WorkspaceConfiguration: Codable, Equatable {
    var schemaVersion = 1
    var components = WorkspaceComponent.allCases
    var density = WorkspaceDensity.comfortable
    var minimumCardWidth = 160

    static let maxBytes = 32 * 1024

    func validate() throws {
        guard schemaVersion == 1 else { throw WorkspaceConfigError("Unsupported workspace schema version.") }
        guard components.count == WorkspaceComponent.allCases.count,
              Set(components) == Set(WorkspaceComponent.allCases) else {
            throw WorkspaceConfigError("Every registered component must appear exactly once. Reorder components rather than removing them.")
        }
        guard (140...340).contains(minimumCardWidth) else {
            throw WorkspaceConfigError("Minimum card width must be 140–340 points.")
        }
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxBytes else { throw WorkspaceConfigError("Configuration exceeds 32 KB.") }
        let value = try JSONDecoder().decode(Self.self, from: data)
        try value.validate()
        return value
    }

    func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

struct WorkspaceConfigError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct WorkspaceConfigurationStore: Codable, Equatable {
    private(set) var active = WorkspaceConfiguration()
    private(set) var previous: WorkspaceConfiguration?
    private(set) var revision = 0

    static func location() throws -> URL {
#if os(iOS)
        let support = try ContextPortStorage.applicationSupportDirectory()
#else
        // The Foundation-only regression fixture compiles this file on macOS.
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
#endif
        return support.appendingPathComponent("WorkspaceConfiguration-v1.json")
    }

    static func load(from url: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        let info = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = info.fileSize, size <= 2 * WorkspaceConfiguration.maxBytes else {
            throw WorkspaceConfigError("Workspace store exceeds its size limit.")
        }
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        try value.active.validate()
        try value.previous?.validate()
        guard value.revision >= 0, value.revision < Int.max else {
            throw WorkspaceConfigError("Invalid workspace revision.")
        }
        return value
    }

    static func load() throws -> Self { try load(from: location()) }

    // Optimistic revision check. All production writes are serialized on the main actor.
    mutating func replace(_ config: WorkspaceConfiguration, at url: URL) throws {
        try config.validate()
        let disk = try Self.load(from: url)
        guard disk == self, revision < Int.max - 1 else {
            throw WorkspaceConfigError("Workspace changed since it was loaded. Reload before replacing.")
        }
        var next = self
        next.previous = active
        next.active = config
        next.revision += 1
        try JSONEncoder().encode(next).write(to: url, options: .atomic)
        self = next
    }

    mutating func replace(_ config: WorkspaceConfiguration) throws {
        try replace(config, at: Self.location())
    }

    // Explicit recovery only. Preserve unreadable configuration before replacement.
    static func recoverBundled(at url: URL) throws -> URL? {
        var backup: URL?
        if FileManager.default.fileExists(atPath: url.path) {
            let target = url.deletingLastPathComponent().appendingPathComponent("WorkspaceConfiguration-recovery-" + UUID().uuidString + ".json")
            try FileManager.default.copyItem(at: url, to: target)
            backup = target
        }
        try JSONEncoder().encode(Self()).write(to: url, options: .atomic)
        return backup
    }
}

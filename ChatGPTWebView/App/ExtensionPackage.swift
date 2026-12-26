import Foundation
import CryptoKit

struct ExtensionFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// JSON .cpx format, not an executable archive. No user-specified install paths.
struct ExtensionPackage: Codable, Equatable, Identifiable {
    struct Field: Codable, Equatable, Identifiable {
        enum Kind: String, Codable { case text, number, toggle }
        let id: String
        let label: String
        let kind: Kind
        let initial: String
    }
    enum Step: String, Codable, CaseIterable {
        case python, trim, uppercase, runtimeInfo, loadState, saveState, agentRequest
        var detail: String {
            switch self {
            case .python: return "Execute locally trusted package source"
            case .trim: return "Trim whitespace"
            case .uppercase: return "Uppercase text"
            case .runtimeInfo: return "App version and runtime API"
            case .loadState: return "Read this package's private state"
            case .saveState: return "Save this package's private state"
            case .agentRequest: return "Request scoped agent discovery, delegation or status"
            }
        }
    }
    enum Output: String, Codable { case text, table, chart }
    struct Fixture: Codable, Equatable {
        let input: String
        let expected: String
    }

    let schemaVersion: Int
    let apiVersion: Int
    let id: String
    let title: String
    let version: String
    let source: String
    let dependencies: [String: String]
    let fields: [Field]
    let workflow: [Step]
    let output: Output
    let tests: [Fixture]
    let notes: String

    static let maxBytes = 2 * 1024 * 1024
    static let example = Self(schemaVersion: 1, apiVersion: 1, id: "example", title: "Example tool",
        version: "1.0.0", source: "def main(text, progress):\n    progress('Processing')\n    return text.upper()\n",
        dependencies: [:], fields: [], workflow: [.python], output: .text,
        tests: [.init(input: "hello", expected: "HELLO")], notes: "Example; no external dependencies.")

    static func identifier(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z][A-Za-z0-9_]{0,63}$"#, options: .regularExpression) != nil
    }
    static func bounded(_ value: String, _ count: Int) -> Bool {
        value.utf8.count <= count && !value.utf8.contains(0)
    }
    func validate() throws {
        guard schemaVersion == 1, [1, 2].contains(apiVersion), Self.identifier(id),
              apiVersion == 2 || !workflow.contains(.agentRequest),
              !workflow.contains(.agentRequest) || tests.isEmpty,
              version.range(of: #"^[0-9]{1,5}\.[0-9]{1,5}\.[0-9]{1,5}$"#, options: .regularExpression) != nil,
              !title.isEmpty, Self.bounded(title, 120), Self.bounded(notes, 16384),
              Self.bounded(source, 524288), dependencies.count <= 16,
              fields.count <= 24, Set(fields.map(\.id)).count == fields.count,
              !workflow.isEmpty, workflow.count <= 12, tests.count <= 16,
              !workflow.contains(.python) || !source.isEmpty else {
            throw ExtensionFailure("Invalid package identity, API, source, workflow or size.")
        }
        for (name, code) in dependencies {
            guard Self.identifier(name), name != "main", name != "__init__",
                  !code.isEmpty, Self.bounded(code, 131072) else {
                throw ExtensionFailure("Dependencies must be bundled pure-Python module names and source.")
            }
        }
        for field in fields {
            guard Self.identifier(field.id), !field.label.isEmpty, Self.bounded(field.label, 120),
                  Self.bounded(field.initial, 4096) else { throw ExtensionFailure("Invalid field.") }
            try validateValue(field.initial, field: field)
        }
        for fixture in tests {
            guard Self.bounded(fixture.input, 16384), Self.bounded(fixture.expected, 65536) else {
                throw ExtensionFailure("Fixture exceeds input or output limit.")
            }
            _ = try checkedInput(fixture.input)
        }
        guard try encoded().count <= Self.maxBytes else { throw ExtensionFailure("Package exceeds 2 MiB.") }
    }
    private func validateValue(_ value: String, field: Field) throws {
        guard Self.bounded(value, 4096) else { throw ExtensionFailure("Field exceeds 4 KiB: " + field.id) }
        switch field.kind {
        case .text: break
        case .number:
            guard let number = Double(value), number.isFinite else { throw ExtensionFailure("Invalid number: " + field.id) }
        case .toggle:
            guard ["true", "false"].contains(value) else { throw ExtensionFailure("Invalid toggle: " + field.id) }
        }
    }
    func checkedInput(_ input: String) throws -> String {
        guard Self.bounded(input, 16384) else { throw ExtensionFailure("Input exceeds 16 KiB.") }
        if fields.isEmpty { return input }
        let values = try JSONDecoder().decode([String: String].self, from: Data(input.utf8))
        guard Set(values.keys) == Set(fields.map(\.id)) else { throw ExtensionFailure("Input fields do not match manifest.") }
        for field in fields { try validateValue(values[field.id] ?? "", field: field) }
        return input
    }
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try encoder.encode(self)
    }
    var digest: String {
        get throws { SHA256.hash(data: try encoded()).map { String(format: "%02x", $0) }.joined() }
    }
    static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= maxBytes else { throw ExtensionFailure("Package exceeds 2 MiB.") }
        let package = try JSONDecoder().decode(Self.self, from: bytes)
        try package.validate()
        return package
    }
    struct ChartPoint: Codable { let label: String; let value: Double }
    func validateOutput(_ result: String) throws {
        guard Self.bounded(result, 65536) else { throw ExtensionFailure("Result exceeds 64 KiB.") }
        if output == .table {
            let rows = try JSONDecoder().decode([[String]].self, from: Data(result.utf8))
            guard rows.count <= 200, rows.allSatisfy({ $0.count <= 20 }) else { throw ExtensionFailure("Table exceeds 200 rows or 20 columns.") }
        }
        if output == .chart {
            let points = try JSONDecoder().decode([ChartPoint].self, from: Data(result.utf8))
            guard points.count <= 100, points.allSatisfy({ $0.value.isFinite && Self.bounded($0.label, 120) }) else {
                throw ExtensionFailure("Invalid chart output.")
            }
        }
    }
}

// All production mutation occurs on the main actor. State and source survive
// normal IPA replacement. Previous source is retained independently of state.
struct ExtensionLibrary: Codable, Equatable {
    var schemaVersion = 1
    var active: [String: ExtensionPackage] = [:]
    var previous: [String: ExtensionPackage] = [:]
    var state: [String: String] = [:]
    static let maxBytes = 16 * 1024 * 1024

    static func location() throws -> URL {
#if os(iOS)
        let support = try ContextPortStorage.applicationSupportDirectory()
#else
        // The Foundation-only regression fixture compiles this file on macOS.
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
#endif
        return support.appendingPathComponent("ExtensionLibrary-v1.json")
    }
    static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= maxBytes else { throw ExtensionFailure("Library exceeds 16 MiB.") }
        let library = try JSONDecoder().decode(Self.self, from: bytes)
        guard library.schemaVersion == 1, library.active.count <= 32, library.previous.count <= 32 else {
            throw ExtensionFailure("Unsupported library schema or package count.")
        }
        for (key, package) in Array(library.active) + Array(library.previous) {
            guard key == package.id else { throw ExtensionFailure("Package identity mismatch.") }
            try package.validate()
        }
        for (key, value) in library.state {
            guard Self.validStateKey(key), ExtensionPackage.bounded(value, 65536),
                  library.active[key] != nil || library.previous[key] != nil else {
                throw ExtensionFailure("Invalid extension state.")
            }
        }
        return library
    }
    private static func validStateKey(_ key: String) -> Bool { ExtensionPackage.identifier(key) }
    static func load(from url: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
        guard size <= maxBytes else { throw ExtensionFailure("Library exceeds 16 MiB.") }
        return try decode(Data(contentsOf: url))
    }
    static func load() throws -> Self { try load(from: location()) }
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(self)
        _ = try Self.decode(data)
        return data
    }
    func save(to url: URL) throws { try encoded().write(to: url, options: .atomic) }
    func save() throws { try save(to: Self.location()) }
    mutating func replace(_ package: ExtensionPackage) throws {
        try package.validate()
        previous[package.id] = active[package.id]
        active[package.id] = package
    }
    static func backupAndReset() throws -> URL? {
        let url = try location()
        var backup: URL?
        if FileManager.default.fileExists(atPath: url.path) {
            let target = url.deletingLastPathComponent().appendingPathComponent("ExtensionLibrary-recovery-" + UUID().uuidString + ".json")
            try FileManager.default.copyItem(at: url, to: target)
            backup = target
        }
        try Self().save(to: url)
        return backup
    }
}

// A native switch, independent of any installed extension or its data.
enum ExtensionSafety {
    static let key = "device.extensionSafeMode"
    static var active: Bool { UserDefaults.standard.bool(forKey: key) }
    static var permitsPython: Bool {
        !active && ((UserDefaults.standard.object(forKey: "device.python") as? Bool) ?? true)
    }
}

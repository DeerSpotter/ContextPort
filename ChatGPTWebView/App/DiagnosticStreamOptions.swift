import Foundation
import Darwin

// One configuration shared by the local console and reviewed chat captures.
// No arbitrary stream flags, private payload toggles or persistent sessions.
struct DiagnosticStreamOptions: Codable, Sendable {
    enum Scope: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
        case current, pid, device
        var id: String { rawValue }
        var title: String {
            switch self {
            case .current: return "ContextPort"
            case .pid: return "Selected PID"
            case .device: return "Device (OS-visible logs)"
            }
        }
    }
    enum Match: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
        case contains, equals, notContains, notEquals, prefix, suffix
        var id: String { rawValue }
    }
    struct Rule: Codable, Sendable {
        var value: String = ""
        var match: Match = .contains
    }
    var scope: Scope = .current
    var pid: Int? = nil
    var message = Rule()
    var process = Rule()
    var subsystem = Rule()
    var category = Rule()
    var levels: [String] = ["default", "info", "debug", "error", "fault"]
    var includeDebug = true
    var includeInfo = true
    var historical = false
    var background = false
    static let allLevels = ["default", "info", "debug", "error", "fault"]

    // Explicit keys keep the native bridge contract inspectable. Defaults
    // permit partial JSON requests and the prior plain-text filter syntax.
    init() {}
    private enum CodingKeys: String, CodingKey {
        case scope, pid, message, process, subsystem, category, levels
        case includeDebug, includeInfo, historical, background
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scope = try c.decodeIfPresent(Scope.self, forKey: .scope) ?? .current
        pid = try c.decodeIfPresent(Int.self, forKey: .pid)
        message = try c.decodeIfPresent(Rule.self, forKey: .message) ?? Rule()
        process = try c.decodeIfPresent(Rule.self, forKey: .process) ?? Rule()
        subsystem = try c.decodeIfPresent(Rule.self, forKey: .subsystem) ?? Rule()
        category = try c.decodeIfPresent(Rule.self, forKey: .category) ?? Rule()
        levels = try c.decodeIfPresent([String].self, forKey: .levels) ?? Self.allLevels
        includeDebug = try c.decodeIfPresent(Bool.self, forKey: .includeDebug) ?? true
        includeInfo = try c.decodeIfPresent(Bool.self, forKey: .includeInfo) ?? true
        historical = try c.decodeIfPresent(Bool.self, forKey: .historical) ?? false
        background = try c.decodeIfPresent(Bool.self, forKey: .background) ?? false
    }

    static func parse(_ text: String?, remote: Bool) throws -> Self {
        let value = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 4096, !value.utf8.contains(0) else {
            throw NativeFileError("Stream configuration exceeds 4 KiB or contains a NUL.")
        }
        var result = Self()
        if value.hasPrefix("{") {
            let raw = Data(value.utf8)
            guard let object = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  Set(object.keys).isSubset(of: ["scope", "pid", "message", "process", "subsystem", "category",
                    "levels", "includeDebug", "includeInfo", "historical", "background"]) else {
                throw NativeFileError("Unknown diagnostic stream option.")
            }
            for key in ["message", "process", "subsystem", "category"] {
                if let rule = object[key] {
                    guard let dict = rule as? [String: Any], Set(dict.keys) == ["value", "match"] else {
                        throw NativeFileError("Each filter needs value and match.")
                    }
                }
            }
            result = try JSONDecoder().decode(Self.self, from: raw)
        } else {
            result.message.value = value
        }
        try result.validate(remote: remote)
        return result
    }

    func validate(remote: Bool) throws {
        guard [message, process, subsystem, category].allSatisfy({
            $0.value.utf8.count <= 128 && !$0.value.utf8.contains(0)
        }), !levels.isEmpty, Set(levels).isSubset(of: Self.allLevels),
        levels.count == Set(levels).count else {
            throw NativeFileError("Filters must be at most 128 UTF-8 bytes and select valid, unique severity levels.")
        }
        if scope == .pid {
            guard let pid, (1...Int(Int32.max)).contains(pid) else {
                throw NativeFileError("Selected PID must be a positive process ID.")
            }
        } else if pid != nil {
            throw NativeFileError("PID is valid only with scope pid.")
        }
        // A name-scoped diagnostic can catch a process that has not launched
        // yet, or changes PID on restart. Only exact approved process names
        // are eligible for automatic return; unfiltered viewing stays local.
        if remote && scope == .device {
            guard process.match == .equals, !process.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NativeFileError("For a chat-returned device stream, select an exact process name. Unfiltered device-wide viewing is local-only.")
            }
        }
        if remote && scope == .pid && pid != Int(getpid()) {
            guard [message, subsystem, category].contains(where: {
                !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                [.contains, .equals, .prefix, .suffix].contains($0.match)
            }) else {
                throw NativeFileError("A different PID requires a positive message, subsystem or category filter.")
            }
        }
    }

    func nativeArguments() throws -> [String: Any] {
        guard let result = try JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any] else {
            throw NativeFileError("Cannot encode stream options.")
        }
        return result
    }

    func reviewText() throws -> String {
        let data = try JSONEncoder().encode(self)
        let object = try JSONSerialization.jsonObject(with: data)
        return String(decoding: try JSONSerialization.data(withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]), as: UTF8.self)
    }
}

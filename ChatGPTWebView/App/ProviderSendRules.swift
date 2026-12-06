import Foundation

// Data-only provider rules. No downloaded JavaScript, evaluation, or change
// to conversation authorization. The selector is an exact button identity.
struct ProviderSendRules: Codable, Equatable {
    var sendTestID = ""
    var sendButtonID = ""
    var minimumSize = 12
    var waitSeconds = 12

    func validate() throws {
        let valid = { (s: String) in s.isEmpty || s.range(of: #"^[A-Za-z0-9_-]{1,80}$"#, options: .regularExpression) != nil }
        guard valid(sendTestID), valid(sendButtonID),
              sendTestID.isEmpty || sendButtonID.isEmpty,
              (8...40).contains(minimumSize), (2...30).contains(waitSeconds) else {
            throw NSError(domain: "ContextPort.ProviderRules", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Specify at most one simple Send button ID or test ID, size 8–40, wait 2–30 seconds."
            ])
        }
    }

    var javascriptArguments: [String: Any] {
        ["sendTestID": sendTestID, "sendButtonID": sendButtonID, "minimumSize": minimumSize]
    }
}

struct ProviderRuleStore: Codable {
    var active = ProviderSendRules()
    var previous: ProviderSendRules?

    static func location() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true).appendingPathComponent("ProviderSendRules-v1.json")
    }

    static func load(from url: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        try value.active.validate()
        try value.previous?.validate()
        return value
    }

    static func load() throws -> Self { try load(from: location()) }

    mutating func replace(_ rules: ProviderSendRules, at url: URL) throws {
        try rules.validate()
        var next = self
        next.previous = active
        next.active = rules
        try JSONEncoder().encode(next).write(to: url, options: .atomic)
        self = next
    }

    mutating func replace(_ rules: ProviderSendRules) throws {
        try replace(rules, at: Self.location())
    }
}

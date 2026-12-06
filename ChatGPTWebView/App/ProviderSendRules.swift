import Foundation

// Data-only provider rules. No downloaded JavaScript, evaluation, or change
// to conversation authorization. The selector is an exact button identity.
struct ProviderSendRules: Codable, Equatable {
    var sendTestID = ""
    var sendButtonID = ""
    var minimumSize = 12
    var waitSeconds = 12
    // Optional fields preserve decoding of build 559 configurations.
    var sendAriaLabel: String? = nil
    var allowNearbySend: Bool? = nil
    var editorID: String? = nil
    var editorTestID: String? = nil
    var composerContainer: String? = nil
    var conversationMode: String? = nil
    static let conversationModes = ["automatic", "modern", "legacy"]

    static let containerKinds = ["form", "background", "testid", "body", "floating", "layout"]

    func validate() throws {
        let valid = { (s: String) in s.isEmpty || s.range(of: #"^[A-Za-z0-9_-]{1,80}$"#, options: .regularExpression) != nil }
        let label = sendAriaLabel ?? ""
        let labelValid = label.isEmpty || (label.utf8.count <= 80 && label.rangeOfCharacter(from: .controlCharacters) == nil)
        let count = [sendTestID, sendButtonID, label].filter { !$0.isEmpty }.count
        let inputID = editorID ?? "", inputTestID = editorTestID ?? ""
        guard valid(inputID), valid(inputTestID), inputID.isEmpty || inputTestID.isEmpty,
              composerContainer == nil || Self.containerKinds.contains(composerContainer ?? ""),
              conversationMode == nil || Self.conversationModes.contains(conversationMode ?? ""),
              valid(sendTestID), valid(sendButtonID), labelValid, count <= 1,
              allowNearbySend != true || count == 1,
              (8...40).contains(minimumSize), (2...30).contains(waitSeconds) else {
            throw NSError(domain: "ContextPort.ProviderRules", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Specify at most one exact identity each for editor and Send, a supported composer container, size 8–40, wait 2–30 seconds. Nearby matching requires an exact Send identity."
            ])
        }
    }

    var javascriptArguments: [String: Any] {
        ["sendTestID": sendTestID, "sendButtonID": sendButtonID, "minimumSize": minimumSize,
         "sendAriaLabel": sendAriaLabel ?? "", "allowNearbySend": allowNearbySend == true,
         "editorID": editorID ?? "", "editorTestID": editorTestID ?? "",
         "composerContainer": composerContainer ?? "",
         "conversationMode": conversationMode ?? "automatic"]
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

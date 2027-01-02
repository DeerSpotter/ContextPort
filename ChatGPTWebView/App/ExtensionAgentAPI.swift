import Foundation

// API v2 workflow bridge. Python produces data, not executable native calls.
// The same native dispatcher and user approval popup remain authoritative.
@MainActor
enum ExtensionAgentAPI {
    static func invoke(_ input: String, origin: String, requestID: String) throws -> String {
        guard ExtensionSafety.permitsPython, ChatHealth.enabled,
              UserDefaults.standard.string(forKey: ChatHealth.key) == origin,
              !AgentOrchestrator.shared.isDedicatedTarget(origin),
              ExtensionPackage.bounded(input, 65536) else {
            throw ExtensionFailure("Extension agent origin or permissions changed.")
        }
        guard let envelope = try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any],
              Set(envelope.keys) == Set(["operation", "params"]),
              let op = envelope["operation"] as? String, AIFilePermissions.agentOperations.contains(op),
              AIFilePermissions.allows(op), let params = envelope["params"] as? [String: Any] else {
            throw ExtensionFailure("Expected an agent_list, agent_delegate, or agent_status operation with params.")
        }
        let keys = Set(params.keys)
        switch op {
        case "agent_list":
            guard keys.isEmpty else { throw ExtensionFailure("agent_list takes no parameters.") }
        case "agent_delegate":
            guard keys == Set(["agent_id", "text"]), params["agent_id"] is String, params["text"] is String else {
                throw ExtensionFailure("agent_delegate needs agent_id and text.")
            }
        case "agent_status":
            guard keys.isSubset(of: Set(["request_id"])),
                  params["request_id"] == nil || params["request_id"] is String else {
                throw ExtensionFailure("agent_status accepts an optional request_id.")
            }
        default: throw ExtensionFailure("Unknown native agent operation.")
        }
        let data = try JSONSerialization.data(withJSONObject: params)
        let typed = try JSONDecoder().decode(ContextPortNativeFiles.Parameters.self, from: data)
        let result = try AgentOrchestrator.shared.dispatch(op, origin: origin, requestID: requestID, params: typed)
        return String(decoding: result, as: UTF8.self)
    }
}

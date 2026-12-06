import Foundation

// A durable, local-only execution ledger. Persist the claim before execution.
// An interrupted operation is never automatically replayed. A new request ID
// requires an explicit new assistant request. Do not store file contents here.
struct CommandReceiptLedger {
    enum Phase: String, Codable { case claimed, completed, drafted, submitting, delivered }
    struct Receipt: Codable {
        let key: String
        let operation: String
        let timestamp: Date
        var phase: Phase
    }

    let url: URL

    static func deviceLedger() throws -> Self {
        let directory = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
        return Self(url: directory.appendingPathComponent("CommandReceipts-v1.json"))
    }

    func read() throws -> [String: Receipt] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: Receipt].self, from: Data(contentsOf: url))
    }

    private func save(_ entries: [String: Receipt]) throws {
        // Atomic write; corrupted or inaccessible storage fails closed.
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }

    func claim(_ key: String, operation: String) throws -> Bool {
        var entries = try read()
        guard entries[key] == nil else { return false }
        entries[key] = Receipt(key: key, operation: operation, timestamp: Date(), phase: .claimed)
        try save(entries)
        return true
    }

    func advance(_ key: String, to phase: Phase) throws {
        var entries = try read()
        guard var receipt = entries[key] else {
            throw NSError(domain: "ContextPort.CommandLedger", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing durable command receipt."])
        }
        if receipt.phase == .delivered { return }
        receipt.phase = phase
        entries[key] = receipt
        try save(entries)
    }

    static func matchesReport(_ content: String, id: String) -> Bool {
        let lines = content.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        return lines.count >= 3 && lines[0] == "GF_COMPLETE" &&
            lines[1] == "id=" + id && lines[2] == "workspace=contextport"
    }
}

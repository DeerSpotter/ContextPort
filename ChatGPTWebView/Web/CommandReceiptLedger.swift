import Foundation

// A durable, local-only execution ledger. Persist the claim before execution.
// An interrupted operation is never automatically replayed. A new request ID
// requires an explicit new assistant request. A bounded result outbox retains
// only completed reports until delivery is verified. No pending input is stored.
struct CommandReceiptLedger {
    static let didChange = Notification.Name("ContextPortCommandReceiptsDidChange")
    enum Phase: String, Codable {
        case claimed, running, awaitingApproval, completed, drafted, submitting, delivered
    }
    struct Receipt: Codable {
        let key: String
        let operation: String
        let timestamp: Date
        var phase: Phase
        // Optional fields retain compatibility with existing v1 ledgers.
        var fingerprint: String? = nil
        var scope: String? = nil
        var report: String? = nil
        var succeeded: Bool? = nil
        var updated: Date? = nil
    }

    let url: URL

    static func deviceLedger() throws -> Self {
#if os(iOS)
        let directory = try ContextPortStorage.applicationSupportDirectory()
#else
        // The Foundation-only regression fixture compiles this file on macOS.
        let directory = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
#endif
        return Self(url: directory.appendingPathComponent("CommandReceipts-v1.json"))
    }

    func read() throws -> [String: Receipt] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        #if os(iOS)
        let began = PerformanceCounters.now()
        var bytes: Int64 = 0
        var succeeded = false
        defer { PerformanceCounters.record("receipt_ledger_read_decode", since: began, failed: !succeeded, bytes: bytes) }
        #endif
        let data = try Data(contentsOf: url)
        #if os(iOS)
        bytes = Int64(data.count)
        #endif
        let decoded = try JSONDecoder().decode([String: Receipt].self, from: data)
        #if os(iOS)
        succeeded = true
        #endif
        return decoded
    }

    private func save(_ entries: [String: Receipt]) throws {
        // Atomic write; corrupted or inaccessible storage fails closed.
        #if os(iOS)
        let began = PerformanceCounters.now()
        var bytes: Int64 = 0
        var succeeded = false
        defer { PerformanceCounters.record("receipt_ledger_encode_write", since: began, failed: !succeeded, bytes: bytes) }
        #endif
        let data = try JSONEncoder().encode(entries)
        #if os(iOS)
        bytes = Int64(data.count)
        #endif
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        // The outbox can contain explicitly requested file data. Keep it on-device.
        #if os(iOS)
        var local = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try local.setResourceValues(values)
        #endif
        #if os(iOS)
        succeeded = true
        #endif
        NotificationCenter.default.post(name: Self.didChange, object: url)
    }

    func claim(_ key: String, operation: String, fingerprint: String? = nil, scope: String? = nil) throws -> Bool {
        var entries = try read()
        guard entries[key] == nil else { return false }
        entries[key] = Receipt(key: key, operation: operation, timestamp: Date(), phase: .claimed,
                               fingerprint: fingerprint, scope: scope, updated: Date())
        try save(entries)
        return true
    }

    func advance(_ key: String, to phase: Phase, approvedScope: String? = nil) throws {
        var entries = try read()
        guard var receipt = entries[key] else {
            throw NSError(domain: "ContextPort.CommandLedger", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing durable command receipt."])
        }
        if receipt.phase == .delivered { return }
        if let approvedScope { receipt.scope = approvedScope }
        receipt.phase = phase
        receipt.updated = Date()
        if phase == .delivered { receipt.report = nil }
        entries[key] = receipt
        try save(entries)
    }

    // Atomically record both completion and the exact report before UI work.
    func complete(_ key: String, report: String, succeeded: Bool) throws {
        var entries = try read()
        if let existing = entries[key], existing.report == report,
           existing.succeeded == succeeded, existing.phase == .completed { return }
        guard var receipt = entries[key], receipt.phase == .claimed || receipt.phase == .running || receipt.phase == .awaitingApproval,
              let id = key.split(separator: "|").last,
              Self.matchesReport(report, id: String(id)),
              report.utf8.count <= 262144 else {
            throw NSError(domain: "ContextPort.CommandLedger", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Cannot persist completed command report."])
        }
        receipt.report = report
        receipt.succeeded = succeeded
        receipt.updated = Date()
        receipt.phase = .completed
        entries[key] = receipt
        try save(entries)
    }

    // Only a previously completed, unsubmitted result is eligible to resume.
    // A submitting receipt is uncertain until the exact user report is visible.
    func recoverable(_ key: String, fingerprint: String, scope: String) throws -> Receipt? {
        guard let item = try read()[key], item.fingerprint == fingerprint, item.scope == scope,
              item.report != nil, item.phase == .completed || item.phase == .drafted else { return nil }
        return item
    }

    static func matchesReport(_ content: String, id: String) -> Bool {
        let lines = content.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        return lines.count >= 3 && lines[0] == "GF_COMPLETE" &&
            lines[1] == "id=" + id && lines[2] == "workspace=contextport"
    }
}

import Foundation
import SwiftUI
import UniformTypeIdentifiers

// Antoine 1.3.1 shares a single CodableEntry using this JSON UTI. Preserve
// imported bytes if valid; export live entries only when every required
// native property exists. No invented values and no automatic disk export.
struct AntoineLogDocument: FileDocument {
    static let contentType = UTType(importedAs: "com.serena.antoine.logfile", conformingTo: .json)
    static var readableContentTypes: [UTType] { [contentType] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw NativeFileError("Expected a regular Antoine log document.")
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    private struct Entry: Codable {
        struct Severity: Codable {
            let displayText: String
            let rawValue: UInt8
        }
        let activityID: UInt64
        let eventMessage: String
        let eventType: UInt64
        let machTimestamp: UInt64
        let parentActivityID: UInt64
        let persisted: Bool
        let process: String
        let processID: Int32
        let processImagePath: String
        let processImageUUID: UUID
        let processUniqueID: UInt64
        let sender: String
        let senderImagePath: String
        let threadID: UInt64
        let timestamp: Date
        let entryTraceID: UInt64
        let category: String?
        let messageType: UInt8
        let subsystem: String?
        let type: Severity?
    }

    static func original(_ data: Data) -> Data? {
        guard data.count <= 64 * 1024, (try? JSONDecoder().decode(Entry.self, from: data)) != nil else { return nil }
        return data
    }

    static func fromNative(_ record: [String: Any]) -> Data? {
        func unsigned(_ key: String) -> UInt64? {
            if let text = record[key] as? String { return UInt64(text) }
            if let number = record[key] as? NSNumber { return UInt64(number.stringValue) }
            return nil
        }
        guard let activity = unsigned("activityID"),
              let event = unsigned("eventType"),
              let mach = unsigned("machTimestamp"),
              let parent = unsigned("parentActivityID"),
              let persisted = record["persisted"] as? Bool,
              let process = record["process"] as? String,
              let rawPID = record["processID"] as? Int, let pid = Int32(exactly: rawPID),
              let processPath = record["processImagePath"] as? String,
              let rawUUID = record["processImageUUID"] as? String, let uuid = UUID(uuidString: rawUUID),
              let processUnique = unsigned("processUniqueID"),
              let sender = record["sender"] as? String,
              let senderPath = record["senderImagePath"] as? String,
              let thread = unsigned("threadID"),
              let timestamp = record["timestamp"] as? Double, timestamp.isFinite,
              let trace = unsigned("entryTraceID"),
              let rawType = unsigned("messageType"), let messageType = UInt8(exactly: rawType),
              let message = record["eventMessage"] as? String else { return nil }
        let severity = (record["level"] as? String).map {
            Entry.Severity(displayText: $0.capitalized, rawValue: messageType)
        }
        let entry = Entry(activityID: activity, eventMessage: message, eventType: event,
            machTimestamp: mach, parentActivityID: parent, persisted: persisted, process: process,
            processID: pid, processImagePath: processPath, processImageUUID: uuid, processUniqueID: processUnique,
            sender: sender, senderImagePath: senderPath, threadID: thread,
            timestamp: Date(timeIntervalSince1970: timestamp), entryTraceID: trace,
            category: record["category"] as? String, messageType: messageType,
            subsystem: record["subsystem"] as? String, type: severity)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(entry)
    }
}

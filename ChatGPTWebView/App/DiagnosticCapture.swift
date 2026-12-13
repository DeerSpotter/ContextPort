import Foundation
import SwiftUI
import UIKit

// One foreground, chat-bound diagnostic capture. No saved settings, log files,
// payload receipts, or restored sessions. A new process always starts off.
@MainActor
final class DiagnosticCapture: ObservableObject {
    static let shared = DiagnosticCapture()
    static let operations = ["log_capture_start", "log_capture_stop", "log_capture_status"]
    static let maximumSeconds = 900
    @Published private(set) var status = "Off"
    @Published private(set) var collecting = false
    @Published private(set) var pending = false

    private struct Session: Sendable {
        let id: String
        let conversation: String
        let filter: String
        let started: Date
        let seconds: Int
        let manual: Bool
    }
    struct Report {
        let id: String
        let conversation: String
        let text: String
        let expires: Date
    }
    private var session: Session?
    private var report: Report?
    private var timer: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var delivering = false

    static func settings(mode: String?, seconds: Int?, filter: String?) throws -> (Bool, Int, String) {
        let mode = mode ?? "timed"
        guard mode == "timed" || mode == "manual" else {
            throw NativeFileError("Capture mode must be timed or manual.")
        }
        let duration = seconds ?? (mode == "manual" ? maximumSeconds : 30)
        let filter = (filter ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...maximumSeconds).contains(duration), filter.utf8.count <= 128,
              !filter.utf8.contains(0) else {
            throw NativeFileError("Capture duration must be 1–900 seconds; filter at most 128 UTF-8 bytes.")
        }
        return (mode == "manual", duration, filter)
    }

    func start(conversation: String, mode: String?, seconds: Int?, filter: String?) throws -> Data {
        guard session == nil, report == nil, !delivering else {
            throw NativeFileError("A capture or pending report already exists. Stop or discard it first.")
        }
        guard AIFilePermissions.allows("log_capture_start"), ChatHealth.enabled,
              ChatHealth.defaults.string(forKey: ChatHealth.key) == conversation,
              UIApplication.shared.applicationState == .active else {
            throw NativeFileError("Capture requires an active, authorized chat and enabled permission.")
        }
        let (manual, duration, filter) = try Self.settings(mode: mode, seconds: seconds, filter: filter)
        let current = Session(id: UUID().uuidString, conversation: conversation, filter: filter,
                              started: Date(), seconds: duration, manual: manual)
        let native = CPLogStreamStart(filter)
        if let error = native["error"] as? String { throw NativeFileError(error) }
        session = current
        collecting = true
        status = manual ? "Stream requested until stopped (maximum \(duration)s)" : "Stream requested for \(duration)s"
        timer = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(duration) * 1_000_000_000) }
            catch { return }
            guard let self, self.session?.id == current.id else { return }
            self.finish(reason: manual ? "safety_timeout" : "timed_complete")
        }
        return try metadata(conversation: conversation)
    }

    func metadata(conversation: String) throws -> Data {
        let current = session.flatMap { $0.conversation == conversation ? $0 : nil }
        let ready = report.flatMap { $0.conversation == conversation ? $0 : nil }
        var data: [String: Any] = ["state": "off", "scope": "current_process", "storage": "memory_only", "backend": "LoggingSupport.activity_stream"]
        if let current {
            data["state"] = "stream_requested"
            data["capture_id"] = current.id
            data["completion_id"] = "log-" + current.id
            data["maximum_seconds"] = current.seconds
            data["elapsed_seconds"] = max(0, Int(Date().timeIntervalSince(current.started)))
            data["mode"] = current.manual ? "manual" : "timed"
        } else if let ready {
            data["state"] = "report_pending"
            data["completion_id"] = ready.id
        }
        return try JSONSerialization.data(withJSONObject: data, options: [.sortedKeys])
    }

    func stop(conversation: String, captureID: String?) throws -> Data {
        guard let session, session.conversation == conversation,
              captureID == nil || captureID == session.id else {
            throw NativeFileError("No matching active capture in this conversation.")
        }
        finish(reason: "manual_stop")
        return try metadata(conversation: conversation)
    }

    func stopLocally() { finish(reason: "local_stop") }

    // Stop on background, never request extra background execution time.
    func backgrounded() { finish(reason: "app_backgrounded") }

    func discard(reason: String = "Off — capture discarded") {
        timer?.cancel(); timer = nil
        if session != nil { _ = CPLogStreamStop(true) }
        expiryTask?.cancel(); expiryTask = nil
        session = nil; report = nil; delivering = false
        collecting = false; pending = false
        status = reason
    }

    func validate(conversation: String?) {
        let owner = session?.conversation ?? report?.conversation
        guard owner != nil else { return }
        if owner != conversation || !ChatHealth.enabled || !AIFilePermissions.allows("log_capture_start") {
            discard(reason: "Off — capture authorization changed")
        }
    }

    private func finish(reason: String) {
        guard let current = session, collecting else { return }
        collecting = false
        timer?.cancel(); timer = nil
        status = "Preparing temporary diagnostic report"
        let end = Date()
        var payload = CPLogStreamStop(false)
        payload["capture_id"] = current.id
        payload["scope"] = "current_process"
        payload["stop_reason"] = reason
        payload["started"] = ISO8601DateFormatter().string(from: current.started)
        payload["ended"] = ISO8601DateFormatter().string(from: end)
        payload["filter"] = current.filter
        payload["storage"] = "memory_only"
        session = nil
        let reportID = "log-" + current.id
        let json: Data
        let failed: Bool
        do {
            json = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            failed = payload["error"] != nil
        } catch {
            json = Data("{\"error\":\"Report encoding failed\"}".utf8)
            failed = true
        }
        let text = "GF_COMPLETE\nid=\(reportID)\nworkspace=contextport\ncapability=local.log_capture\nstate=\(failed ? "failed" : "succeeded")\npolling_required=false\nresult_json:\n" + String(decoding: json, as: UTF8.self)
        report = Report(id: reportID, conversation: current.conversation, text: text,
                        expires: Date().addingTimeInterval(300))
        pending = true
        status = "Capture off — awaiting report delivery"
        expiryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 300_000_000_000) } catch { return }
            guard let self, self.report?.id == reportID else { return }
            self.discard(reason: "Off — undelivered report expired")
        }
    }

    func available(conversation: String) -> Report? {
        validate(conversation: conversation)
        guard !delivering, let report, report.expires > Date() else { return nil }
        return report
    }

    func beginDelivery(_ id: String) -> Bool {
        guard !delivering, report?.id == id else { return false }
        delivering = true
        return true
    }

    func deliveryValid(_ id: String, conversation: String) -> Bool {
        validate(conversation: conversation)
        return delivering && report?.id == id && (report?.expires ?? .distantPast) > Date()
    }

    func deliveryBlocked(_ id: String) {
        guard report?.id == id else { return }
        delivering = false
        status = "Capture off — waiting for idle, empty chat composer"
    }

    func deliveryEnded(_ id: String, confirmed: Bool) {
        guard report?.id == id else { return }
        discard(reason: confirmed ? "Off — report delivered; temporary buffer cleared" :
            "Off — submission uncertain or interrupted; buffer cleared, check chat")
    }
}

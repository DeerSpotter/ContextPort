import Combine
import Foundation
import WebKit

struct DeveloperLiveNetworkEvent: Identifiable, Codable, Sendable {
    let id: String
    let sessionID: String
    let sessionTitle: String
    let pageURL: String
    let timestamp: Date
    let kind: String
    let phase: String
    let method: String?
    let url: String?
    let status: Int?
    let durationMilliseconds: Double?
    let mimeType: String?
    let transferSize: Int?
    let requestBodyPreview: String?
    let responseBodyPreview: String?
    let detail: String?

    var displayURL: String {
        let candidate = url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return candidate.isEmpty ? pageURL : candidate
    }

    var primaryLabel: String {
        let type = kind.uppercased()
        if let method, !method.isEmpty { return "\(method) · \(type) · \(phase)" }
        return "\(type) · \(phase)"
    }

    var searchText: String {
        [sessionTitle, pageURL, kind, phase, method, url, status.map { String($0) },
         mimeType, requestBodyPreview, responseBodyPreview, detail]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
    }
}

@MainActor
final class DeveloperLiveInterceptorModel: ObservableObject {
    @Published private(set) var events: [DeveloperLiveNetworkEvent] = []
    @Published private(set) var isCapturing = false
    @Published private(set) var status = "Live capture is stopped."
    @Published private(set) var droppedEventCount = 0
    @Published private(set) var snapshotGeneration = 0

    private struct BrowserDrainEnvelope: Decodable {
        let events: [BrowserEvent]
        let dropped: Int?
    }

    private struct BrowserEvent: Decodable {
        let id: String?
        let timestamp: Double?
        let kind: String?
        let phase: String?
        let method: String?
        let url: String?
        let status: Int?
        let duration: Double?
        let mimeType: String?
        let transferSize: Int?
        let requestBody: String?
        let responseBody: String?
        let detail: String?
    }

    private static let maximumEvents = 2_000
    private static let pollIntervalNanoseconds: UInt64 = 750_000_000

    // Weak capture sink: no native events are retained outside an explicit live capture.
    private static weak var activeCapture: DeveloperLiveInterceptorModel?
    private var lastNativeState: [String: String] = [:]

    static func native(_ component: String, _ phase: String, detail: String,
                       sessionID: String? = nil, requestID: String? = nil,
                       durationMilliseconds: Double? = nil, distinct: Bool = false) {
        guard let capture = activeCapture, capture.isCapturing else { return }
        let session = sessionID.flatMap { id in capture.sessions.first(where: { $0.id == id }) }
        let key = (sessionID ?? "app") + "|" + component + "|" + phase + "|" + (requestID ?? "")
        let bounded = String(detail.prefix(1200))
        if distinct && capture.lastNativeState[key] == bounded { return }
        if distinct {
            if capture.lastNativeState.count >= Self.maximumEvents {
                capture.lastNativeState.removeAll(keepingCapacity: true)
            }
            capture.lastNativeState[key] = bounded
        }
        let correlation = requestID.map { "request_id=\($0); " } ?? ""
        capture.append([DeveloperLiveNetworkEvent(
            id: "native::" + UUID().uuidString,
            sessionID: sessionID ?? "contextport-app",
            sessionTitle: session?.title ?? "ContextPort • Native",
            pageURL: "", timestamp: Date(), kind: "native",
            phase: component + "." + phase, method: nil, url: nil,
            status: nil, durationMilliseconds: durationMilliseconds,
            mimeType: nil, transferSize: nil, requestBodyPreview: nil,
            responseBodyPreview: nil, detail: correlation + bounded
        )])
    }

    // Error identity is safe to capture; arbitrary error userInfo may contain files or tokens.
    static func errorIdentity(_ error: Error) -> String {
        let value = error as NSError
        return "\(value.domain) code=\(value.code)"
    }

    static func replaceCapturedView(_ old: WKWebView, with replacement: WKWebView) {
        guard let capture = activeCapture, capture.isCapturing,
              let index = capture.sessions.firstIndex(where: { $0.webView === old }) else { return }
        let session = capture.sessions[index]
        capture.sessions[index] = DeveloperWebViewSession(id: session.id, title: session.title, webView: replacement)
    }

    private var sessions: [DeveloperWebViewSession] = []
    private var pollTask: Task<Void, Never>?
    private var captureBodyPreviews = false

    var sessionTitles: [String] {
        Array(Set(events.map(\.sessionTitle))).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    func start(sessions: [DeveloperWebViewSession], captureBodyPreviews: Bool) {
        guard !isCapturing else { return }
        self.sessions = sessions
        self.captureBodyPreviews = captureBodyPreviews
        isCapturing = true
        Self.activeCapture = self
        lastNativeState.removeAll()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let settings = UserDefaults.standard
        Self.native("app", "capture_started", detail: "version=\(version); build=\(build); os=\(ProcessInfo.processInfo.operatingSystemVersionString); loaded_webviews=\(sessions.count); auto_start=\(ChatHealth.enabled); saved_chat_authorized=\(!(settings.string(forKey: ChatHealth.key) ?? "").isEmpty); folder_grant_present=\(!(settings.data(forKey: ContextPortFileGrant.key) ?? Data()).isEmpty); mcp_sample_verified=\(CompanionSession.shared.sampleVerified)")
        for session in sessions {
            Self.native("webview", "store_mode",
                        detail: "persistent_store=\(session.webView.configuration.websiteDataStore.isPersistent); container_free=\(CPContextPortIsContainerFree())",
                        sessionID: session.id)
        }
        status = "Passive timing only · No browser bodies · Listening across \(sessions.count) loaded provider session\(sessions.count == 1 ? "" : "s")..."

        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.isCapturing {
                await self.pollAllSessions()
                try? await Task.sleep(nanoseconds: Self.pollIntervalNanoseconds)
            }
        }
    }

    func stop() {
        guard isCapturing else { return }
        Self.native("app", "capture_stopped", detail: "User stopped live capture.")
        isCapturing = false
        if Self.activeCapture === self { Self.activeCapture = nil }
        status = "Live capture stopped with \(events.count) retained event\(events.count == 1 ? "" : "s")."
        pollTask?.cancel()
        pollTask = nil

        let sessions = self.sessions
        self.sessions.removeAll()
        Task { @MainActor in
            for session in sessions {
                _ = try? await ChatHealth.boundedRead(session.webView, script: DeveloperLiveInterceptorScript.disable, arguments: [:], seconds: 3)
            }
        }
    }

    func clear() {
        guard !events.isEmpty || droppedEventCount > 0 else { return }
        events.removeAll(keepingCapacity: true)
        lastNativeState.removeAll()
        droppedEventCount = 0
        snapshotGeneration &+= 1
        status = isCapturing ? "Live log cleared. Still listening..." : "Live log cleared."
    }

    func updateBodyPreviewCapture(_ enabled: Bool) {
        captureBodyPreviews = enabled
    }

    deinit { pollTask?.cancel() }

    private func pollAllSessions() async {
        var capturedThisCycle = 0

        for session in sessions {
            guard !Task.isCancelled, isCapturing else { return }
            guard sessions.contains(where: { $0.webView === session.webView }) else { continue }
            do {
                if let web = session.webView as? ContextPortChatWebView {
                    Self.native("webview", "input_state",
                        detail: "hitTests=\(web.touchHitTests) attached=\(web.window != nil) interaction=\(web.isUserInteractionEnabled) loading=\(web.isLoading) progress=\(Int(web.estimatedProgress * 100))",
                        sessionID: session.id, distinct: true)
                }
                let raw = try await ChatHealth.boundedRead(session.webView,
                    script: DeveloperLiveInterceptorScript.installAndDrain, arguments: [:], seconds: 3)
                guard !Task.isCancelled, isCapturing else { return }
                guard sessions.contains(where: { $0.webView === session.webView }) else { continue }
                guard let json = raw as? String,
                      let data = json.data(using: .utf8) else { continue }

                let envelope = try JSONDecoder().decode(BrowserDrainEnvelope.self, from: data)
                let browserDropped = envelope.dropped ?? 0
                if browserDropped > 0 {
                    droppedEventCount += browserDropped
                    snapshotGeneration &+= 1
                }

                let pageURL = session.webView.url?.absoluteString ?? ""
                let mapped = envelope.events.map { item in
                    DeveloperLiveNetworkEvent(
                        id: "\(session.id)::\(item.id ?? UUID().uuidString)",
                        sessionID: session.id,
                        sessionTitle: session.title,
                        pageURL: pageURL,
                        timestamp: Date(timeIntervalSince1970:
                            (item.timestamp ?? Date().timeIntervalSince1970 * 1_000) / 1_000),
                        kind: item.kind ?? "other",
                        phase: item.phase ?? "event",
                        method: item.method,
                        url: item.url,
                        status: item.status,
                        durationMilliseconds: item.duration,
                        mimeType: item.mimeType,
                        transferSize: item.transferSize,
                        requestBodyPreview: item.requestBody,
                        responseBodyPreview: item.responseBody,
                        detail: item.detail
                    )
                }
                append(mapped)
                capturedThisCycle += mapped.count
            } catch {
                Self.native("webview_capture", "drain_failed", detail: Self.errorIdentity(error),
                            sessionID: session.id, distinct: true)
                // A navigation may replace the JavaScript world between install and drain.
                // The next bounded poll reinstalls the bridge on the new document.
            }
        }

        if capturedThisCycle > 0 {
            status = "Passive timing only · No browser bodies · \(events.count) retained event\(events.count == 1 ? "" : "s")"
        }
    }

    private func append(_ incoming: [DeveloperLiveNetworkEvent]) {
        guard !incoming.isEmpty else { return }
        events.append(contentsOf: incoming)
        // Browser events can arrive after a native event with an earlier timestamp.
        events.sort { $0.timestamp < $1.timestamp }
        let overflow = events.count - Self.maximumEvents
        if overflow > 0 {
            events.removeFirst(overflow)
            droppedEventCount += overflow
        }
        snapshotGeneration &+= 1
    }
}

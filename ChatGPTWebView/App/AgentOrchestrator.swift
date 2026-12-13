import Foundation
import SwiftUI
import UIKit
import WebKit

// Identity is an explicitly enrolled provider login slot, never a token or display name.
struct ContextPortAgent: Codable, Identifiable {
    let id: String
    let provider: AIProviderID
    let profileID: String
    let enrolledAt: Date
    var revokedAt: Date?
    var boundThread: String? = nil
    var slot: String { provider.rawValue + "::" + profileID }
}

struct AgentDelegation: Codable, Identifiable {
    enum Phase: String, Codable { case awaitingApproval, handedOff, completed, released, cancelled }
    struct Event: Codable { let phase: Phase; let at: Date }
    let id: String
    let agentID: String
    let origin: String
    let originRequestID: String
    let prompt: String
    var phase: Phase
    var events: [Event]
    var targetThread: String?
    var result: String?
    var evidence: String?
    var targetTurnID: String?
    // Optional fields preserve existing persisted v1 tasks.
    var transport: String? = nil
    var transportNote: String? = nil
    var sessionID: String? = nil
    var sessionMode: String? = nil
    var candidateThread: String? = nil
    var returnApproved: Bool? = nil
    var handoffText: String { "ContextPort delegation " + id + "\n\n" + prompt }
    mutating func advance(_ next: Phase) {
        phase = next
        events.append(Event(phase: next, at: Date()))
    }
}

@MainActor
final class AgentOrchestrator: ObservableObject {
    static let shared = AgentOrchestrator()
    private struct Snapshot: Codable {
        var agents: [ContextPortAgent] = []
        var tasks: [AgentDelegation] = []
    }
    @Published private var snapshot = Snapshot()
    @Published private(set) var storageError: String?
    private weak var profiles: AIProfileManager?
    private weak var providers: AIProviderManager?
    private var nextCapture: [String: Date] = [:]
    private var capturing = Set<String>()
    private var driving = false
    private var observations: [String: (answer: String, at: Date)] = [:]
    var agents: [ContextPortAgent] { snapshot.agents }
    var tasks: [AgentDelegation] { Array(snapshot.tasks.reversed()) }
    private static let maxBytes = 64 * 1024

    func attach(profiles: AIProfileManager, providers: AIProviderManager) {
        self.profiles = profiles
        self.providers = providers
    }
    private static func storageURL() throws -> URL {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
        return root.appendingPathComponent("ContextPortAgents-v1.json")
    }
    private init() {
        do {
            let url = try Self.storageURL()
            if FileManager.default.fileExists(atPath: url.path) {
                snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
            }
        } catch { storageError = error.localizedDescription }
    }
    private func commit(_ value: Snapshot) throws {
        guard storageError == nil else { throw NativeFileError("Agent storage unavailable; existing records were not overwritten.") }
        try JSONEncoder().encode(value).write(to: Self.storageURL(), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        snapshot = value
    }
    private func trace(_ phase: String, _ id: String?, _ slot: String? = nil) {
        DeveloperLiveInterceptorModel.native("agent", phase, detail: "Agent lifecycle event.", sessionID: slot, requestID: id)
    }
    func activeAgent(slot: String) -> ContextPortAgent? {
        agents.first { $0.slot == slot && $0.revokedAt == nil }
    }
    func available(_ agent: ContextPortAgent) -> Bool {
        storageError == nil && activeAgent(slot: agent.slot)?.id == agent.id &&
            agent.profileID != AIProfile.guestID && providers?.isProviderEnabled(agent.provider) == true &&
            profiles?.profile(withID: agent.profileID, for: agent.provider) != nil
    }
    func enroll(provider: AIProviderID, profile: AIProfile) throws {
        guard profile.kind != .guest, providers?.isProviderEnabled(provider) == true,
              profiles?.profile(withID: profile.id, for: provider) != nil else {
            throw NativeFileError("Choose an existing non-guest enabled provider profile.")
        }
        let slot = profile.storageID(for: provider)
        if activeAgent(slot: slot) != nil { return }
        guard agents.count < 512 else { throw NativeFileError("Agent registry capacity reached.") }
        var next = snapshot
        let agent = ContextPortAgent(id: UUID().uuidString.lowercased(), provider: provider,
                                     profileID: profile.id, enrolledAt: Date(), revokedAt: nil)
        next.agents.append(agent)
        try commit(next)
        trace("enrolled", agent.id, slot)
    }
    // Binding is an explicit local action against the existing, loaded login slot.
    func bind(agent: ContextPortAgent, store: ChatGPTWebViewStore) throws {
        guard agent.provider != .customAPI else { throw NativeFileError("Custom API agents do not bind browser conversations.") }
        guard available(agent), store.agentSessionAvailable,
              let thread = AgentProviderAdapter.thread(provider: agent.provider, slot: agent.slot, url: store.webView.url) else {
            throw NativeFileError("Open a supported saved conversation in that profile first.")
        }
        guard !tasks.contains(where: { $0.origin == thread }) else {
            throw NativeFileError("This is the controlling chat. Use a different saved worker conversation; do not bind the current command origin.")
        }
        guard !tasks.contains(where: { $0.agentID == agent.id && [.awaitingApproval, .handedOff, .completed].contains($0.phase) && $0.targetThread != nil }) else {
            throw NativeFileError("Finish or cancel the active delegation before changing the bound conversation.")
        }
        var next = snapshot
        guard let i = next.agents.firstIndex(where: { $0.id == agent.id }) else { throw NativeFileError("Agent missing.") }
        next.agents[i].boundThread = thread
        try commit(next)
        trace("thread_bound", agent.id, agent.slot)
    }

    func unbind(agent: ContextPortAgent) throws {
        guard available(agent) else { throw NativeFileError("Agent unavailable.") }
        guard !tasks.contains(where: { $0.agentID == agent.id && [.handedOff, .completed].contains($0.phase) }) else {
            throw NativeFileError("Finish or cancel the active delegation first.")
        }
        var next = snapshot
        guard let i = next.agents.firstIndex(where: { $0.id == agent.id }) else { throw NativeFileError("Agent missing.") }
        next.agents[i].boundThread = nil
        try commit(next)
        trace("thread_unbound", agent.id, agent.slot)
    }

    func approveAutomatic(_ id: String, agent: ContextPortAgent, resumeExisting: Bool = false) throws {
        guard AIFilePermissions.allows("agent_delegate"), available(agent),
              let current = activeAgent(slot: agent.slot) else { throw NativeFileError("Agent unavailable.") }
        if agent.provider == .customAPI {
            guard !resumeExisting, CustomAPIEndpointStore.shared.isReady(profileID: agent.profileID) else {
                throw NativeFileError("Configure this API endpoint and key first; API agents do not resume browser conversations.")
            }
        }
        let target = resumeExisting ? current.boundThread : nil
        if resumeExisting && target == nil { throw NativeFileError("Bind a saved conversation to resume it.") }
        try change(id) { task in
            guard task.agentID == agent.id, task.phase == .awaitingApproval, target != task.origin,
                  target == nil || !tasks.contains(where: { $0.id != id && $0.targetThread == target && $0.phase == .handedOff }) else {
                throw NativeFileError("Target unavailable or another delegation is active.")
            }
            task.targetThread = target
            task.returnApproved = true
            task.sessionID = UUID().uuidString.lowercased()
            task.sessionMode = agent.provider == .customAPI ? "api" : (resumeExisting ? "resume" : "new")
            task.transport = "approved"
            task.transportNote = agent.provider == .customAPI
                ? "Approved; preparing one request to the configured API endpoint."
                : "Approved; preparing an independent provider worker."
            task.advance(.handedOff)
        }
    }

    func isDedicatedTarget(_ thread: String) -> Bool {
        agents.contains { $0.revokedAt == nil && $0.boundThread == thread } ||
            tasks.contains { ($0.targetThread == thread || $0.candidateThread == thread) && $0.transport != nil && $0.phase != .cancelled }
    }

    func revoke(slot: String) throws {
        var next = snapshot
        let agent = activeAgent(slot: slot)
        if let agent, let i = next.agents.firstIndex(where: { $0.id == agent.id }) {
            next.agents[i].revokedAt = Date()
        }
        var changed = agent != nil
        for j in next.tasks.indices {
            let task = next.tasks[j]
            let target = agent.map { task.agentID == $0.id } ?? false
            let origin = task.origin.hasPrefix(slot + "|")
            if (target || origin) && task.phase != .cancelled {
                next.tasks[j].advance(.cancelled)
                changed = true
            }
        }
        if changed { try commit(next); trace("revoked", agent?.id, slot) }
    }
    func revokeForSessionEnd(slot: String) {
        do { try revoke(slot: slot) }
        catch {
            storageError = error.localizedDescription
            trace("revocation_failed", nil, slot)
        }
    }
    private func change(_ id: String, _ update: (inout AgentDelegation) throws -> Void) throws {
        var next = snapshot
        guard let i = next.tasks.firstIndex(where: { $0.id == id }) else { throw NativeFileError("Unknown delegation.") }
        try update(&next.tasks[i])
        try commit(next)
        trace(next.tasks[i].phase.rawValue, id)
    }
    private func enqueue(agentID: String, origin: String, requestID: String, prompt: String) throws -> AgentDelegation {
        guard !origin.isEmpty, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.utf8.count <= Self.maxBytes else { throw NativeFileError("A nonempty task up to 64 KiB is required.") }
        if let old = tasks.first(where: { $0.origin == origin && $0.originRequestID == requestID }) {
            guard old.agentID == agentID, old.prompt == prompt else { throw NativeFileError("Request ID already belongs to another delegation.") }
            return old
        }
        guard let agent = agents.first(where: { $0.id == agentID }), available(agent),
              !isDedicatedTarget(origin) else { throw NativeFileError("Choose an enrolled, available agent from a controlling conversation.") }
        guard tasks.count < 512,
              tasks.filter({ [.awaitingApproval, .handedOff, .completed].contains($0.phase) }).count < 32 else {
            throw NativeFileError("Delegation capacity reached.")
        }
        let task = AgentDelegation(id: UUID().uuidString.lowercased(), agentID: agentID, origin: origin,
            originRequestID: requestID, prompt: prompt, phase: .awaitingApproval,
            events: [.init(phase: .awaitingApproval, at: Date())], targetThread: nil,
            result: nil, evidence: nil, targetTurnID: nil)
        var next = snapshot
        next.tasks.append(task)
        try commit(next)
        trace("queued", task.id, agent.slot)
        return task
    }
    // Local approval binds the exact target before placing anything on the clipboard.
    // No automatic submission, no modification of an existing composer draft.
    func approveHandoff(_ id: String, agent: ContextPortAgent, targetThread: String?) throws -> String {
        guard agent.provider != .customAPI else { throw NativeFileError("Custom API agents use the reviewed API request flow.") }
        guard AIFilePermissions.allows("agent_delegate"), available(agent) else { throw NativeFileError("Delegation unavailable or disabled.") }
        try change(id) { task in
            guard task.agentID == agent.id, task.phase == .awaitingApproval else { throw NativeFileError("Delegation already handled.") }
            if agent.provider == .chatGPT || targetThread != nil {
                guard let targetThread, targetThread.hasPrefix(agent.slot + "|"), targetThread != task.origin else {
                    throw NativeFileError("Open the intended saved ChatGPT target conversation first.")
                }
                guard !tasks.contains(where: { $0.id != id && $0.targetThread == targetThread &&
                    [.handedOff, .completed].contains($0.phase) }) else {
                    throw NativeFileError("Another delegation is active in that target conversation.")
                }
            }
            task.targetThread = targetThread
            task.transport = nil
            task.advance(.handedOff)
        }
        guard let task = tasks.first(where: { $0.id == id }) else { throw NativeFileError("Missing delegation.") }
        return task.handoffText
    }
    func cancel(_ id: String) throws {
        try change(id) { task in
            guard [.awaitingApproval, .handedOff, .completed].contains(task.phase) else { throw NativeFileError("Terminal task cannot be cancelled.") }
            task.advance(.cancelled)
        }
    }
    func recordManualResult(_ id: String, text: String) throws {
        guard AIFilePermissions.allows("agent_delegate"),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= Self.maxBytes else {
            throw NativeFileError("Enter a nonempty result up to 64 KiB with delegation enabled.")
        }
        try change(id) { task in
            guard task.phase == .handedOff, let agent = agents.first(where: { $0.id == task.agentID }), available(agent) else {
                throw NativeFileError("Task is not awaiting an available agent result.")
            }
            task.result = text
            task.evidence = "user_supplied_unverified"
            task.advance(.completed)
        }
    }
    func release(_ id: String) throws {
        guard AIFilePermissions.allows("agent_delegate") else { throw NativeFileError("Delegation disabled.") }
        try change(id) { task in
            guard task.phase == .completed, task.result != nil else { throw NativeFileError("No completed result to release.") }
            task.advance(.released)
        }
    }

    // Reuse the existing saved-conversation adapter. The latest user turn must
    // match the unique approved prompt and the latest overall turn must be a
    // completed assistant response in that exact bound thread.
    func observeChatGPT(_ web: WKWebView, conversation: String, canPresent: () -> Bool) async {
        guard storageError == nil, AIFilePermissions.allows("agent_delegate"), canPresent(),
              let task = tasks.first(where: { $0.phase == .handedOff && $0.transport == nil && $0.targetThread == conversation }),
              let agent = agents.first(where: { $0.id == task.agentID }), available(agent),
              let url = web.url, !web.isLoading, !capturing.contains(task.id),
              Date() >= (nextCapture[task.id] ?? .distantPast) else { return }
        nextCapture[task.id] = Date().addingTimeInterval(15)
        capturing.insert(task.id)
        defer { capturing.remove(task.id) }
        do {
            let capture = try await ChatGPTConversationMapCapture.captureLatest(from: web)
            guard !Task.isCancelled, canPresent(), web.url == url, !web.isLoading,
                  AIFilePermissions.allows("agent_delegate"), available(agent),
                  let user = capture.latestUser, user.role == "user", user.complete,
                  user.content.trimmingCharacters(in: .whitespacesAndNewlines) == task.handoffText.trimmingCharacters(in: .whitespacesAndNewlines),
                  let answer = capture.latest, answer.role == "assistant", answer.complete,
                  answer.id != user.id, !answer.content.isEmpty else { return }
            guard answer.content.utf8.count <= Self.maxBytes else {
                trace("result_exceeds_limit", task.id, agent.slot); return
            }
            try change(task.id) { current in
                guard current.phase == .handedOff, current.targetThread == conversation else { throw NativeFileError("Delegation changed during capture.") }
                current.result = answer.content
                current.targetTurnID = answer.id
                current.evidence = "chatgpt_bound_thread_complete_turn"
                current.advance(.completed)
            }
        } catch { trace("capture_failed", task.id, agent.slot) }
    }
    private func transport(_ id: String, state: String, note: String) throws {
        guard let task = tasks.first(where: { $0.id == id }), task.phase == .handedOff else { return }
        guard task.transport != state || task.transportNote != note else { return }
        try change(id) { value in
            value.transport = state
            value.transportNote = note
        }
        trace(state, id)
    }

    // Foreground workers have independent navigation; never switch the user's tab.
    // Submission intent is durable, and an uncertain click is never replayed.
    func runDue(sessions: ChatGPTProfileSessionPool, canRun: () -> Bool) async {
        let pool = AgentWorkerSessions.shared
        guard !driving else { return }
        guard storageError == nil, AIFilePermissions.allows("agent_delegate"), canRun(), ChatHealth.enabled else {
            pool.retain([]); return
        }
        driving = true
        defer { driving = false }
        for task in tasks where task.phase == .handedOff && task.transport == nil {
            guard !Task.isCancelled, canRun() else { return }
            await observeManual(task, sessions: sessions)
        }
        let pending = tasks.filter { $0.phase == .handedOff && $0.transport != nil }
        pool.retain(Set(pending.map { $0.sessionID ?? $0.id }))
        for original in pending.reversed() {
            guard !Task.isCancelled, canRun(), ChatHealth.enabled, AIFilePermissions.allows("agent_delegate") else { return }
            guard let agent = agents.first(where: { $0.id == original.agentID }), available(agent),
                  let profile = profiles?.profile(withID: agent.profileID, for: agent.provider) else { continue }
            let id = original.id
            do {
                if original.sessionID == nil {
                    try change(id) { task in
                        task.sessionID = task.id
                        task.sessionMode = task.targetThread == nil ? "new" : "resume"
                    }
                }
                guard let task = tasks.first(where: { $0.id == id }), let sessionID = task.sessionID else { continue }
                if agent.provider == .customAPI {
                    await runCustomAPI(task, agent: agent, canRun: canRun)
                    continue
                }
                let source = sessions.store(for: agent.provider.provider, profile: profile, onDetectedDisplayName: { _, _ in })
                source.loadIfNeeded()
                guard source.agentSessionAvailable else {
                    try transport(id, state: task.transport ?? "approved", note: "Restoring enrolled provider session; sign in locally if needed.")
                    continue
                }
                let worker: AgentWorkerSessions.Worker
                if let existing = pool.existing(sessionID) {
                    worker = existing
                } else {
                    if pool.workers.count >= AgentWorkerSessions.capacity {
                        try transport(id, state: task.transport ?? "approved", note: "Queued; all independent worker slots occupied.")
                        continue
                    }
                    let destination: URL
                    if let target = task.targetThread ?? task.candidateThread {
                        guard let saved = AgentProviderAdapter.savedURL(provider: agent.provider, slot: agent.slot, thread: target) else {
                            throw NativeFileError("Stored worker conversation route is invalid.")
                        }
                        destination = saved
                    } else {
                        guard task.transport == "approved" else {
                            try transport(id, state: task.transport ?? "submitIntent", note: "Worker lost before conversation ID was recorded. No submission replay; review manually.")
                            continue
                        }
                        destination = agent.provider.provider.startURL
                    }
                    worker = try pool.create(id: sessionID, agent: agent, source: source, destination: destination)
                    trace("worker_created", id, agent.slot)
                }
                let web = worker.web
                if let error = worker.navigationError {
                    try transport(id, state: task.transport ?? "approved", note: error)
                    continue
                }
                guard let url = web.url, !web.isLoading else { continue }
                func valid() -> Bool {
                    !Task.isCancelled && canRun() && ChatHealth.enabled && AIFilePermissions.allows("agent_delegate") &&
                        available(agent) && source.agentSessionAvailable && pool.existing(sessionID) === worker &&
                        web.url == url && !web.isLoading &&
                        tasks.contains { $0.id == id && $0.phase == .handedOff && $0.sessionID == sessionID }
                }
                guard valid() else { continue }
                let route = AgentProviderAdapter.thread(provider: agent.provider, slot: agent.slot, url: url)
                let newRoute = AgentProviderAdapter.isNewConversation(provider: agent.provider, url: url)
                let state = task.transport ?? "approved"
                if let expected = task.targetThread ?? task.candidateThread {
                    guard route == expected else { throw NativeFileError("Worker left its recorded conversation.") }
                } else if !newRoute {
                    guard let route, ["submitIntent", "submitted"].contains(state), route != task.origin,
                          !tasks.contains(where: { $0.id != id && ($0.targetThread == route || $0.candidateThread == route || $0.origin == route) }) else {
                        throw NativeFileError("Unexpected conversation before task submission.")
                    }
                    try change(id) { $0.candidateThread = route }
                    trace("conversation_candidate", id, agent.slot)
                }
                if ["approved","draftIntent","drafted"].contains(state) {
                    let fresh = task.sessionMode == "new"
                    guard fresh ? newRoute : route == task.targetThread else { throw NativeFileError("Dispatch route changed.") }
                    let probe = try await AgentProviderAdapter.call(web, provider: agent.provider, expectedURL: url,
                                                                    prompt: task.handoffText, action: "probe", requireEmptyThread: fresh)
                    guard valid() else { continue }
                    if probe.userMatched {
                        try transport(id, state: "submitted", note: "Matching user turn found; awaiting response.")
                    } else if probe.state != "ready" {
                        try transport(id, state: state, note: "Provider blocked dispatch: " + probe.state)
                    } else if state == "approved" && probe.draft == "empty" {
                        try transport(id, state: "draftIntent", note: "Staging exact approved prompt.")
                        let inserted = try await AgentProviderAdapter.call(web, provider: agent.provider, expectedURL: url,
                                                                         prompt: task.handoffText, action: "insert", requireEmptyThread: fresh)
                        guard valid() else { continue }
                        try transport(id, state: inserted.state == "inserted" ? "drafted" : "draftIntent",
                                      note: inserted.state == "inserted" ? "Exact prompt staged." : "Insertion uncertain: " + inserted.state + "; no replay.")
                    } else if ["draftIntent","drafted"].contains(state) && probe.draft == "matching" {
                        let readiness = try await AgentProviderAdapter.call(web, provider: agent.provider, expectedURL: url,
                                                                           prompt: task.handoffText, action: "sendProbe", requireEmptyThread: fresh)
                        guard valid() else { continue }
                        if readiness.state == "send_ready" {
                            try transport(id, state: "submitIntent", note: "Send intent persisted; uncertain clicks never replayed.")
                            let sent = try await AgentProviderAdapter.call(web, provider: agent.provider, expectedURL: url,
                                                                         prompt: task.handoffText, action: "send", requireEmptyThread: fresh)
                            // First send can navigate synchronously; the next pass correlates the new route.
                            if valid(), sent.state == "clicked" {
                                try transport(id, state: "submitted", note: "Send clicked; awaiting provider conversation.")
                            }
                        } else {
                            try transport(id, state: "drafted", note: "Waiting for unique Send: " + readiness.state)
                        }
                    } else {
                        try transport(id, state: state, note: "Draft is " + probe.draft + "; no automatic replacement or reinsertion.")
                    }
                    continue
                }
                guard valid(), let route, ["submitIntent","submitted"].contains(state) else { continue }
                var resultText: String?
                var resultID: String?
                var evidence = ""
                if agent.provider == .chatGPT {
                    guard Date() >= (nextCapture[id] ?? .distantPast), !capturing.contains(id) else { continue }
                    nextCapture[id] = Date().addingTimeInterval(15)
                    capturing.insert(id)
                    defer { capturing.remove(id) }
                    let capture = try await ChatGPTConversationMapCapture.captureLatest(from: web)
                    guard valid(), let user = capture.latestUser, user.role == "user", user.complete,
                          user.content.trimmingCharacters(in: .whitespacesAndNewlines) == task.handoffText.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
                    if let answer = capture.latest, answer.role == "assistant", answer.complete, answer.id != user.id {
                        resultText = answer.content
                        resultID = answer.id
                        evidence = "chatgpt_task_thread_complete_turn"
                    }
                } else {
                    let result = try await AgentProviderAdapter.call(web, provider: agent.provider, expectedURL: url,
                                                                      prompt: task.handoffText, action: "observe")
                    guard valid(), result.userMatched else { observations.removeValue(forKey: id); continue }
                    if !result.streaming, result.finalProof, let answer = result.answer, !answer.isEmpty {
                        if let previous = observations[id], previous.answer == answer {
                            if Date().timeIntervalSince(previous.at) >= 5 {
                                resultText = answer
                                evidence = agent.provider.rawValue + "_task_dom_final_controls_stable"
                            }
                        } else { observations[id] = (answer, Date()) }
                    } else { observations.removeValue(forKey: id) }
                }
                guard route != task.origin, !tasks.contains(where: { other in
                    guard other.id != id else { return false }
                    if other.origin == route { return true }
                    return other.targetThread == route &&
                        (task.sessionMode != "resume" || [.awaitingApproval, .handedOff, .completed].contains(other.phase))
                }) else {
                    throw NativeFileError("Provider returned a conversation owned by another active task or origin.")
                }
                if task.targetThread != route {
                    try change(id) { current in current.targetThread = route; current.candidateThread = nil }
                    trace("conversation_bound", id, agent.slot)
                }
                try transport(id, state: "submitted", note: "Task conversation bound; awaiting final response.")
                if let answer = resultText, !answer.isEmpty, valid() {
                    try finishCapture(id, text: answer, evidence: evidence, turnID: resultID)
                    observations.removeValue(forKey: id)
                    pool.close(sessionID)
                }
            } catch {
                trace("adapter_failed", id, agent.slot)
                if let state = tasks.first(where: { $0.id == id })?.transport {
                    do { try transport(id, state: state, note: error.localizedDescription) }
                    catch { storageError = error.localizedDescription }
                }
            }
        }
    }

    private func runCustomAPI(_ task: AgentDelegation, agent: ContextPortAgent, canRun: () -> Bool) async {
        guard task.phase == .handedOff, available(agent), canRun(),
              AIFilePermissions.allows("agent_delegate"), ChatHealth.enabled else { return }
        if task.transport == "apiSubmitIntent" {
            do {
                try transport(task.id, state: "apiUncertain",
                              note: "The previous API request may have reached the provider. It was not replayed; inspect provider usage before sending again.")
            } catch { storageError = error.localizedDescription }
            return
        }
        guard task.transport == "approved" else { return }
        do {
            try change(task.id) { current in
                guard current.phase == .handedOff, current.transport == "approved" else {
                    throw NativeFileError("API task changed before submission.")
                }
                current.transport = "apiSubmitIntent"
                current.transportNote = "Submission intent recorded; contacting the configured API once."
            }
            guard canRun(), available(agent), AIFilePermissions.allows("agent_delegate"),
                  ChatHealth.enabled,
                  tasks.contains(where: { $0.id == task.id && $0.phase == .handedOff && $0.transport == "apiSubmitIntent" }) else { return }
            let answer = try await CustomAPIClient.send(
                profileID: agent.profileID,
                messages: [CustomAPIMessage(role: .user, content: task.handoffText)]
            )
            guard canRun(), available(agent), AIFilePermissions.allows("agent_delegate"),
                  ChatHealth.enabled,
                  tasks.contains(where: { $0.id == task.id && $0.phase == .handedOff && $0.transport == "apiSubmitIntent" }) else { return }
            try finishCapture(task.id, text: answer, evidence: "custom_api_http_response", turnID: nil)
        } catch {
            guard tasks.contains(where: { $0.id == task.id && $0.phase == .handedOff }) else { return }
            do {
                try transport(task.id, state: "apiFailed",
                              note: error.localizedDescription + " The request was not automatically retried.")
            } catch { storageError = error.localizedDescription }
        }
    }

    private func observeManual(_ task: AgentDelegation, sessions: ChatGPTProfileSessionPool) async {
        guard let agent = agents.first(where: { $0.id == task.agentID }), available(agent),
              agent.provider != .chatGPT, let target = task.targetThread,
              let store = sessions.existingStore(providerID: agent.provider, profileID: agent.profileID),
              store.agentSessionAvailable, let url = store.webView.url,
              AgentProviderAdapter.thread(provider: agent.provider, slot: agent.slot, url: url) == target else { return }
        do {
            let result = try await AgentProviderAdapter.call(store.webView, provider: agent.provider,
                expectedURL: url, prompt: task.handoffText, action: "observe")
            guard !Task.isCancelled, ChatHealth.enabled, AIFilePermissions.allows("agent_delegate"),
                  available(agent), store.agentSessionAvailable, store.webView.url == url,
                  tasks.contains(where: { $0.id == task.id && $0.phase == .handedOff && $0.targetThread == target }),
                  result.userMatched, !result.streaming, result.finalProof,
                  let answer = result.answer, !answer.isEmpty else {
                observations.removeValue(forKey: task.id); return
            }
            if let previous = observations[task.id], previous.answer == answer {
                if Date().timeIntervalSince(previous.at) >= 5 {
                    try finishCapture(task.id, text: answer, evidence: agent.provider.rawValue + "_manual_bound_dom_final_controls_stable", turnID: nil)
                    observations.removeValue(forKey: task.id)
                }
            } else { observations[task.id] = (answer, Date()) }
        } catch { trace("manual_capture_failed", task.id, agent.slot) }
    }

    private func finishCapture(_ id: String, text: String, evidence: String, turnID: String?) throws {
        guard text.utf8.count <= Self.maxBytes else {
            throw NativeFileError("Provider response exceeds 64 KiB; use reviewed manual result.")
        }
        try change(id) { current in
            guard current.phase == .handedOff else { throw NativeFileError("Delegation changed during capture.") }
            current.result = text
            current.evidence = evidence
            current.targetTurnID = turnID
            current.advance(.completed)
            if current.returnApproved == true && ChatHealth.enabled && AIFilePermissions.allows("agent_delegate") {
                current.transportNote = "Correlated final response automatically released to originating chat under original task approval."
                current.advance(.released)
            } else {
                current.transportNote = "Correlated response retained; awaiting local release."
            }
        }
    }

    private func publicTask(_ task: AgentDelegation, includeResult: Bool) -> [String: Any] {
        var result: [String: Any] = ["task_id": task.id, "agent_id": task.agentID,
                                     "origin_request_id": task.originRequestID, "phase": task.phase.rawValue]
        if let evidence = task.evidence { result["evidence"] = evidence }
        if let session = task.sessionID { result["session_id"] = session }
        if let mode = task.sessionMode { result["session_mode"] = mode }
        if let thread = task.targetThread { result["target_thread"] = thread }
        if let transport = task.transport { result["transport"] = transport }
        if let note = task.transportNote { result["transport_note"] = note }
        if includeResult, task.phase == .released, let text = task.result { result["result"] = text }
        return result
    }
    func dispatch(_ operation: String, origin: String, requestID: String,
                  params: ContextPortNativeFiles.Parameters) throws -> Data {
        guard storageError == nil, AIFilePermissions.allows(operation) else { throw NativeFileError("Agent tools unavailable or disabled.") }
        let response: [String: Any]
        switch operation {
        case "agent_list":
            response = ["agents": agents.filter { available($0) }.map {
                ["agent_id": $0.id, "provider": $0.provider.rawValue,
                 "adapter": $0.provider == .customAPI ? "reviewed_custom_api_adapter" : "reviewed_task_session_adapter",
                 "new_conversation_supported": true,
                 "target_bound": $0.provider == .customAPI ? false : $0.boundThread != nil] as [String: Any]
            }]
        case "agent_delegate":
            guard let agentID = params.agent_id, let prompt = params.text else { throw NativeFileError("agent_id and text are required.") }
            response = publicTask(try enqueue(agentID: agentID, origin: origin, requestID: requestID, prompt: prompt), includeResult: false)
        case "agent_status":
            let scoped = tasks.filter { $0.origin == origin }
            if let id = params.request_id {
                guard let task = scoped.first(where: { $0.id == id }) else { throw NativeFileError("Unknown delegation for this conversation.") }
                response = publicTask(task, includeResult: true)
            } else { response = ["tasks": scoped.map { publicTask($0, includeResult: false) }] }
        default: throw NativeFileError("Unsupported agent operation.")
        }
        return try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
    }
    func released(for conversation: String) -> [AgentDelegation] {
        guard storageError == nil, AIFilePermissions.allows("agent_delegate") else { return [] }
        return tasks.filter { $0.origin == conversation && $0.phase == .released && $0.result != nil }
    }
    func report(_ task: AgentDelegation) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: publicTask(task, includeResult: true), options: [.sortedKeys])
        return "GF_COMPLETE\nid=agent-" + task.id + "\nworkspace=contextport\ncapability=local.agent_delegate\nstate=succeeded\npolling_required=false\nresult_json:\n" + String(decoding: data, as: UTF8.self)
    }
}

struct AgentOrchestrationView: View {
    @EnvironmentObject private var profiles: AIProfileManager
    @EnvironmentObject private var providers: AIProviderManager
    @ObservedObject private var center = AgentOrchestrator.shared
    @EnvironmentObject private var sessions: ChatGPTProfileSessionPool
    @AppStorage("device.ai.agents") private var enabled = false
    @State private var status = ""
    var body: some View {
        List {
            Section("Delegation") {
                Toggle("Allow reviewed agent tasks", isOn: $enabled)
                Text("Enroll each signed-in profile yourself. IDs identify enrolled login slots, not provider account credentials. Guests are excluded. Task approval includes automatic return of correlated final responses. Legacy and manually supplied results require local review.").font(.caption)
                if let error = center.storageError { Text(error).foregroundColor(.red) }
                if !status.isEmpty { Text(status).textSelection(.enabled) }
            }
            ForEach(providers.providers) { provider in
                Section(provider.displayName) {
                    let providerProfiles = provider.id == .customAPI
                        ? profiles.savedProfiles(for: provider.id)
                        : [profiles.primaryProfile(for: provider.id)] + profiles.savedProfiles(for: provider.id)
                    ForEach(providerProfiles) { profile in
                        let slot = profile.storageID(for: provider.id)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(profile.displayName)
                            if let agent = center.activeAgent(slot: slot) {
                                Text(agent.id).font(.caption.monospaced()).textSelection(.enabled)
                                Button("Copy agent ID") { UIPasteboard.general.string = agent.id }
                                if let bound = agent.boundThread {
                                    Text("Bound: " + bound).font(.caption).textSelection(.enabled)
                                    Button("Unbind conversation (keep agent ID)") { attempt { try center.unbind(agent: agent) } }
                                }
                                if provider.id != .customAPI {
                                    Button("Bind loaded saved conversation") {
                                        attempt {
                                            guard let store = sessions.existingStore(providerID: provider.id, profileID: profile.id) else { throw NativeFileError("Open the intended saved conversation in this profile first.") }
                                            try center.bind(agent: agent, store: store)
                                        }
                                    }
                                }
                                Button("Revoke enrollment", role: .destructive) { attempt { try center.revoke(slot: slot) } }
                            } else {
                                Button(provider.id == .customAPI ? "Enroll this API endpoint" : "Enroll this signed-in profile") {
                                    attempt { try center.enroll(provider: provider.id, profile: profile) }
                                }
                            }
                        }.buttonStyle(.borderless)
                    }
                }
            }
            Section("Delegated tasks") {
                if center.tasks.isEmpty { Text("No tasks yet.").foregroundColor(.secondary) }
                ForEach(center.tasks) { task in
                    NavigationLink {
                        AgentDelegationDetail(taskID: task.id)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(String(task.prompt.prefix(100)))
                            Text(task.phase.rawValue + " · " + String(task.id.prefix(8))).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
        }.navigationTitle("Agent Orchestrator")
    }
    private func attempt(_ work: () throws -> Void) {
        do { try work(); status = "Agent registry updated." }
        catch { status = error.localizedDescription }
    }
}

private struct AgentDelegationDetail: View {
    let taskID: String
    @EnvironmentObject private var profiles: AIProfileManager
    @EnvironmentObject private var providers: AIProviderManager
    @EnvironmentObject private var sessions: ChatGPTProfileSessionPool
    @EnvironmentObject private var app: AppModel
    @ObservedObject private var center = AgentOrchestrator.shared
    @State private var result = ""
    @State private var status = ""
    var body: some View {
        Form {
            if let task = center.tasks.first(where: { $0.id == taskID }) {
                Section("Request") {
                    Text(task.id).textSelection(.enabled)
                    Text(task.phase.rawValue)
                    if let note = task.transportNote { Text(note).font(.caption).textSelection(.enabled) }
                    Text("Origin: " + task.origin).font(.caption).textSelection(.enabled)
                    Text(task.prompt).textSelection(.enabled)
                }
                if let agent = center.agents.first(where: { $0.id == task.agentID }),
                   let profile = profiles.profile(withID: agent.profileID, for: agent.provider) {
                    Section("Target") {
                        Text(agent.provider.provider.displayName + " · " + profile.displayName)
                        Text(agent.id).font(.caption.monospaced()).textSelection(.enabled)
                        if let thread = task.targetThread { Text(thread).font(.caption).textSelection(.enabled) }
                        if task.phase == .awaitingApproval && center.available(agent) {
                            if agent.provider == .customAPI {
                                Button("Approve API request") { attempt { try center.approveAutomatic(task.id, agent: agent) } }
                                Text("This sends the task to the configured API endpoint. Provider charges may apply. A request with uncertain delivery is never replayed automatically.").font(.caption)
                            } else {
                                Button("Open target profile") { open(agent, profile: profile) }
                                Button("Approve new task conversation") { attempt { try center.approveAutomatic(task.id, agent: agent) } }
                                if let bound = agent.boundThread {
                                    Text("Optional resume target: " + bound).font(.caption).textSelection(.enabled)
                                    Button("Approve resume existing conversation") { attempt { try center.approveAutomatic(task.id, agent: agent, resumeExisting: true) } }
                                }
                                Text("Each new task uses an independent provider WebView. Approving sends the task and automatically returns its correlated final answer to the originating chat.").font(.caption)
                                Button("Approve transfer and copy prompt") {
                                    attempt {
                                        var target: String?
                                        if let store = sessions.existingStore(providerID: agent.provider, profileID: profile.id), store.agentSessionAvailable {
                                            target = AgentProviderAdapter.thread(provider: agent.provider, slot: agent.slot, url: store.webView.url)
                                        }
                                        let text = try center.approveHandoff(task.id, agent: agent, targetThread: target)
                                        UIPasteboard.general.string = text
                                        open(agent, profile: profile)
                                    }
                                }
                                Text("For ChatGPT, open the intended saved conversation first. Paste and send the reviewed task yourself; no existing draft is overwritten.").font(.caption)
                            }
                        }
                        if task.phase == .handedOff && center.available(agent) && agent.provider != .customAPI {
                            Button("Open target profile") { open(agent, profile: profile) }
                        }
                    }
                }
                if task.phase == .handedOff {
                    Section("Result") {
                        Text(agent.provider == .customAPI
                             ? "This task uses the approved API request once. If delivery becomes uncertain, it is not replayed; inspect provider usage before supplying a reviewed result."
                             : "Bound providers capture a correlated final response when available. If the adapter cannot verify completion, record a reviewed manual result.")
                            .font(.caption)
                        TextEditor(text: $result).frame(minHeight: 120)
                        Button("Record manually supplied result") { attempt { try center.recordManualResult(task.id, text: result) } }
                    }
                }
                if let response = task.result {
                    Section("Result review") {
                        Text(task.evidence ?? "Unverified").font(.caption)
                        Text(response).textSelection(.enabled)
                        if task.phase == .completed {
                            Button("Release to originating chat") { attempt { try center.release(task.id) } }
                        }
                    }
                }
                if [.awaitingApproval, .handedOff, .completed].contains(task.phase) {
                    Button("Cancel delegation", role: .destructive) { attempt { try center.cancel(task.id) } }
                }
                Section("Lifecycle") {
                    ForEach(task.events.indices, id: \.self) { i in
                        Text(task.events[i].phase.rawValue + " · " + task.events[i].at.formatted()).font(.caption)
                    }
                }
            } else { Text("Delegation not found.") }
            if !status.isEmpty { Text(status).foregroundColor(.secondary) }
        }.navigationTitle("Delegation")
    }
    private func open(_ agent: ContextPortAgent, profile: AIProfile) {
        providers.selectProvider(agent.provider.provider)
        profiles.selectProfile(profile, for: agent.provider)
        app.openChatGPTTabRequestID = UUID()
    }
    private func attempt(_ work: () throws -> Void) {
        do { try work(); status = "Delegation updated." }
        catch { status = error.localizedDescription }
    }
}

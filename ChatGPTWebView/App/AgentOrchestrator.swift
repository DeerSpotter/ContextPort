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
              !origin.hasPrefix(agent.slot + "|") else { throw NativeFileError("Choose another enrolled, available agent.") }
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
        guard AIFilePermissions.allows("agent_delegate"), available(agent) else { throw NativeFileError("Delegation unavailable or disabled.") }
        try change(id) { task in
            guard task.agentID == agent.id, task.phase == .awaitingApproval else { throw NativeFileError("Delegation already handled.") }
            if agent.provider == .chatGPT {
                guard let targetThread, targetThread.hasPrefix(agent.slot + "|"), targetThread != task.origin else {
                    throw NativeFileError("Open the intended saved ChatGPT target conversation first.")
                }
                guard !tasks.contains(where: { $0.id != id && $0.targetThread == targetThread &&
                    [.handedOff, .completed].contains($0.phase) }) else {
                    throw NativeFileError("Another delegation is active in that target conversation.")
                }
            }
            task.targetThread = targetThread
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
              let task = tasks.first(where: { $0.phase == .handedOff && $0.targetThread == conversation }),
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
    private func publicTask(_ task: AgentDelegation, includeResult: Bool) -> [String: Any] {
        var result: [String: Any] = ["task_id": task.id, "agent_id": task.agentID,
                                     "origin_request_id": task.originRequestID, "phase": task.phase.rawValue]
        if let evidence = task.evidence { result["evidence"] = evidence }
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
                 "adapter": $0.provider == .chatGPT ? "reviewed_handoff_bound_capture" : "reviewed_manual_handoff"]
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
    @AppStorage("device.ai.agents") private var enabled = false
    @State private var status = ""
    var body: some View {
        List {
            Section("Delegation") {
                Toggle("Allow reviewed agent tasks", isOn: $enabled)
                Text("Enroll each signed-in profile yourself. IDs identify enrolled login slots, not provider account credentials. Guests are excluded. Transfers and result releases require local review.").font(.caption)
                if let error = center.storageError { Text(error).foregroundColor(.red) }
                if !status.isEmpty { Text(status).textSelection(.enabled) }
            }
            ForEach(providers.providers) { provider in
                Section(provider.displayName) {
                    ForEach([profiles.primaryProfile(for: provider.id)] + profiles.savedProfiles(for: provider.id)) { profile in
                        let slot = profile.storageID(for: provider.id)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(profile.displayName)
                            if let agent = center.activeAgent(slot: slot) {
                                Text(agent.id).font(.caption.monospaced()).textSelection(.enabled)
                                Button("Copy agent ID") { UIPasteboard.general.string = agent.id }
                                Button("Revoke enrollment", role: .destructive) { attempt { try center.revoke(slot: slot) } }
                            } else {
                                Button("Enroll this signed-in profile") { attempt { try center.enroll(provider: provider.id, profile: profile) } }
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
                            Button("Open target profile") { open(agent, profile: profile) }
                            Button("Approve transfer and copy prompt") {
                                attempt {
                                    var target: String?
                                    if agent.provider == .chatGPT {
                                        guard let store = sessions.existingStore(providerID: agent.provider, profileID: profile.id),
                                              !store.webView.isLoading else { throw NativeFileError("Open and load the target saved chat first.") }
                                        target = ChatHealth.thread(store.webView, agent.slot)
                                    }
                                    let text = try center.approveHandoff(task.id, agent: agent, targetThread: target)
                                    UIPasteboard.general.string = text
                                    open(agent, profile: profile)
                                }
                            }
                            Text("For ChatGPT, open the intended saved conversation first. Paste and send the reviewed task yourself; no existing draft is overwritten.").font(.caption)
                        }
                        if task.phase == .handedOff && center.available(agent) {
                            Button("Open target profile") { open(agent, profile: profile) }
                        }
                    }
                }
                if task.phase == .handedOff {
                    Section("Result") {
                        Text("ChatGPT checks the matching completed turn when its target chat is active. Other providers require a manually supplied result.").font(.caption)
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

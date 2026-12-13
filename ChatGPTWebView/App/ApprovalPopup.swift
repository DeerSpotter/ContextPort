import Foundation
import SwiftUI

// Local decisions are bound to the displayed operation and exact request. General questions are not execution permissions.
// The request is session-local; the existing command ledger retains its final reply.
@MainActor
final class ApprovalRequestCenter: ObservableObject {
    static let shared = ApprovalRequestCenter()
    struct Request: Equatable {
        let id: String
        let conversation: String
        let text: String
        let operation: String
        let stage: String
    }
    @Published private(set) var pending: Request?
    @Published private(set) var decision: Bool?
    private init() {}

    func begin(id: String, conversation: String, text: String, operation: String = "request_approval", stage: String = "question") throws {
        guard ChatHealth.enabled, AIFilePermissions.allows("request_approval"), AIFilePermissions.allows(operation),
              !conversation.isEmpty, UserDefaults.standard.string(forKey: ChatHealth.key) == conversation,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= (operation == "storage_scan" && stage == "release" ? 65536 : 8192), !text.utf8.contains(0) else {
            throw NativeFileError("Approval needs an authorized conversation and a nonempty question up to 8 KiB.")
        }
        guard pending == nil else { throw NativeFileError("Another approval is pending.") }
        decision = nil
        pending = Request(id: id, conversation: conversation, text: text, operation: operation, stage: stage)
    }

    func decide(_ request: Request, approved: Bool) {
        guard pending == request, decision == nil, ChatHealth.enabled,
              AIFilePermissions.allows("request_approval"), AIFilePermissions.allows(request.operation),
              UserDefaults.standard.string(forKey: ChatHealth.key) == request.conversation,
              (!approved || request.stage != "sudo-execute" || AIFilePermissions.allowsReviewedSudo()) else { return }
        decision = approved
    }

    func end(id: String, conversation: String) {
        guard pending?.id == id, pending?.conversation == conversation else { return }
        pending = nil
        decision = nil
    }
}

// This is an in-app native overlay rather than injected HTML or an iOS
// notification. It uses the existing review models and cannot authorize
// unreviewed execution. One exact request/stage at a time; Later is not approval.
struct ApprovalPopupHost: View {
    let active: Bool
    let conversation: String
    @ObservedObject private var files = PendingWriteReview.shared
    @ObservedObject private var tools = CustomToolRegistry.shared
    @ObservedObject private var agents = AgentOrchestrator.shared
    @ObservedObject private var general = ApprovalRequestCenter.shared
    @State private var deferred = Set<String>()
    @State private var error = ""

    private enum Item: Identifiable {
        case file(String)
        case tool(String, Bool)
        case agent(AgentDelegation)
        case question(ApprovalRequestCenter.Request)

        var id: String {
            switch self {
            case .file(let id): return "file:" + id
            case .tool(let id, let result): return "tool:" + id + (result ? ":release" : ":run")
            case .agent(let task): return "agent:" + task.id + ":" + task.phase.rawValue
            case .question(let request): return "question:" + request.id + ":" + request.stage
            }
        }
        var title: String {
            switch self {
            case .file: return "File change approval"
            case .tool(_, let result): return result ? "Review tool result" : "Custom tool approval"
            case .agent(let task): return task.phase == .completed ? "Review agent result" : "Agent delegation approval"
            case .question(let request):
                if ["endpoint_tools", "endpoint_call"].contains(request.operation) { return "Review external endpoint request" }
                if request.operation == "log_capture_start" { return "Approve temporary diagnostic capture" }
                if request.operation == "request_folder" { return "Review folder access" }
                if request.operation == "storage_scan" { return "Approve storage scan and return result" }
                if request.operation == "process_list" { return "Approve process snapshot and return result" }
                if request.operation == "terminal_propose" { return request.stage == "sudo-execute" ? "Review root command (sudo)" : "Review proposed shell command" }
                return "Approval requested"
            }
        }
    }

    private var items: [Item] {
        guard active, ChatHealth.enabled, !conversation.isEmpty else { return [] }
        var result: [Item] = []
        if files.expectedConversation == conversation, let ticket = files.expectedTicket,
           files.outcome?.ticket != ticket {
            result.append(.file(ticket))
        }
        if let item = tools.pending, item.conversation == conversation, !tools.released,
           AIFilePermissions.allows("request_tool") {
            result.append(.tool(item.id, tools.output != nil || tools.error != nil))
        }
        if let request = general.pending, request.conversation == conversation, general.decision == nil,
           AIFilePermissions.allows("request_approval") {
            result.append(.question(request))
        }
        if AIFilePermissions.allows("agent_delegate") {
            result += agents.tasks.reversed().filter {
                $0.origin == conversation && ($0.phase == .awaitingApproval || $0.phase == .completed)
            }.map { Item.agent($0) }
        }
        return result
    }

    var body: some View {
        let pending = items
        let selected = pending.first { !deferred.contains($0.id) }
        return ZStack(alignment: .top) {
            if let item = selected {
                Color.black.opacity(0.35).ignoresSafeArea()
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Image(systemName: "checkmark.shield")
                        Text(item.title).font(.headline)
                        Spacer()
                        Text("\(pending.count) pending").font(.caption).foregroundStyle(.secondary)
                    }
                    ScrollView {
                        review(item)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 440)
                    if !error.isEmpty {
                        Text(verbatim: error).font(.caption).foregroundColor(.red).textSelection(.enabled)
                    }
                    Button("Later — keep request pending") {
                        deferred.insert(item.id)
                        error = ""
                    }.font(.footnote)
                }
                .padding(16)
                .frame(maxWidth: 450)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                .padding(.horizontal, 14)
                .padding(.top, 18)
                .accessibilityIdentifier("contextPortApprovalPopup")
                .id(item.id)
            } else if !pending.isEmpty {
                Button {
                    deferred.removeAll()
                    error = ""
                } label: {
                    Label("\(pending.count) pending approval(s) — review", systemImage: "checkmark.shield")
                        .font(.footnote.weight(.semibold))
                        .padding(10)
                        .background(.regularMaterial, in: Capsule())
                }
                .padding(.top, 8)
                .accessibilityIdentifier("contextPortApprovalReopen")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: pending.map(\.id)) { ids in
            deferred.formIntersection(Set(ids))
            error = ""
        }
    }

    @ViewBuilder private func review(_ item: Item) -> some View {
        switch item {
        case .file:
            PendingWriteControls(inline: true)
        case .tool:
            CustomToolReviewControls(inline: true)
        case .question(let request):
            VStack(alignment: .leading, spacing: 12) {
                Text("Request " + request.id).font(.caption.monospaced())
                Text(verbatim: request.text).textSelection(.enabled)
                if request.operation == "terminal_propose" {
                    Text(request.stage == "sudo-execute" ? "This exact command requests root privileges using OS sudo. It can change system files. Approval also authorizes returning command output to this chat. Authenticate locally when prompted; your saved password is never sent to the chat." : "This is a real shell command. It may read or modify files accessible to ContextPort. Approve only the exact command you intend to run and whose output you want returned to this chat. No privileged helper is used.").font(.caption)
                    if request.stage == "sudo-execute" && !AIFilePermissions.allowsReviewedSudo() {
                        Text("Reviewed sudo is disabled. Reject this request or enable it in Device Permissions.").font(.caption).foregroundColor(.red)
                    }
                } else if ["endpoint_tools", "endpoint_call"].contains(request.operation) {
                    Text("Approval contacts the displayed endpoint using its saved authentication, performs the exact displayed request, and returns the result to this chat. Tools can have remote side effects. Approve only the endpoint and arguments you intend to send.").font(.caption)
                } else if request.operation == "log_capture_start" {
                    Text("Approval starts the displayed current-process live log stream and authorizes automatic return of its bounded report to the originating chat. Collection stops at the deadline or on Stop. No persistent capture file is created.").font(.caption)
                } else if request.operation == "request_folder" {
                    Text("Only approve the folder and access shown above. Reject leaves your current settings unchanged.").font(.caption)
                } else {
                Text(["storage_scan", "process_list"].contains(request.operation) ? "Approval runs this read-only request and automatically returns its metadata to this originating chat provider. No file contents or changes." : "Your decision is returned to this chat only. It does not run a tool, release data or change device permissions.").font(.caption)
                }
                HStack {
                    approvalButton("Reject", destructive: true) { general.decide(request, approved: false) }
                    approvalButton(request.stage == "sudo-execute" ? "Approve root command and authenticate" : request.operation == "terminal_propose" ? "Run exact command and return output" : ["endpoint_tools", "endpoint_call"].contains(request.operation) ? "Contact endpoint and return output" : "Approve", primary: true) { general.decide(request, approved: true) }
                        .disabled(request.stage == "sudo-execute" && !AIFilePermissions.allowsReviewedSudo())
                }
            }
        case .agent(let task):
            agentReview(task)
        }
    }

    @ViewBuilder private func agentReview(_ task: AgentDelegation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Task " + task.id).font(.caption.monospaced()).textSelection(.enabled)
            if let agent = agents.agents.first(where: { $0.id == task.agentID }) {
                Text(agent.provider.provider.displayName).font(.headline)
                Text("Agent " + agent.id).font(.caption.monospaced()).textSelection(.enabled)
                if let target = task.targetThread { Text(verbatim: target).font(.caption).textSelection(.enabled) }
                if task.phase == .awaitingApproval {
                    Text("Exact prompt to send")
                    Text(verbatim: task.prompt).textSelection(.enabled)
                    Text("Approving sends this exact task to the selected provider and automatically returns its correlated final answer to this originating chat.").font(.caption)
                    if agents.available(agent) {
                        approvalButton("Approve new task conversation", primary: true) {
                            attempt(task) { try agents.approveAutomatic(task.id, agent: agent) }
                        }
                        if let target = agent.boundThread {
                            Text("Optional existing conversation: " + target).font(.caption).textSelection(.enabled)
                            approvalButton("Approve resume existing conversation") {
                                attempt(task) { try agents.approveAutomatic(task.id, agent: agent, resumeExisting: true) }
                            }
                        }
                    } else {
                        Text("Agent unavailable. Review its enrolled provider profile.").font(.caption)
                    }
                } else if task.phase == .completed {
                    Text(task.evidence ?? "Unverified result").font(.caption)
                    Text(verbatim: task.result ?? "").textSelection(.enabled)
                    approvalButton("Release result to this chat", primary: true) {
                        attempt(task) { try agents.release(task.id) }
                    }
                }
                approvalButton(task.phase == .completed ? "Reject result" : "Reject delegation", destructive: true) {
                    attempt(task) { try agents.cancel(task.id) }
                }
            } else {
                Text("Agent enrollment unavailable.")
            }
        }
    }

    // Render action labels ourselves rather than rely on the OS bordered
    // button renderer. System text, no icon font, localization key or glyph-only
    // action; the exact same string is exposed to VoiceOver.
    private func approvalButton(_ label: String, primary: Bool = false, destructive: Bool = false,
                                action: @escaping () -> Void) -> some View {
        Button(role: destructive ? .destructive : nil, action: action) {
            Text(verbatim: label)
                .font(.system(.body, design: .default).weight(.semibold))
                .foregroundColor(primary ? .white : destructive ? .red : .primary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.horizontal, 8)
                .background(primary ? Color.accentColor : Color.secondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: label))
    }

    private func attempt(_ task: AgentDelegation, work: () throws -> Void) {
        do {
            guard active, ChatHealth.enabled, AIFilePermissions.allows("agent_delegate"),
                  UserDefaults.standard.string(forKey: ChatHealth.key) == conversation,
                  task.origin == conversation,
                  agents.tasks.contains(where: { $0.id == task.id && $0.phase == task.phase }) else {
                throw NativeFileError("Origin, permission or task changed; review again.")
            }
            try work()
            error = ""
        } catch { self.error = error.localizedDescription }
    }
}

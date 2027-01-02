import SwiftUI
import Foundation
import UIKit
import Combine

// Presentation-only telemetry. The existing watcher and receipt ledger remain
// authoritative. No independent network polling, command parsing or execution.
@MainActor
final class WatcherActivity: ObservableObject {
    static let shared = WatcherActivity()
    struct Observation: Equatable {
        let scope: String
        let streaming: Bool?
        let reason: String
    }
    @Published private(set) var observation: Observation?
    @Published private(set) var scanScope: String?

    func observe(scope: String, streaming: Bool?, reason: String) {
        let next = Observation(scope: scope, streaming: streaming, reason: reason)
        if observation != next { observation = next }
    }
    func clear(profile: String) {
        if observation?.scope.hasPrefix(profile + "|") == true { observation = nil }
    }
    func beginScan(scope: String) { scanScope = scope }
    func endScan(scope: String) {
        if scanScope == scope { scanScope = nil }
    }
}

@MainActor
struct WatcherDrawer: View {
    static let headerHeight: CGFloat = 58
    let scope: String?
    let active: Bool
    let automaticEnabled: Bool
    let typing: Bool
    let maxDetailHeight: CGFloat
    let onWorkspace: () -> Void
    let onSendReport: (String) -> Void
    let reportBusy: Bool
    let reportStatus: String
    let onCopyReport: () -> Void
    let hasCopyReport: Bool

    @ObservedObject private var activity = WatcherActivity.shared
    @ObservedObject private var scrollPause = WatcherScrollPause.shared
    @ObservedObject private var companion = CompanionSession.shared
    @ObservedObject private var agents = AgentOrchestrator.shared
    @ObservedObject private var cloud = CloudWatchCenter.shared
    @AppStorage("device.healthStatus") private var operationStatus = ""
    @AppStorage("device.commandMonitorStatus") private var monitorStatus = ""
    @AppStorage("device.watcherAutoExpand") private var autoExpand = true

    @State private var receipts: [CommandReceiptLedger.Receipt] = []
    @State private var receiptError = ""
    @State private var expandedHeight: CGFloat = 0
    @GestureState private var dragDelta: CGFloat = 0
    @State private var automaticOpening = false
    @State private var userAdjustedDuringWork = false
    @State private var inWorkCycle = false

    private var observation: WatcherActivity.Observation? {
        guard let scope, activity.observation?.scope == scope else { return nil }
        return activity.observation
    }
    private var scanning: Bool {
        guard let scope else { return false }
        return activity.scanScope == scope
    }
    private var working: Bool {
        active && automaticEnabled && (observation?.streaming == true || scanning)
    }
    private var detailHeight: CGFloat {
        min(maxDetailHeight, max(0, min(expandedHeight, maxDetailHeight) + dragDelta))
    }
    private var latest: CommandReceiptLedger.Receipt? { receipts.first }
    private var scopedAgents: [AgentDelegation] {
        guard let scope else { return [] }
        return Array(agents.tasks.filter { $0.origin == scope }.prefix(8))
    }
    private var scopedWatches: [CloudWatchRecord] {
        guard let scope else { return [] }
        return Array(cloud.records.filter { $0.conversation == scope && $0.endpoint == cloud.endpoint }.prefix(8))
    }
    private var headline: String {
        if scanning { return "ContextPort command activity" }
        if observation?.streaming == true { return "GPT response in progress" }
        if observation != nil, !operationStatus.isEmpty { return operationStatus }
        return "ContextPort Watcher"
    }
    private var subtitle: String {
        if scope == nil { return "Open a saved ChatGPT conversation to watch its activity." }
        if scrollPause.manuallyPaused { return scrollPause.status }
        if !automaticEnabled { return "Automatic requests disabled" }
        if !active { return "Watcher presentation paused" }
        if scrollPause.isPaused { return scrollPause.status }
        guard observation != nil || scanning else { return "Waiting for rendered chat observation" }
        return monitorStatus.isEmpty ? (observation?.reason ?? "Waiting for rendered chat observation") : monitorStatus
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button {
                        if scrollPause.manuallyPaused { scrollPause.resumeManually() }
                        else { scrollPause.pauseManually() }
                    } label: {
                        Group {
                            if scrollPause.manuallyPaused {
                                Image(systemName: "play.circle.fill").foregroundStyle(Color.orange)
                            } else if scrollPause.isPaused && active && automaticEnabled {
                                Image(systemName: "pause.circle.fill").foregroundStyle(.secondary)
                            } else if working {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: companion.sampleVerified ? "checkmark.circle.fill" : "exclamationmark.circle")
                                    .foregroundStyle(companion.sampleVerified ? Color.green : Color.secondary)
                            }
                        }
                        .frame(minWidth: 28, minHeight: 38)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(scrollPause.manuallyPaused ? "Resume watcher" : "Manually pause watcher")
                    .accessibilityIdentifier("contextPortWatcherManualPause")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(headline).font(.caption.weight(.semibold)).lineLimit(1)
                        Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 40)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 16, coordinateSpace: .global)
                        .onChanged { value in
                            if value.translation.height >= 24 && value.translation.height > abs(value.translation.width) {
                                scrollPause.pauseManually()
                            }
                        }
                        .onEnded { value in
                            if value.translation.height <= -24 && -value.translation.height > abs(value.translation.width) {
                                scrollPause.resumeManually()
                            }
                        })
                    .accessibilityAction(named: Text("Pause watcher")) { scrollPause.pauseManually() }
                    .accessibilityAction(named: Text("Resume watcher")) { scrollPause.resumeManually() }
                    Button { setUserHeight(detailHeight > 0 ? 0 : suggestedHeight) } label: {
                        Image(systemName: detailHeight > 0 ? "chevron.up" : "chevron.down")
                            .frame(width: 36, height: 38)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(detailHeight > 0 ? "Collapse watcher" : "Expand watcher")
                    .accessibilityIdentifier("contextPortWatcherExpand")
                    Button {
                        onSendReport(reportSnapshot())
                    } label: {
                        Image(systemName: "paperplane").frame(width: 36, height: 38)
                    }
                    .buttonStyle(.plain)
                    .disabled(!active || scope == nil || reportBusy || scanning)
                    .accessibilityLabel("Send watcher report to chat")
                    .accessibilityIdentifier("contextPortSendWatcherReport")
                    Button(action: onWorkspace) {
                        Image(systemName: "square.grid.2x2").frame(width: 44, height: 38)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Component Workspace")
                    .accessibilityIdentifier("contextPortWorkspace")
                }
                .padding(.horizontal, 8)
                .frame(height: 40)
                // Drag the handle only. The detail pane can scroll without
                // interfering with the underlying chat's touch targets.
                Capsule().fill(Color.secondary.opacity(0.6))
                    .frame(width: 42, height: 4)
                    .frame(maxWidth: .infinity).frame(height: 18)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global)
                        .updating($dragDelta) { value, delta, _ in delta = value.translation.height }
                        .onEnded { value in
                            let proposed = min(expandedHeight, maxDetailHeight) + value.translation.height
                            setUserHeight(proposed < 32 ? 0 : proposed)
                        })
                    .accessibilityElement()
                    .accessibilityLabel("Watcher panel height")
                    .accessibilityValue(detailHeight > 0 ? "Expanded" : "Collapsed")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: setUserHeight(expandedHeight + 100)
                        case .decrement: setUserHeight(max(0, expandedHeight - 100))
                        @unknown default: break
                        }
                    }
                    .accessibilityIdentifier("contextPortWatcherDragHandle")
            }
            .frame(height: Self.headerHeight)
            if detailHeight > 0 {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        overview
                        reportActions
                        if let latest { currentCommand(latest) }
                        if !receipts.isEmpty { commandHistory }
                        if !scopedAgents.isEmpty { agentHistory }
                        if !scopedWatches.isEmpty { cloudHistory }
                        if !receiptError.isEmpty {
                            Text(receiptError).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                        }
                        Toggle("Expand automatically while GPT works", isOn: $autoExpand)
                            .font(.caption)
                        WatcherScrollPauseControls()
                        Text("Swipe down on the watcher status text to pause the watcher and its timer; swipe up or tap the play icon to resume. The lower handle still adjusts panel height. Live on-device status only; no inferred progress percentage or private reasoning.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: detailHeight)
                .accessibilityIdentifier("contextPortWatcherDetails")
            }
        }
        .background(.regularMaterial)
        .clipShape(UnevenWatcherShape(expanded: detailHeight > 0))
        .overlay(alignment: .bottom) { Divider() }
        .shadow(color: detailHeight > 0 ? .black.opacity(0.16) : .clear, radius: 8, x: 0, y: 4)
        .onAppear { reloadReceipts(); reconcileAutoOpen() }
        .onChange(of: scope) { _ in
            expandedHeight = 0; automaticOpening = false; userAdjustedDuringWork = false; inWorkCycle = false
            reloadReceipts(); reconcileAutoOpen()
        }
        .task(id: working) {
            if working {
                if !inWorkCycle { userAdjustedDuringWork = false; inWorkCycle = true }
                reconcileAutoOpen()
            } else {
                // The response-to-command-to-result transition can briefly go
                // idle. Do not reset the user's collapsed position in that gap.
                do { try await Task.sleep(nanoseconds: 2_500_000_000) }
                catch { return }
                guard !Task.isCancelled else { return }
                if scrollPause.isPaused { return }
                if automaticOpening { collapseAutomatic() }
                userAdjustedDuringWork = false
                inWorkCycle = false
            }
        }
        .onChange(of: scrollPause.isPaused) { _ in reconcileAutoOpen() }
        .onChange(of: typing) { _ in reconcileAutoOpen() }
        .onChange(of: autoExpand) { _ in reconcileAutoOpen() }
        .onChange(of: maxDetailHeight) { _ in reconcileAutoOpen() }
        .onReceive(NotificationCenter.default.publisher(for: CommandReceiptLedger.didChange)
            .receive(on: RunLoop.main)) { _ in reloadReceipts() }
    }

    private var suggestedHeight: CGFloat { min(maxDetailHeight, 330) }
    private func setUserHeight(_ requested: CGFloat) {
        automaticOpening = false
        if working || inWorkCycle { userAdjustedDuringWork = true }
        withAnimation(.easeOut(duration: 0.18)) {
            expandedHeight = min(maxDetailHeight, max(0, requested))
        }
    }
    private func collapseAutomatic() {
        automaticOpening = false
        withAnimation(.easeOut(duration: 0.18)) { expandedHeight = 0 }
    }
    private func reconcileAutoOpen() {
        guard !scrollPause.isPaused else { return }
        guard autoExpand, working, !typing, maxDetailHeight >= 70 else {
            if automaticOpening { collapseAutomatic() }
            return
        }
        guard !userAdjustedDuringWork, expandedHeight == 0 else { return }
        automaticOpening = true
        withAnimation(.easeOut(duration: 0.18)) { expandedHeight = suggestedHeight }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Live activity").font(.headline)
            statusRow("Assistant response", observation.map { value in
                value.streaming.map { $0 ? "Streaming" : "Not streaming" } ?? "Unknown"
            } ?? "Not observed", icon: "bubble.left.and.bubble.right")
            statusRow("Local command", scanning ? "In progress" : "Not executing", icon: "terminal")
            statusRow("MCP / WebDAV", companion.sampleVerified ? "Verified" : "Not verified", icon: "server.rack")
            Text(subtitle).font(.caption).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
    }
    private var reportActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                onSendReport(reportSnapshot())
            } label: {
                Label("Send watcher report to chat", systemImage: "paperplane")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!active || scope == nil || reportBusy || scanning)
            if reportBusy { ProgressView("Preparing / sending report") }
            if !reportStatus.isEmpty {
                Text(reportStatus).font(.caption).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if hasCopyReport {
                Button("Copy last report", action: onCopyReport).font(.caption)
            }
            Text("Sends only local status, command metadata and chat structure. No screenshots, file contents, retained results, prompts or credentials.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func reportSnapshot() -> String {
        var lines: [String] = [
            "Watcher: " + subtitle,
            "Observation: " + (observation?.reason ?? "Unavailable"),
            "Streaming: " + (observation?.streaming.map { $0 ? "true" : "false" } ?? "unknown"),
            "Local execution: " + (scanning ? "active" : "idle"),
            "MCP / WebDAV: " + (companion.sampleVerified ? "verified" : "not verified"),
            "Automatic requests: " + (automaticEnabled ? "enabled" : "disabled")
        ]
        if !receiptError.isEmpty { lines.append(receiptError) }
        for item in receipts {
            let id = item.key.split(separator: "|").last.map(String.init) ?? "unknown"
            let time = ISO8601DateFormatter().string(from: item.updated ?? item.timestamp)
            let result = outcome(item) ?? "outcome unknown"
            lines.append("Receipt: " + [id, item.operation, item.phase.rawValue, result, time].joined(separator: " | "))
        }
        for task in scopedAgents {
            let provider = agents.agents.first { $0.id == task.agentID }?.provider.rawValue ?? "Agent"
            lines.append("Agent: " + provider + " | " + task.phase.rawValue)
        }
        for watch in scopedWatches {
            let state = watch.remote?.state ?? "unknown"
            lines.append("Cloud watch: " + state + " | " + (watch.remote?.result.conclusion ?? "no conclusion"))
        }
        return lines.joined(separator: "\n")
    }

    private func statusRow(_ title: String, _ value: String, icon: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20)
            Text(title).font(.caption)
            Spacer(minLength: 8)
            Text(value).font(.caption.weight(.medium)).multilineTextAlignment(.trailing)
        }
    }
    private func phaseText(_ phase: CommandReceiptLedger.Phase) -> String {
        switch phase {
        case .claimed: return "Claim recorded"
        case .running: return "Execution recorded"
        case .awaitingApproval: return "Awaiting approval"
        case .completed: return "Result retained"
        case .drafted: return "Reply prepared"
        case .submitting: return "Delivery unverified"
        case .delivered: return "Delivery verified"
        }
    }
    private func phaseIndex(_ phase: CommandReceiptLedger.Phase) -> Int {
        switch phase {
        case .claimed: return 0
        case .running, .awaitingApproval: return 1
        case .completed: return 2
        case .drafted, .submitting: return 3
        case .delivered: return 4
        }
    }
    private func outcome(_ item: CommandReceiptLedger.Receipt) -> String? {
        item.succeeded.map { $0 ? "Operation succeeded" : "Operation failed / rejected" }
    }
    private func currentCommand(_ item: CommandReceiptLedger.Receipt) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Latest command").font(.headline)
            Text(item.operation).font(.subheadline.weight(.semibold))
            if let id = item.key.split(separator: "|").last {
                Text(String(id)).font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            let stages = ["Claim", "Execution / approval", "Retain result", "Prepare / send", "Verify delivery"]
            ForEach(stages.indices, id: \.self) { index in
                HStack(spacing: 8) {
                    Image(systemName: index < phaseIndex(item.phase) || (index == 4 && item.phase == .delivered) ? "checkmark.circle.fill" :
                            index == phaseIndex(item.phase) ? "circle.inset.filled" : "circle")
                        .foregroundStyle(index < phaseIndex(item.phase) || (index == 4 && item.phase == .delivered) ? Color.green : Color.secondary)
                    Text(stages[index]).font(.caption)
                    Spacer()
                    if index == phaseIndex(item.phase) { Text(phaseText(item.phase)).font(.caption2).foregroundStyle(.secondary) }
                }
            }
            if let result = outcome(item) {
                Text(result).font(.caption.weight(.semibold))
                    .foregroundStyle(item.succeeded == true ? Color.green : Color.red)
            }
            if item.phase != .delivered && !scanning {
                Text("Saved receipt, not proof of active execution. Check retained results before retrying.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
    }
    private var commandHistory: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent commands").font(.headline)
            ForEach(receipts, id: \.key) { item in
                VStack(alignment: .leading, spacing: 2) {
                    statusRow(item.operation, phaseText(item.phase), icon: "list.bullet.rectangle")
                    HStack {
                        Text((item.updated ?? item.timestamp).formatted(date: .omitted, time: .standard))
                        if let result = outcome(item) { Text(result) }
                    }.font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
    private var agentHistory: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Delegated agents").font(.headline)
            ForEach(scopedAgents) { task in
                let provider = agents.agents.first { $0.id == task.agentID }?.provider.rawValue ?? "Agent"
                statusRow(provider, task.phase.rawValue, icon: "person.2")
                if let transport = task.transport { Text(transport).font(.caption2).foregroundStyle(.secondary) }
            }
        }
    }
    private var cloudHistory: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Cloud watches").font(.headline)
            ForEach(scopedWatches) { watch in
                statusRow(watch.title, watch.remote?.state ?? (watch.registrationPending ? "Registration pending" : "Unknown"), icon: "cloud")
                if let conclusion = watch.remote?.result.conclusion { Text(conclusion).font(.caption2).foregroundStyle(.secondary) }
                if let issue = watch.issue { Text(issue).font(.caption2).foregroundStyle(.red).textSelection(.enabled) }
            }
        }
    }
    private func reloadReceipts() {
        guard let scope else { receipts = []; receiptError = ""; return }
        do {
            // Read only local durable state on actual ledger notifications.
            // Do not expose the retained report payload in this panel.
            let entries = try CommandReceiptLedger.deviceLedger().read()
            receipts = Array(entries.values.filter { $0.key.hasPrefix(scope + "|") }
                .sorted { ($0.updated ?? $0.timestamp) > ($1.updated ?? $1.timestamp) }.prefix(8))
                .map { receipt in
                    var metadata = receipt
                    metadata.report = nil
                    return metadata
                }
            receiptError = ""
        } catch {
            receipts = []
            receiptError = "Command receipts unavailable: " + error.localizedDescription
        }
    }
}

// iOS 16-compatible shape, rather than iOS 17 UnevenRoundedRectangle.
private struct UnevenWatcherShape: Shape {
    let expanded: Bool
    func path(in rect: CGRect) -> Path {
        Path(UIBezierPath(roundedRect: rect, byRoundingCorners: [.bottomLeft, .bottomRight],
                          cornerRadii: CGSize(width: expanded ? 14 : 0, height: expanded ? 14 : 0)).cgPath)
    }
}

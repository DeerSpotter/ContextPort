import WebKit
import SwiftUI
import UIKit

// Reference state shared with the in-flight monitor; SwiftUI view values are snapshots.
private final class ChatPresentationGate: ObservableObject {
    var visible = false
}

struct AIChatTabView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var providerManager: AIProviderManager
    @EnvironmentObject private var profileManager: ChatGPTProfileManager
    @EnvironmentObject private var sessionPool: ChatGPTProfileSessionPool
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var actionBridge: ChatActionBridge
    let isChatActive: Bool
    let onOpenWorkspace: () -> Void
    @State private var manualScanTask: Task<Void, Never>?
    @State private var watcherReportTask: Task<Void, Never>?
    @State private var watcherReportStatus = ""
    @State private var watcherLastReport = ""
    @State private var watcherReportScope = ""
    @State private var watcherReportToken = UUID()
    @StateObject private var commandPresentation = ChatPresentationGate()
    @ObservedObject private var scrollPause = WatcherScrollPause.shared
    @ObservedObject private var fileReview = PendingWriteReview.shared
    @ObservedObject private var customReview = CustomToolRegistry.shared
    private var chatIsPresented: Bool { isChatActive && scenePhase == .active && !devicePanel }
    private var canPresentCommand: Bool { !scrollPause.disabled && chatIsPresented }
    @AppStorage("device.healthThread") private var healthThread = ""
    @AppStorage("device.nativeFileGrant") private var nativeFileGrant = Data()
    @AppStorage("device.autoStart") private var automaticCompanion = true
    @AppStorage("device.automaticRequests") private var automaticRequests = true
    @Binding var devicePanel: Bool
    @AppStorage("device.commandMonitorStatus") private var monitorStatus = "Monitor has not started."
    @AppStorage("device.healthStatus") private var commandStatus = ""
    @State private var deviceReport = ""
    @State private var deviceStage = ""
    @State private var runtimeSummary = ""
    @State private var deviceBusy = false
    @State private var isSavingContext = false
    @State private var isPastingContext = false
    @State private var isAttachingFiles = false
    @State private var watcherAvailableHeight: CGFloat = 0
    @State private var recoveryID = UUID()
    @State private var refreshTask: Task<Void, Never>?
    @State private var stagedChat: ChatGPTWebViewStore?
    @State private var refreshProgress = ""
    @State private var refreshFailure = ""
    @State private var pageFailure = ""
    @State private var isKeyboardVisible = false
    @State private var isShowingSaveContextOptions = false
    @State private var isShowingMemoryRevisionPicker = false
    @State private var isShowingNewMemoryNameEditor = false
    @State private var pendingNewMemoryExport: ChatConversationExportResult?
    @State private var pendingNewMemoryName = ""
    @State private var detectedNewMemoryName = ""
    @State private var pendingPasteContextText: String?
    @State private var pendingAttachFileURLs: [URL] = []
    @State private var pendingPasteContextID = UUID()
    @State private var sourceMemoryIDs: [UUID] = []
    @State private var sourceMemorySessionID: String?
    @State private var lastProviderID = AIProviderID.chatGPT
    @State private var lastProfileID = ChatGPTProfile.primaryID

    private var canWatchPage: Bool {
        chatIsPresented && provider.id == .chatGPT
    }

    // The native viewport stays mounted across a refresh of this session.
    private var presentedChat: some View {
        let active = webViewStore
        return SecureChatGPTWebView(store: active, staged: stagedChat)
        .id(activeSessionID)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: [activeSessionID, recoveryID.uuidString, String(canWatchPage), String(isKeyboardVisible)]) {
            // Restart measurements on a keyboard transition. The native view
            // checks actual focus so a missed dismissal cannot stop monitoring.
            guard canWatchPage else { return }
            await active.watchVisibleChat { target, page in
                guard refreshTask == nil, active === webViewStore, active.webView.url == target,
                      !active.ownsKeyboard, !Task.isCancelled else { return }
                hardRefreshCurrentSession(repairing: page)
            } report: { detail in
                guard refreshTask == nil, active === webViewStore, !Task.isCancelled else { return }
                pageFailure = detail
                if detail.isEmpty && active.lastAutomaticRepair != nil { refreshFailure = "" }
                if !detail.isEmpty {
                    DeveloperLiveInterceptorModel.native("webview", "page_check_failed", detail: detail)
                }
            }
        }
        .overlay(alignment: .top) {
            if stagedChat != nil {
                HStack {
                    ProgressView()
                    Text(refreshProgress).font(.footnote)
                    Button("Cancel") {
                        active.lastAutomaticRepair = active.refreshTarget
                        cancelRefresh()
                        appModel.statusMessage = "Refresh cancelled. Kept the current chat."
                    }
                    .accessibilityIdentifier("cancelChatRefresh")
                }
                .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            } else if !refreshFailure.isEmpty || !pageFailure.isEmpty {
                HStack {
                    Text(refreshFailure.isEmpty ? pageFailure : refreshFailure)
                        .font(.footnote).accessibilityIdentifier("chatRefreshFailure")
                    Button("Retry") { hardRefreshCurrentSession() }
                    Button { refreshFailure = ""; pageFailure = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Dismiss refresh error")
                }
                .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    var body: some View {
        presentedChat
            .onReceive(NotificationCenter.default.publisher(for: ChatHealth.authorize)) { _ in
                guard !scrollPause.disabled else { return }
                ChatHealth.bind(webViewStore.webView, activeSessionID)
            }
            // The monitor activates the current route itself. Do not restart
            // it simply because activation changed the active chat or folder.
            // Do not cancel a claimed request merely because iOS suspends the scene.
            // The shared presentation gate pauses scanning and delivery until active.
            .task(id: [activeSessionID, recoveryID.uuidString, String(automaticCompanion && automaticRequests), String(scrollPause.disabled)]) {
                guard !scrollPause.disabled else { return }
                guard provider.id == .chatGPT else { ChatHealth.monitorStatus("Unsupported provider."); return }
                guard automaticCompanion && automaticRequests else {
                    WatcherActivity.shared.clear(profile: activeSessionID)
                    ChatHealth.monitorStatus("Automatic requests are disabled.")
                    return
                }
                let gate = commandPresentation
                gate.visible = canPresentCommand
                let web = webViewStore.webView
                await ChatHealth.monitor(web, activeSessionID, canPresent: { gate.visible && WatcherScrollPause.shared.permits(web) })
            }
            .ignoresSafeArea(provider.id == .chatGPT ? [] : .keyboard, edges: .bottom)
            .onAppear {
                if provider.id == .chatGPT { scrollPause.activate(webViewStore.webView) }
                commandPresentation.visible = canPresentCommand
                lastProviderID = provider.id
                lastProfileID = activeProfile.id
                handleActiveSessionAppearance()
                handlePendingMemoryStart()
                acceptToolDraft()
                syncRibbonReadiness()
            }
            .onChange(of: scrollPause.disabled) { disabled in
                commandPresentation.visible = canPresentCommand
                if disabled {
                    resetWatcherReport()
                    manualScanTask?.cancel()
                    WatcherActivity.shared.clear(profile: activeSessionID)
                    actionBridge.scanStatus = "Command watcher disabled in Settings."
                } else if provider.id == .chatGPT {
                    scrollPause.activate(webViewStore.webView)
                    actionBridge.scanStatus = ""
                }
            }
            .onChange(of: activeSessionID) { _ in
                if provider.id == .chatGPT { scrollPause.activate(webViewStore.webView) }
                else { scrollPause.clearActive() }
                resetWatcherReport()
                manualScanTask?.cancel()
                ChatHealth.clearActiveConversation()
                let previousProviderID = lastProviderID
                let previousProfileID = lastProfileID
                lastProviderID = provider.id
                lastProfileID = activeProfile.id
                handleSessionChange(
                    fromProviderID: previousProviderID,
                    previousProfileID: previousProfileID
                )
            }
            .onChange(of: healthThread) { _ in resetWatcherReport() }
            .onChange(of: appModel.openChatGPTTabRequestID) { _ in
                handlePendingMemoryStart()
            }
            .onChange(of: actionBridge.actionRequestID) { _ in
                handleRibbonActionRequest()
            }
            .onChange(of: canWatchPage) { visible in
                if !visible && refreshTask != nil { cancelRefresh() }
            }
            .onChange(of: chatIsPresented) { visible in
                setTypingPriority(visible && webViewStore.ownsKeyboard)
            }
            .onChange(of: canPresentCommand) { visible in
                commandPresentation.visible = visible
            }
            .onDisappear {
                setTypingPriority(false)
                cancelRefresh()
                scrollPause.deactivate(webViewStore.webView)
                commandPresentation.visible = false
                resetWatcherReport()
                manualScanTask?.cancel()
            }
            .onChange(of: appModel.toolDraft) { _ in
                acceptToolDraft()
            }
            .onChange(of: pendingPasteContextText) { _ in
                acceptToolDraft()
                syncRibbonReadiness()
            }
            .onChange(of: pendingAttachFileURLs) { _ in
                acceptToolDraft()
                syncRibbonReadiness()
            }
            .onChange(of: scenePhase) { newPhase in
                commandPresentation.visible = !scrollPause.disabled && newPhase == .active && isChatActive && !devicePanel
                DeveloperLiveInterceptorModel.native("app", "scene_phase", detail: String(describing: newPhase))
                if newPhase == .active {
                    if !scrollPause.disabled { ChatHealth.noteForegroundResume() }
                    return
                }
                guard newPhase == .inactive || newPhase == .background else { return }
                persistAllLiveProfileSessions()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification)) { _ in
                setTypingPriority(chatIsPresented && webViewStore.ownsKeyboard)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                setTypingPriority(chatIsPresented && webViewStore.ownsKeyboard)
            }
            // Reserve only the compact header. The expanded watcher floats
            // over the page, so dragging never changes the WebView layout.
            .safeAreaInset(edge: .top, spacing: 0) {
                if !scrollPause.disabled && !devicePanel {
                    Color.clear.frame(height: WatcherDrawer.headerHeight)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { watcherAvailableHeight = geometry.size.height }
                        .onChange(of: geometry.size.height) { watcherAvailableHeight = $0 }
                }
                .allowsHitTesting(false)
            }
            .overlay(alignment: .top) {
                if !scrollPause.disabled && !devicePanel {
                        WatcherDrawer(
                            scope: provider.id == .chatGPT && !healthThread.isEmpty &&
                                ChatHealth.thread(webViewStore.webView, activeSessionID) == healthThread ? healthThread : nil,
                            active: canPresentCommand,
                            automaticEnabled: automaticCompanion && automaticRequests,
                            typing: isKeyboardVisible,
                            maxDetailHeight: min(460, max(0, watcherAvailableHeight - WatcherDrawer.headerHeight - 48)),
                            onWorkspace: onOpenWorkspace,
                            onSendReport: sendWatcherSnapshot,
                            reportBusy: watcherReportTask != nil,
                            reportStatus: watcherReportScope == healthThread ? watcherReportStatus : "",
                            onCopyReport: {
                                guard watcherReportScope == healthThread else { return }
                                UIPasteboard.general.string = watcherLastReport
                                watcherReportStatus = "Copied watcher report."
                            },
                            hasCopyReport: watcherReportScope == healthThread && !watcherLastReport.isEmpty
                        )
                        .id(activeSessionID + "|" + healthThread)
                        .frame(maxWidth: .infinity, alignment: .top)
                        .contentShape(Rectangle())
                }
            }
            // Approval controls are outside the watcher overlay and keep
            // their existing visible presentation and execution gate.
            .safeAreaInset(edge: .top, spacing: 0) {
                if canPresentCommand && !scrollPause.isPaused && automaticCompanion && automaticRequests && provider.id == .chatGPT &&
                   ChatHealth.thread(webViewStore.webView, activeSessionID) == healthThread && !healthThread.isEmpty {
                    if fileReview.expectedTicket != nil && fileReview.expectedConversation == healthThread && fileReview.outcome == nil {
                        PendingWriteControls(inline: true)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.regularMaterial)
                            .accessibilityIdentifier("inlineFileApproval")
                    } else if customReview.pending?.conversation == healthThread && !customReview.released {
                        CustomToolReviewControls(inline: true)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.regularMaterial)
                            .accessibilityIdentifier("inlineToolApproval")
                    }
                }
            }
            .allowsHitTesting(!devicePanel)
            .accessibilityHidden(devicePanel)
            .overlay {
                if devicePanel {
                NavigationStack {
                    ComponentWorkspaceView(serverNavigation: AnyView(serverNavigation))
                        .toolbar {
                            ToolbarItem(placement: .navigationBarTrailing) {
                                Button("Done") { devicePanel = false }
                                    .accessibilityIdentifier("contextPortConnectDone")
                            }
                        }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemBackground))
                }
            }
            .confirmationDialog(
                "Save Context",
                isPresented: $isShowingSaveContextOptions,
                titleVisibility: .visible
            ) {
                ForEach(sourceMemoryEntries) { entry in
                    Button("Add Revision to \"\(entry.title)\"") {
                        saveCurrentChatAsRevision(to: entry)
                    }
                }

                if !appModel.localMemoryEntries.isEmpty {
                    Button("Choose Existing Memory") {
                        isShowingMemoryRevisionPicker = true
                    }
                }

                Button("Save as New Memory") {
                    prepareNewMemorySave()
                }

                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Add this full chat as a new revision of an existing Memory, or create a new Memory.")
            }
            .sheet(isPresented: $isShowingMemoryRevisionPicker) {
                MemoryRevisionDestinationPicker(entries: appModel.localMemoryEntries) { entry in
                    isShowingMemoryRevisionPicker = false
                    saveCurrentChatAsRevision(to: entry)
                }
            }
            .sheet(isPresented: $isShowingNewMemoryNameEditor) {
                NewMemoryNameEditor(
                    detectedChatName: detectedNewMemoryName,
                    memoryName: $pendingNewMemoryName,
                    onSave: savePendingNewMemory,
                    onCancel: cancelPendingNewMemorySave
                )
            }
    }

    private var provider: AIProvider {
        providerManager.activeProvider
    }

    private var activeProfile: ChatGPTProfile {
        profileManager.activeProfile(for: provider.id)
    }

    private var activeSessionID: String {
        "\(provider.id.rawValue)::\(activeProfile.id)"
    }

    private var webViewStore: ChatGPTWebViewStore {
        let providerID = provider.id
        return sessionPool.store(
            for: provider,
            profile: activeProfile,
            onDetectedDisplayName: { profileID, displayName in
                profileManager.updateDetectedDisplayName(
                    displayName,
                    for: profileID,
                    providerID: providerID
                )
            }
        )
    }

    private var sourceMemoryEntries: [LocalMemoryEntry] {
        guard sourceMemorySessionID == activeSessionID else { return [] }
        return sourceMemoryIDs.compactMap { id in
            appModel.localMemoryEntries.first(where: { $0.id == id })
        }
    }

    private func resetWatcherReport() {
        watcherReportToken = UUID()
        watcherReportTask?.cancel()
        watcherReportTask = nil
        watcherReportStatus = ""
        watcherLastReport = ""
        watcherReportScope = ""
    }

    private func sendWatcherSnapshot(_ snapshot: String) {
        guard watcherReportTask == nil, canPresentCommand, provider.id == .chatGPT else { return }
        let web = webViewStore.webView
        let session = activeSessionID
        guard let url = web.url, let scope = ChatHealth.thread(web, session), scope == healthThread else { return }
        let gate = commandPresentation
        let token = UUID()
        watcherReportToken = token
        watcherReportScope = scope
        watcherReportStatus = "Collecting current watcher and composer state…"
        watcherReportTask = Task { @MainActor in
            defer { if watcherReportToken == token { watcherReportTask = nil } }
            var lines = [
                "CONTEXTPORT_WATCHER_REPORT",
                "id=" + token.uuidString,
                "build=" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"),
                "commit=" + (Bundle.main.object(forInfoDictionaryKey: "ContextPortSourceCommit") as? String ?? "unknown"),
                snapshot
            ]
            // Use the existing allowlisted structural probe even when command
            // recognition fails. No message bodies or arbitrary attribute values.
            do {
                let data = try await LiveUIInspection.capture(web, profile: session, expectedURL: url)
                if data.count <= 49152 {
                    lines.append("ui_structure_json:")
                    lines.append(String(decoding: data, as: UTF8.self))
                } else { lines.append("UI structure exceeds report limit.") }
            } catch {
                lines.append("UI structure unavailable: " + error.localizedDescription)
            }
            guard !Task.isCancelled, watcherReportToken == token, gate.visible,
                  web.url == url, ChatHealth.thread(web, session) == scope else { return }
            let report = lines.joined(separator: "\n")
            watcherLastReport = report
            watcherReportStatus = "Sending watcher report to this chat…"
            let result = await ChatHealth.sendWatcherReport(report, in: web, profile: session,
                expectedURL: url, canPresent: { gate.visible })
            guard watcherReportToken == token, ChatHealth.thread(web, session) == scope else { return }
            watcherReportStatus = result
            appModel.statusMessage = result
        }
    }

    private func syncRibbonReadiness() {
        actionBridge.updatePendingState(
            pasteContext: pendingPasteContextText != nil,
            attachments: !pendingAttachFileURLs.isEmpty
        )
    }

    private func handleRibbonActionRequest() {
        guard let action = actionBridge.requestedAction else { return }

        switch action {
        case .saveContext:
            presentSaveContextChoices()
        case .insertStarterPrompt:
            guard !isPastingContext else { return }
            isPastingContext = true
            Task { @MainActor in
                defer { isPastingContext = false }
                let inserted = await webViewStore.injectComposerText(ChatHealth.toolInstructions, appendOnce: true)
                appModel.statusMessage = inserted
                    ? "AI starter prompt is in the composer. Review and send."
                    : "Could not insert the starter prompt. Check the composer and try again."
            }
        case .pasteContext:
            guard let pendingPasteContextText else {
                appModel.statusMessage = "No saved context is waiting to be pasted."
                return
            }
            pastePendingContext(pendingPasteContextText)
        case .attachFiles:
            guard !pendingAttachFileURLs.isEmpty else {
                appModel.statusMessage = "No Memory attachments are waiting."
                return
            }
            attachPendingFiles(pendingAttachFileURLs)
        case .refresh:
            hardRefreshCurrentSession()
        case .stop:
            cancelRefresh()
            webViewStore.stopCurrentActivity()
            appModel.statusMessage = "Stopped current \(provider.displayName) activity."
        case .scrollToBottom:
            webViewStore.scrollCurrentConversationToBottom()
            appModel.statusMessage = "Scrolled \(provider.displayName) to the bottom."
        case .scanLatestCommand:
            guard !scrollPause.disabled else { return }
            DeveloperLiveInterceptorModel.native("ribbon", "scan_last_command", detail: "User tapped Scan Last Command.", sessionID: activeSessionID)
            guard provider.id == .chatGPT else {
                actionBridge.scanStatus = "Command scanning currently supports ChatGPT."
                return
            }
            guard !actionBridge.scanInProgress else {
                actionBridge.scanStatus = "Command scan is in progress…"
                return
            }
            let web = webViewStore.webView
            let session = activeSessionID
            actionBridge.scanInProgress = true
            actionBridge.scanStatus = "Reading latest assistant response…"
            manualScanTask = Task { @MainActor in
                defer {
                    actionBridge.scanInProgress = false
                    manualScanTask = nil
                }
                let gate = commandPresentation
                let result = await ChatHealth.scanOnce(web, session, canPresent: { gate.visible }, onProgress: { message in
                    actionBridge.scanStatus = message
                })
                actionBridge.scanStatus = result
                appModel.statusMessage = result
            }
        }
    }


    // The workspace owns layout and service status; the existing server form is
    // now a destination rather than the first screen of the server overlay.
    private var serverNavigation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Server tools").font(.headline)
            serverLink("Performance Profiler", symbol: "gauge") { PerformanceProfilerView() }
            serverLink("Watcher Settings", symbol: "timer") {
                Form { Section("Scroll protection") { WatcherScrollPauseControls() } }
                    .navigationTitle("Watcher Settings")
            }
            serverLink("Connection & Diagnostics", symbol: "stethoscope") {
                serverDiagnostics
            }
            .accessibilityIdentifier("contextPortConnectionDiagnostics")
            serverLink("Agent Orchestrator", symbol: "person.3") { AgentOrchestrationView() }
            serverLink("Cloud Watches", symbol: "cloud") { CloudWatchView() }
            serverLink("Storage Analyzer", symbol: "internaldrive") { NativeStorageAnalyzerView() }
            serverLink("Process Explorer", symbol: "list.bullet.rectangle") { NativeProcessExplorerView() }
            serverLink("Diagnostic Console", symbol: "waveform.path.ecg") { LocalDiagnosticConsoleView() }
            serverLink("Terminal", symbol: "terminal") { NativeFishTerminalView() }
            serverLink("Extension Studio", symbol: "puzzlepiece.extension") { ExtensionStudioView() }
            serverLink("Independent Extension Recovery", symbol: "wrench.and.screwdriver") { ExtensionRecoveryView() }
            serverLink("Tools and IPA Builds", symbol: "hammer") { ContextPortToolsView() }
            serverLink("All server tools & packages", symbol: "square.grid.2x2") {
                Form { ServerToolSections() }
                    .navigationTitle("Server Tools & Packages")
            }
        }
    }

    private func serverLink<Destination: View>(_ title: String, symbol: String,
                                               @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink(destination: destination) {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var serverDiagnostics: some View {
        Form {
            Section("Connection") {
                Text(deviceStage.isEmpty ? "Run the local checks independently of chat request detection." : deviceStage)
                if deviceBusy { ProgressView() }
                if !runtimeSummary.isEmpty {
                    Text(verbatim: runtimeSummary)
                        .font(.footnote)
                        .accessibilityIdentifier("runtimeCheckResult")
                        .textSelection(.enabled)
                }
                Button("Run bundled runtime check") {
                    Task { await testRuntime() }
                }.disabled(deviceBusy)
                Button("Run local checks") { Task { await testDevice() } }.disabled(deviceBusy)
                AutomaticChatAuthorizationControl()
                Text("New saved conversations use Documents/AI Files until you choose a folder for that conversation. Temporary or unsaved pages use the manual diagnostic report below.")
            }
            Section("Automatic Send") {
                NavigationLink("Calibrate Send button") {
                    SendCalibrationView(web: webViewStore.webView, profile: activeSessionID)
                }.disabled(provider.id != .chatGPT)
                Text("Automatic Send recognizes the current ChatGPT Send label. Calibration is optional recovery; an empty composer displays Start Voice instead of Send.")
            }
            Section("Command monitor") {
                NavigationLink("Inspect conversation structure") {
                    ConversationCalibrationView(web: webViewStore.webView, profile: activeSessionID)
                }.disabled(provider.id != .chatGPT)
                Text(verbatim: monitorStatus)
                    .font(.footnote).textSelection(.enabled)
                    .accessibilityIdentifier("commandMonitorState")
                if !commandStatus.isEmpty {
                    Text(verbatim: commandStatus).font(.footnote).textSelection(.enabled)
                }
                Button("Copy monitor status") {
                    UIPasteboard.general.string = monitorStatus + "\n" + commandStatus
                }
                Button("Return to chat and scan latest command") {
                    devicePanel = false
                    actionBridge.request(.scanLatestCommand)
                }
            }
            Section("Report") {
                Text(deviceReport.isEmpty ? "No checks yet." : deviceReport)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                Button("Copy report") {
                    UIPasteboard.general.string = deviceReport
                    deviceStage = "Copied. Paste and send in the current chat."
                }.disabled(deviceReport.isEmpty)
                Button("Send connection test to chat") {
                    let report = deviceReport
                    let session = activeSessionID
                    let web = webViewStore.webView
                    guard let url = web.url else {
                        deviceStage = "No chat page is loaded."
                        return
                    }
                    devicePanel = false
                    Task { @MainActor in
                        guard activeSessionID == session else { return }
                        let result = await ChatHealth.sendManualReport(report, in: web, expectedURL: url)
                        guard activeSessionID == session else { return }
                        switch result {
                        case .delivered:
                            appModel.statusMessage = "Connection test delivered to this chat."
                        case .submittedUnverified:
                            deviceStage = "Submission could not be verified. Check this chat before retrying."
                            devicePanel = true
                        case .draftReady:
                            deviceStage = "Report inserted. Tap Send in the chat."
                            appModel.statusMessage = deviceStage
                        case .unavailable:
                            UIPasteboard.general.string = report
                            deviceStage = "Composer not ready or contains a draft. Report copied; paste manually."
                            devicePanel = true
                        }
                    }
                }.disabled(deviceReport.isEmpty || deviceBusy || provider.id != .chatGPT)
                Text("Sends only the displayed diagnostic report, not your files.")
            }
        }
        .navigationTitle("Connection & Diagnostics")
        .task {
            if runtimeSummary.isEmpty && !deviceBusy { await testRuntime() }
        }
    }

    @MainActor private func testRuntime() async {
        guard !deviceBusy else { return }
        deviceBusy = true
        defer { deviceBusy = false }
        deviceStage = "Checking bundled execution dependencies…"
        let runtime = await ChatHealth.checkRuntime()
        runtimeSummary = "Native executor: \(runtime.native_executor)\nBundled Python: \(runtime.bundled_python)\nEmbedded MCP: \(runtime.embedded_mcp)"
        deviceStage = runtime.passed ? "Bundled runtime checks passed. Run local checks to prepare a chat report." :
            "Runtime check failed. Review the diagnostic below."
    }

    @MainActor private func testDevice() async {
        guard !deviceBusy else { return }
        deviceBusy = true
        defer { deviceBusy = false }
        deviceStage = "Checking local file I/O, WebView and embedded MCP…"
        deviceReport = await ChatHealth.manualReport(webViewStore.webView, activeSessionID)
        deviceStage = "Local checks completed. Send the report to verify the return path."
    }

    private func setTypingPriority(_ isTyping: Bool) {
        guard isKeyboardVisible != isTyping else { return }
        isKeyboardVisible = isTyping
        sessionPool.setTypingPriority(
            isTyping,
            providerID: provider.id,
            profileID: activeProfile.id
        )
    }

    private func handleActiveSessionAppearance() {
        guard activeProfile.kind == .guest else { return }
        Task { @MainActor in
            await sessionPool.resetGuest(
                provider: provider,
                profile: activeProfile,
                onDetectedDisplayName: { _, _ in }
            )
        }
    }

    private func handleSessionChange(
        fromProviderID previousProviderID: AIProviderID,
        previousProfileID: String
    ) {
        let activeProvider = provider
        let newActiveProfile = activeProfile
        isKeyboardVisible = false
        cancelRefresh()

        sessionPool.setTypingPriority(
            false,
            providerID: previousProviderID,
            profileID: previousProfileID
        )
        sessionPool.setTypingPriority(
            false,
            providerID: activeProvider.id,
            profileID: newActiveProfile.id
        )

        Task { @MainActor in
            await sessionPool.persistSession(
                providerID: previousProviderID,
                profileID: previousProfileID
            )

            if newActiveProfile.kind == .guest {
                await sessionPool.resetGuest(
                    provider: activeProvider,
                    profile: newActiveProfile,
                    onDetectedDisplayName: { _, _ in }
                )
            }
        }
    }

    private func persistAllLiveProfileSessions() {
        Task { @MainActor in
            await sessionPool.persistAllSessions()
        }
    }

    private func handlePendingMemoryStart() {
        guard let payload = PendingLocalMemoryAttachment.consumePayload() else {
            return
        }

        sourceMemoryIDs = payload.sourceMemoryIDs
        sourceMemorySessionID = activeSessionID

        switch payload.handoffMode {
        case .newConversation:
            webViewStore.startNewChatWithPendingUploadURLs(payload.fileURLs)
        case .currentConversation:
            webViewStore.preparePendingUploadURLs(payload.fileURLs)
        }

        let destination = payload.handoffMode == .currentConversation
            ? "the current \(provider.displayName) conversation"
            : provider.displayName

        if let composerText = payload.composerText, !composerText.isEmpty {
            pendingPasteContextText = composerText
            pendingAttachFileURLs = payload.fileURLs
            pendingPasteContextID = UUID()
            if payload.fileURLs.isEmpty {
                appModel.statusMessage = "Saved Markdown is ready for \(destination). Tap the pulsing ribbon button to paste it, or continue without it."
            } else {
                appModel.statusMessage = "Saved Markdown and \(payload.fileURLs.count) Memory attachment\(payload.fileURLs.count == 1 ? "" : "s") are ready for \(destination). Tap the pulsing ribbon button to paste the context first, then tap it again to attach the files."
            }
            watchForConversationStartWithoutPaste(pendingPasteContextID)
        } else if !payload.fileURLs.isEmpty {
            pendingAttachFileURLs = payload.fileURLs
            pendingPasteContextText = nil
            appModel.statusMessage = "Files are ready. Tap the pulsing ribbon button to attach them to \(destination)."
        }
    }

    private func acceptToolDraft() {
        guard pendingPasteContextText == nil, pendingAttachFileURLs.isEmpty,
              let draft = appModel.toolDraft else { return }
        pendingPasteContextID = UUID()
        pendingPasteContextText = draft
        appModel.toolDraft = nil
        appModel.statusMessage = "Tap the pulsing ribbon button to paste the tool result."
    }

    private func pastePendingContext(_ text: String) {
        guard !isPastingContext else { return }
        isPastingContext = true

        Task { @MainActor in
            defer { isPastingContext = false }
            let inserted = await webViewStore.injectComposerText(text)
            if inserted {
                pendingPasteContextText = nil
                pendingPasteContextID = UUID()
                if pendingAttachFileURLs.isEmpty {
                    appModel.statusMessage = "Pasted saved context into \(provider.displayName). Review and send."
                } else {
                    appModel.statusMessage = "Pasted saved context into \(provider.displayName). Tap the pulsing ribbon button again to attach the remaining Memory attachment\(pendingAttachFileURLs.count == 1 ? "" : "s")."
                }
            } else {
                appModel.statusMessage = "Could not paste yet. Wait for \(provider.displayName) to finish loading, then tap the pulsing ribbon button again."
            }
        }
    }

    private func attachPendingFiles(_ urls: [URL]) {
        guard !isAttachingFiles, !urls.isEmpty else { return }

        isAttachingFiles = true
        pendingAttachFileURLs = []
        webViewStore.preparePendingUploadURLs(urls)
        isAttachingFiles = false
        appModel.statusMessage = "Attachment handoff started for \(provider.displayName)."

        Task { @MainActor in
            let handoff = await webViewStore.injectFilesIntoChatGPTUpload(urls)
            webViewStore.preparePendingUploadURLs([])

            if handoff.unsupportedURLs.isEmpty && handoff.failedURLs.isEmpty {
                appModel.statusMessage = "Context bundle handoff completed for \(provider.displayName). Review the attached context before sending."
            } else {
                let attemptedCount = urls.count
                appModel.statusMessage = "Attempted \(attemptedCount) Memory attachment\(attemptedCount == 1 ? "" : "s") for \(provider.displayName)."
            }
        }
    }

    private func cancelRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        stagedChat?.retireForRecovery()
        stagedChat = nil
        refreshFailure = ""
        pageFailure = ""
    }

    private func hardRefreshCurrentSession(repairing stalled: ChatGPTWebViewStore.ChatPage? = nil) {
        guard refreshTask == nil else { return }
        let session = activeSessionID
        let original = webViewStore
        let profile = activeProfile
        let target = original.refreshTarget
        let touchCount = (original.webView as? ContextPortChatWebView)?.touchHitTests
        refreshFailure = ""
        pageFailure = ""
        appModel.statusMessage = "Refreshing \(provider.displayName)…"

        refreshTask = Task { @MainActor in
            defer { if !Task.isCancelled { refreshTask = nil } }
            guard !Task.isCancelled, session == activeSessionID else { return }
            guard original.provider.id == .chatGPT else {
                await original.hardRefreshCurrentSession()
                if !Task.isCancelled { appModel.statusMessage = "Refresh completed for \(original.provider.displayName)." }
                return
            }
            // A manual refresh remains available if the old page cannot
            // answer. Automatic handoffs always need two matching reads.
            let before: ChatGPTWebViewStore.ChatPage?
            if let stalled {
                before = stalled
                DeveloperLiveInterceptorModel.native("webview", "render_stalled", detail: stalled.state)
            } else {
                before = try? await original.chatPage(at: target)
            }
            guard !Task.isCancelled, original === webViewStore, original.refreshTarget == target else { return }
            guard before?.editing != true, !original.coordinator.hasPendingUploadURLs() else {
                refreshFailure = "Finish editing or save your draft before refreshing."
                return
            }
            let pending = before?.protectsTurn == true ? (before?.userID ?? "") : ""
            if before?.protectsTurn == true, pending.isEmpty || !original.isSavedConversation(target) {
                refreshFailure = "This response has no saved turn to restore yet. The current page is still open."
                return
            }
            guard let fresh = sessionPool.prepareChatRefresh(profile: profile, original: original, target: target,
                onName: { id, name in
                    profileManager.updateDetectedDisplayName(name, for: id, providerID: .chatGPT)
                }) else {
                refreshFailure = "The active ChatGPT session changed before refresh."
                return
            }
            refreshProgress = "Loading ChatGPT…"
            stagedChat = fresh
            let problem = await fresh.verifyChatRefresh(target: target, pendingUserID: pending) { detail in
                guard !Task.isCancelled, stagedChat === fresh else { return }
                if refreshProgress != detail { refreshProgress = detail }
            }
            guard !Task.isCancelled, stagedChat === fresh else { return }
            let verifiedURL = fresh.webView.url
            let verifiedDocument = fresh.coordinator.committedMainDocument
            let after = try? await original.chatPage(at: target)
            guard !Task.isCancelled, stagedChat === fresh else { return }
            stagedChat = nil
            let touched = (original.webView as? ContextPortChatWebView)?.touchHitTests != touchCount
            guard session == activeSessionID, original === webViewStore, original.refreshTarget == target,
                  !touched, !original.coordinator.hasPendingUploadURLs(), after?.editing != true,
                  stalled == nil || (after == stalled && !original.stoppedByUser) else {
                fresh.retireForRecovery()
                appModel.statusMessage = "Kept the active chat because it changed."
                return
            }
            let changed = verifiedURL != fresh.webView.url || verifiedDocument == nil ||
                verifiedDocument != fresh.coordinator.committedMainDocument
            if let problem = problem ?? fresh.coordinator.mainNavigationFailure ?? (changed ? "page changed during refresh" : nil) {
                fresh.retireForRecovery()
                // A tab switch or an interrupted verification must leave the
                // next foreground check eligible to recover this same turn.
                if stalled != nil { original.lastAutomaticRepair = target }
                refreshFailure = "Refresh failed (\(problem)). Kept the original page."
                appModel.statusMessage = refreshFailure
                DeveloperLiveInterceptorModel.native("webview", "refresh_failed", detail: problem)
                return
            }
            // A send on the original page during a refresh must win.
            if let after, (before != nil && after.userID != before?.userID) ||
                (after.protectsTurn && pending.isEmpty) || (before?.requiresReply == true && after.answered) {
                fresh.retireForRecovery()
                appModel.statusMessage = "Kept the new activity in this chat."
                return
            }
            guard sessionPool.commitChatRefresh(profileID: profile.id, original: original, replacement: fresh) else {
                fresh.retireForRecovery()
                return
            }
            recoveryID = UUID()
            scrollPause.activate(fresh.webView)
            appModel.statusMessage = "ChatGPT page refreshed."
        }
    }

    private func watchForConversationStartWithoutPaste(_ id: UUID) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            let baselineUserMessages = await webViewStore.userMessageCount()

            for _ in 0..<120 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard pendingPasteContextID == id, pendingPasteContextText != nil else { return }
                guard !isKeyboardVisible else { continue }

                let currentUserMessages = await webViewStore.userMessageCount()
                if currentUserMessages > baselineUserMessages {
                    pendingPasteContextText = nil
                    pendingPasteContextID = UUID()
                    if pendingAttachFileURLs.isEmpty {
                        appModel.statusMessage = "Continuing without pasted Memory context."
                    } else {
                        appModel.statusMessage = "Continuing without pasted Memory text. Tap the pulsing ribbon button to add the remaining Memory attachment\(pendingAttachFileURLs.count == 1 ? "" : "s")."
                    }
                    return
                }
            }
        }
    }

    private func presentSaveContextChoices() {
        guard !isSavingContext else { return }
        appModel.reloadLocalMemory()
        isShowingSaveContextOptions = true
    }

    private func prepareNewMemorySave() {
        guard !isSavingContext else { return }
        isSavingContext = true
        appModel.statusMessage = "Reading \(provider.displayName) chat before naming the new Memory..."

        Task { @MainActor in
            defer { isSavingContext = false }
            do {
                let export = try await webViewStore.exportCurrentConversation()
                let chatName = export.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackName = "\(provider.displayName) Conversation"

                pendingNewMemoryExport = export
                detectedNewMemoryName = chatName.isEmpty ? fallbackName : chatName
                pendingNewMemoryName = detectedNewMemoryName
                isShowingNewMemoryNameEditor = true
                appModel.statusMessage = "Choose a name for the new Memory. The existing chat name is prefilled."
            } catch {
                clearPendingNewMemorySave()
                appModel.statusMessage = "Save Context failed: \(error.localizedDescription)"
            }
        }
    }

    private func savePendingNewMemory(_ requestedName: String) {
        guard !isSavingContext, let export = pendingNewMemoryExport else { return }

        let trimmedName = requestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let detectedName = detectedNewMemoryName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty
            ? (detectedName.isEmpty ? "\(provider.displayName) Conversation" : detectedName)
            : trimmedName

        isShowingNewMemoryNameEditor = false
        isSavingContext = true
        appModel.statusMessage = "Saving \"\(finalName)\" as a new Memory..."

        Task { @MainActor in
            defer { isSavingContext = false }
            do {
                let result = try LocalMemoryStore().saveExportedConversation(
                    projectName: appModel.selectedProject?.name ?? "ContextPort",
                    title: finalName,
                    markdownText: export.markdown,
                    pdfData: export.pdfData,
                    sourceURL: export.sourceURL,
                    messageCount: export.messageCount,
                    exportedAt: export.exportedAt
                )

                clearPendingNewMemorySave()
                finishMemorySave(result)
            } catch {
                isShowingNewMemoryNameEditor = true
                appModel.statusMessage = "Save Context failed: \(error.localizedDescription)"
            }
        }
    }

    private func cancelPendingNewMemorySave() {
        isShowingNewMemoryNameEditor = false
        clearPendingNewMemorySave()
        appModel.statusMessage = "New Memory save cancelled."
    }

    private func clearPendingNewMemorySave() {
        pendingNewMemoryExport = nil
        pendingNewMemoryName = ""
        detectedNewMemoryName = ""
    }

    private func saveCurrentChatAsRevision(to memory: LocalMemoryEntry) {
        guard !isSavingContext else { return }
        isSavingContext = true
        appModel.statusMessage = "Adding a new revision to \"\(memory.title)\"..."

        Task { @MainActor in
            defer { isSavingContext = false }
            do {
                let export = try await webViewStore.exportCurrentConversation()
                let result = try LocalMemoryStore().addRevision(
                    to: memory,
                    markdownText: export.markdown,
                    pdfData: export.pdfData,
                    sourceURL: export.sourceURL,
                    messageCount: export.messageCount,
                    exportedAt: export.exportedAt
                )
                finishMemorySave(result)
            } catch {
                appModel.statusMessage = "Save Context failed: \(error.localizedDescription)"
            }
        }
    }

    private func finishMemorySave(_ result: LocalMemorySaveResult) {
        sourceMemoryIDs = [result.entry.id]
        sourceMemorySessionID = activeSessionID
        appModel.reloadLocalMemory()
        appModel.statusMessage = result.message
    }
}

typealias ChatGPTTabView = AIChatTabView

private struct NewMemoryNameEditor: View {
    @Environment(\.dismiss) private var dismiss

    let detectedChatName: String
    @Binding var memoryName: String
    let onSave: (String) -> Void
    let onCancel: () -> Void

    private var trimmedName: String {
        memoryName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Memory Name") {
                    TextField("Memory name", text: $memoryName)
                        .textInputAutocapitalization(.sentences)
                        .submitLabel(.done)

                    Button("Use Chat Name") {
                        memoryName = detectedChatName
                    }
                    .disabled(memoryName == detectedChatName)
                }

                Section("Existing Chat Name") {
                    Text(detectedChatName)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("Name New Memory")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        dismiss()
                        onCancel()
                    }
                }

                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save Memory") {
                        let name = trimmedName
                        dismiss()
                        onSave(name)
                    }
                    .disabled(trimmedName.isEmpty)
                }
            }
        }
    }
}

private struct MemoryRevisionDestinationPicker: View {
    @Environment(\.dismiss) private var dismiss

    let entries: [LocalMemoryEntry]
    let onSelect: (LocalMemoryEntry) -> Void

    var body: some View {
        NavigationStack {
            List(entries) { entry in
                Button {
                    onSelect(entry)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: entry.isFavorite ? "star.fill" : "externaldrive.connected.to.line.below")
                            .foregroundColor(entry.isFavorite ? .yellow : .secondary)
                            .frame(width: 22)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.title)
                                .foregroundColor(.primary)
                                .lineLimit(2)
                            Text(revisionLabel(for: entry))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .navigationTitle("Choose Memory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func revisionLabel(for entry: LocalMemoryEntry) -> String {
        let noun = entry.revisionCount == 1 ? "revision" : "revisions"
        return "\(entry.revisionCount) \(noun)"
    }
}

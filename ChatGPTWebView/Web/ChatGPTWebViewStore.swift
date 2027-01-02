import Foundation
import QuickLook
import SafariServices
import UIKit
import WebKit

// Observe native hit testing without changing UIKit's result or registering gestures.
@MainActor
final class ContextPortChatWebView: WKWebView {
    private var pendingPresentation: (() -> Void)?

    func whenPresented(_ action: @escaping () -> Void) {
        pendingPresentation = action
        startIfPresented()
    }

    func cancelPendingPresentation() { pendingPresentation = nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        startIfPresented()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        startIfPresented()
    }

    private func startIfPresented() {
        guard let start = pendingPresentation, window != nil,
              bounds.width > 1, bounds.height > 1 else { return }
        pendingPresentation = nil
        start()
    }

    private var checkingInteraction = false
    private static let interactionProbe = #"""
    if (document.visibilityState !== 'visible') return 'background';
    return await new Promise(resolve => {
      let frame;
      const timer = setTimeout(() => {
        cancelAnimationFrame(frame);
        resolve('frame_timeout');
      }, 1200);
      frame = requestAnimationFrame(() => {
        frame = requestAnimationFrame(() => {
          clearTimeout(timer);
          resolve('frames_received');
        });
      });
    });
    """#

    // One read per interaction window during Dev capture. Never inspect fields,
    // page text, request URLs or bodies, and never replay a tap.
    private func checkInteraction() {
        guard !checkingInteraction, DeveloperLiveInterceptorModel.capturingWebHealth,
              let owner = navigationDelegate as? SecureChatGPTWebViewCoordinator,
              let document = owner.committedMainDocument else { return }
        checkingInteraction = true
        Task { @MainActor [weak self, weak owner] in
            defer { self?.checkingInteraction = false }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, let owner, owner.committedMainDocument == document,
                  DeveloperLiveInterceptorModel.capturingWebHealth,
                  self.window?.windowScene?.activationState == .foregroundActive else { return }
            let result: String
            do {
                let value = try await ChatHealth.boundedRead(self, script: Self.interactionProbe,
                                                            arguments: [:], seconds: 3)
                result = value as? String ?? "unexpected_result"
            } catch is ChatHealth.ReadTimeout {
                result = "javascript_timeout"
            } catch {
                result = "read_failed_\((error as NSError).code)"
            }
            guard owner.committedMainDocument == document else { return }
            owner.recordInteraction(result)
        }
    }

    private(set) var touchHitTests = 0
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let target = super.hitTest(point, with: event)
        if event?.type == .touches, target != nil {
            touchHitTests &+= 1
            checkInteraction()
        }
        return target
    }
}

#if DEBUG && targetEnvironment(simulator)
/// A real loopback HTTPS origin, trusted only by the CI simulator.
private enum ContextPortSimulatorHTTPSFixture {
    static var initialURL: URL? {
        let arguments = ProcessInfo.processInfo.arguments
        let path: String
        if let index = arguments.firstIndex(of: "-ContextPortRouteFixture"),
           arguments.indices.contains(index + 1),
           let run = UUID(uuidString: arguments[index + 1]) {
            path = "/route/" + run.uuidString
        }
        else if let index = arguments.firstIndex(of: "-ContextPortModuleFixture"),
           arguments.indices.contains(index + 1),
           let run = UUID(uuidString: arguments[index + 1]) {
            path = "/modules/" + run.uuidString
        }
        else if let index = arguments.firstIndex(of: "-ContextPortViewportFixture"),
           arguments.indices.contains(index + 1),
           let run = UUID(uuidString: arguments[index + 1]) {
            path = "/viewport/" + run.uuidString
        }
        else if let index = arguments.firstIndex(of: "-ContextPortRecoveryFixture"),
           arguments.indices.contains(index + 1),
           let run = UUID(uuidString: arguments[index + 1]) {
            path = "/recovery/" + run.uuidString
        }
        else if arguments.contains("-ContextPortLinkRegressionFixture") { path = "/links" }
        else if arguments.contains("-ContextPortChatReplyRegressionFixture") { path = "/profile" }
        else if arguments.contains("-ContextPortHTTPSStreamFixture") { path = "/" }
        else { return nil }
        let mode = CPContextPortIsContainerFree() ? "containerless" : "container"
        return URL(string: "https://127.0.0.1:18765\(path)?mode=\(mode)")
    }

    static func allows(_ url: URL) -> Bool {
        guard let initialURL else { return false }
        if url == initialURL { return true }
        return isSavedRoute(url)
    }

    static func isSavedRoute(_ url: URL) -> Bool {
        guard let initialURL, ["/route/", "/recovery/", "/viewport/", "/modules/"].contains(where: { initialURL.path.hasPrefix($0) }) else {
            return false
        }
        return url == URL(string: "https://127.0.0.1:18765/c/" + initialURL.lastPathComponent)
    }
}
#endif

// The primary profile uses WebKit's persistent store as its source of truth.
// Only isolated saved profiles need the separate browser-state snapshots.
private func usesProfileSnapshotRestoration(_ profile: ChatGPTProfile) -> Bool {
    profile.kind == .saved
}

@MainActor
final class ChatGPTWebViewStore: ObservableObject {
    let provider: AIProvider
    let webView: WKWebView
    let coordinator: SecureChatGPTWebViewCoordinator

    private struct CapturedBrowserState: Decodable {
        let origin: String
        let localStorage: [String: String]
        let lastURL: String
    }

    private let startURL: URL
    private let initialURL: URL
    private let profile: ChatGPTProfile
    private let storageProfileID: String
    private let cookieVault: ChatGPTProfileCookieVault
    private let browserStateVault: ChatGPTProfileBrowserStateVault
    private let onDetectedDisplayName: (String, String) -> Void
    private var didPrepareInitialLoad = false
    private var isStagingRefresh = false
    private(set) var dependencyLoadError: String?
    private var homeObservation: NSKeyValueObservation?
    var mobileFallbackEnabled = false
    var lastAutomaticRepair: URL?
    // No text is retained. A later timeout can only recover this exact
    // saved turn, and only if there has been no further input.
    var pendingTurn: (url: URL, id: String, touches: Int)?
    var stoppedByUser = false
    private var retired = false
    private var initialLoadTask: Task<Void, Never>?
    private var didDetectDisplayName = false
    private var explicitLogoutDetected = false
    private var typingPriorityActive = false
    private var captureDeferredForTyping = false
    private var sessionMutationGeneration = 0
    private var navigationGeneration = 0
    private var logoutNavigationGeneration: Int?
    private var delayedCaptureTask: Task<Void, Never>?

    var agentSessionAvailable: Bool {
        didPrepareInitialLoad && !explicitLogoutDetected && profile.kind != .guest &&
            !webView.isLoading && provider.isAuthenticatedContentURL(webView.url)
    }

    init(
        provider: AIProvider = AIProviderID.chatGPT.provider,
        initialURL: URL? = nil,
        preferredCheckpointURL: URL? = nil,
        recoveryDataStore: WKWebsiteDataStore? = nil,
        profile: ChatGPTProfile = ChatGPTProfile(
            id: ChatGPTProfile.primaryID,
            displayName: "Current User",
            kind: .primary
        ),
        cookieVault: ChatGPTProfileCookieVault = ChatGPTProfileCookieVault(),
        browserStateVault: ChatGPTProfileBrowserStateVault = ChatGPTProfileBrowserStateVault(),
        onDetectedDisplayName: @escaping (String, String) -> Void = { _, _ in }
    ) {
        self.provider = provider
        self.isStagingRefresh = recoveryDataStore != nil
        self.startURL = provider.startURL
        self.profile = profile
        self.storageProfileID = profile.storageID(for: provider.id)
        self.cookieVault = cookieVault
        self.browserStateVault = browserStateVault
        self.onDetectedDisplayName = onDetectedDisplayName

        if provider.id == .chatGPT, profile.kind != .guest {
            cookieVault.migrateLegacyProfileIfNeeded(
                legacyProfileID: profile.id,
                profileID: storageProfileID
            )
            browserStateVault.migrateLegacyProfileIfNeeded(
                legacyProfileID: profile.id,
                profileID: storageProfileID
            )
        }

        self.coordinator = SecureChatGPTWebViewCoordinator(provider: provider)

        let isPersistentProfile = profile.kind != .guest
        let shouldRestorePersistentSession = !isPersistentProfile
            || browserStateVault.shouldRestoreSession(profileID: storageProfileID)
        self.explicitLogoutDetected = isPersistentProfile && !shouldRestorePersistentSession
        self.logoutNavigationGeneration = self.explicitLogoutDetected ? 0 : nil

        let restoreLastChat = UserDefaults.standard.object(forKey: ChatGPTProfileSessionPool.restoreLastChatDefaultsKey) as? Bool ?? true
        let restoredURL = preferredCheckpointURL == nil && restoreLastChat && isPersistentProfile && shouldRestorePersistentSession
            ? browserStateVault.lastURL(
                profileID: storageProfileID,
                allowedHostSuffixes: provider.authenticatedHostSuffixes
            )
            : nil
        #if DEBUG && targetEnvironment(simulator)
        let fixtureURL = provider.id == .chatGPT && profile.kind == .primary
            ? ContextPortSimulatorHTTPSFixture.initialURL : nil
        self.initialURL = fixtureURL ?? preferredCheckpointURL ?? restoredURL ?? initialURL ?? provider.startURL
        #else
        self.initialURL = preferredCheckpointURL ?? restoredURL ?? initialURL ?? provider.startURL
        #endif

        let configuration = WKWebViewConfiguration()
        // Keep the primary ChatGPT session in WebKit's full persistent store.
        // The app's container-free storage vault supplements that store; it
        // cannot replace IndexedDB, sessionStorage, and other origin state used
        // by the ChatGPT web app. Additional profiles remain isolated.
        configuration.websiteDataStore = profile.kind == .primary
            ? .default()
            : .nonPersistent()
        if let recoveryDataStore {
            configuration.websiteDataStore = recoveryDataStore
            configuration.processPool = WKProcessPool()
        }
        configuration.allowsInlineMediaPlayback = true
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        if provider.id == .chatGPT || provider.id == .claude || provider.id == .grok || provider.id == .deepSeek {
            // ChatGPT can dispatch links through window.open after an asynchronous UI action.
            // Script-driven external destinations still require native confirmation.
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        }
        #if DEBUG && targetEnvironment(simulator)
        if Self.isLinkRegressionFixture {
            configuration.websiteDataStore = .nonPersistent()
        }
        #endif

        if provider.id == .chatGPT {
            if let loader = CPChatDependencyScript() {
                var invocation = "('https://chatgpt.com', false);"
                #if DEBUG && targetEnvironment(simulator)
                // Exercise the iOS 16 preload path in the loopback test even on a newer simulator.
                if fixtureURL?.path.hasPrefix("/modules/") == true {
                    invocation = "('https://127.0.0.1:18765', true);"
                }
                #endif
                configuration.userContentController.addUserScript(WKUserScript(
                    source: loader + invocation, injectionTime: .atDocumentStart,
                    forMainFrameOnly: true, in: .defaultClient))
            } else {
                dependencyLoadError = "ContextPort could not load ChatGPTModules.js. Check the installed build."
                DeveloperLiveInterceptorModel.native("webview", "module_loader_unavailable",
                    detail: "Bundled ChatGPTModules.js missing or incompatible.")
            }
            WatcherScrollPause.shared.install(on: configuration.userContentController)
        }
        if isPersistentProfile {
            configuration.userContentController.add(
                coordinator, contentWorld: .defaultClient,
                name: SecureChatGPTWebViewCoordinator.profileLogoutMessageName
            )
            configuration.userContentController.addUserScript(
                WKUserScript(
                    source: Self.persistentProfileLogoutDetectionScript,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true, in: .defaultClient
                )
            )

            if usesProfileSnapshotRestoration(profile), recoveryDataStore == nil, shouldRestorePersistentSession,
               let restoreScript = browserStateVault.documentStartRestoreScript(
                profileID: storageProfileID,
                overwriteExistingValues: profile.kind == .saved
               ) {
                configuration.userContentController.addUserScript(
                    WKUserScript(
                        source: restoreScript,
                        injectionTime: .atDocumentStart,
                        forMainFrameOnly: true, in: .defaultClient
                    )
                )
            }
        }

        if #available(iOS 14.0, *) {
            configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        }

        let webView: WKWebView = ContextPortChatWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.keyboardDismissMode = .interactive
        // Let WebKit report the installed engine on every provider.
        self.webView = webView
        #if DEBUG && targetEnvironment(simulator)
        if fixtureURL?.path == "/profile" {
            // Report the actual configured store and restore policy to the test page.
            let persistent = webView.configuration.websiteDataStore.isPersistent
            let snapshot = usesProfileSnapshotRestoration(profile)
            let info = "window.cpProfile = {persistent: \(persistent), snapshot: \(snapshot)};"
            configuration.userContentController.addUserScript(WKUserScript(
                source: info, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        #endif
        if provider.id == .chatGPT {
            CPInstallConversationScrollGuard(webView)
            if !isStagingRefresh {
                CPInstallChatScrollRecovery(webView)
                observeNewChat()
            }
        }

        coordinator.providerAuthenticationDidCompleteHandler = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleProviderAuthenticationConfirmed()
            }
        }
        coordinator.attachMainWebView(webView)

        coordinator.navigationDidStartHandler = { [weak self] in
            self?.pendingTurn = nil
            self?.stoppedByUser = false
        }
        coordinator.navigationDidFinishHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.navigationGeneration += 1
                self.scheduleProfileStateCapture()
            }
        }
        coordinator.logoutDetectedHandler = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleExplicitLogoutDetected()
            }
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    func isChatRouteFixture(_ url: URL) -> Bool {
        ContextPortSimulatorHTTPSFixture.isSavedRoute(url)
    }

    private static var isLinkRegressionFixture: Bool {
        ProcessInfo.processInfo.arguments.contains("-ContextPortLinkRegressionFixture")
    }

    #endif

    var isRefreshCandidate: Bool { isStagingRefresh }

    func isReplacement(for original: ChatGPTWebViewStore) -> Bool {
        isStagingRefresh && !retired && self !== original && storageProfileID == original.storageProfileID
    }

    // WKWebView URL changes also cover in-page history transitions. Only
    // convert a saved-chat -> fresh home transition, never the document that
    // WebKit just committed or the query cleanup of a temporary session.
    private func observeNewChat() {
        guard provider.id == .chatGPT else { return }
        homeObservation = webView.observe(\.url, options: [.old, .new]) { [weak self] _, change in
            guard let old = change.oldValue ?? nil, let next = change.newValue ?? nil,
                  old.host == "chatgpt.com", old.scheme == "https",
                  old.deletingLastPathComponent().lastPathComponent == "c",
                  next.host == old.host, next.path == "/" else { return }
            Task { @MainActor [weak self] in
                // Let the router unmount the old conversation before the empty-home check.
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard let self, !self.retired, !self.isStagingRefresh else { return }
                await self.prepareNewHomeIfEmpty(next)
            }
        }
    }

    func loadPresentedChatIfNeeded() {
        guard !didPrepareInitialLoad else { return }
        guard let view = webView as? ContextPortChatWebView else { loadIfNeeded(); return }
        view.whenPresented { [weak self] in self?.loadIfNeeded() }
    }

    func loadIfNeeded() {
        // UIViewRepresentable.updateUIView may run many times before the
        // cookie store responds or a provisional navigation has a URL.
        // Claim initial loading synchronously, before any await.
        guard !didPrepareInitialLoad, webView.url == nil, !webView.isLoading else { return }
        didPrepareInitialLoad = true

        if usesProfileSnapshotRestoration(profile) {
            initialLoadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.initialLoadTask = nil }
                await self.restorePersistentProfileCookies()
                guard !Task.isCancelled, self.webView.url == nil, !self.webView.isLoading else { return }
                self.webView.load(URLRequest(url: self.preparedChatURL(self.initialURL)))
            }
        } else {
            webView.load(URLRequest(url: preparedChatURL(initialURL)))
        }
    }

    func activateAfterRefresh() {
        isStagingRefresh = false
        observeNewChat()
        scheduleProfileStateCapture()
    }

    func retireForRecovery() {
        retired = true
        homeObservation = nil
        sessionMutationGeneration += 1
        delayedCaptureTask?.cancel()
        stopCurrentActivity()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    var refreshTarget: URL {
        #if DEBUG && targetEnvironment(simulator)
        if let route = webView.url, isChatRouteFixture(route) { return route }
        if let fixture = ContextPortSimulatorHTTPSFixture.initialURL, profile.kind == .primary {
            return fixture
        }
        #endif
        if let url = webView.url, provider.isAuthenticatedContentURL(url) { return url }
        if webView.url == nil, provider.isAuthenticatedContentURL(initialURL) { return initialURL }
        return provider.startURL
    }

    func loadRecoveryPage(_ url: URL) {
        didPrepareInitialLoad = true
        coordinator.beginMainNavigation()
        let request = URLRequest(url: preparedChatURL(url), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        guard let view = webView as? ContextPortChatWebView else { webView.load(request); return }
        view.whenPresented { [weak self] in
            self?.webView.load(request)
        }
    }

    func stopCurrentActivity() {
        stoppedByUser = true
        (webView as? ContextPortChatWebView)?.cancelPendingPresentation()
        initialLoadTask?.cancel()
        webView.stopLoading()
    }

    func reloadCurrentSession() {
        if webView.isLoading {
            webView.stopLoading()
        }

        if webView.url == nil {
            initialLoadTask?.cancel()
            if didPrepareInitialLoad {
                webView.load(URLRequest(url: preparedChatURL(initialURL)))
            } else {
                loadIfNeeded()
            }
        } else {
            webView.reload()
        }
    }

    func startNewChat() {
        stoppedByUser = false
        didPrepareInitialLoad = true
        initialLoadTask?.cancel()
        if webView.isLoading {
            webView.stopLoading()
        }
        webView.load(URLRequest(url: preparedChatURL(startURL)))
    }

    func setTypingPriority(_ isTyping: Bool) {
        guard typingPriorityActive != isTyping else { return }
        typingPriorityActive = isTyping

        if isTyping {
            pendingTurn = nil
            if delayedCaptureTask != nil {
                captureDeferredForTyping = true
            }
            delayedCaptureTask?.cancel()
            delayedCaptureTask = nil
            return
        }

        if captureDeferredForTyping {
            captureDeferredForTyping = false
            scheduleProfileStateCapture()
        }
    }

    func persistProfileSession() async {
        await captureProfileState(force: true)
    }

    func removeSavedProfileSession() async {
        guard profile.kind == .saved else { return }

        sessionMutationGeneration += 1
        explicitLogoutDetected = true
        logoutNavigationGeneration = navigationGeneration
        captureDeferredForTyping = false
        delayedCaptureTask?.cancel()
        delayedCaptureTask = nil
        webView.stopLoading()
        cookieVault.delete(profileID: storageProfileID)
        browserStateVault.delete(profileID: storageProfileID)

        if provider.id == .chatGPT {
            cookieVault.delete(profileID: profile.id)
            browserStateVault.delete(profileID: profile.id)
        }

        await removeAllWebsiteData()
    }

    func resetGuestSession() async {
        guard profile.kind == .guest else { return }

        webView.stopLoading()
        await removeAllWebsiteData()
        didPrepareInitialLoad = true
        webView.load(URLRequest(url: preparedChatURL(startURL)))
    }

    private func handleProviderAuthenticationConfirmed() {
        guard !isStagingRefresh, !retired else { return }
        explicitLogoutDetected = false
        logoutNavigationGeneration = nil
        didDetectDisplayName = false

        if profile.kind != .guest {
            sessionMutationGeneration += 1
            browserStateVault.markActive(profileID: storageProfileID)
        }

        scheduleProfileStateCapture()
    }

    private func handleExplicitLogoutDetected() {
        guard profile.kind != .guest, !isStagingRefresh, !retired else { return }

        sessionMutationGeneration += 1
        explicitLogoutDetected = true
        logoutNavigationGeneration = navigationGeneration
        didDetectDisplayName = false
        captureDeferredForTyping = false
        delayedCaptureTask?.cancel()
        delayedCaptureTask = nil
        cookieVault.delete(profileID: storageProfileID)
        browserStateVault.markLoggedOut(profileID: storageProfileID)
        AgentOrchestrator.shared.revokeForSessionEnd(slot: storageProfileID)
    }

    private func scheduleProfileStateCapture() {
        guard !isStagingRefresh, !retired, profile.kind != .guest else { return }
        delayedCaptureTask?.cancel()

        guard !typingPriorityActive else {
            captureDeferredForTyping = true
            delayedCaptureTask = nil
            return
        }

        delayedCaptureTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self else { return }

            guard !self.typingPriorityActive else {
                self.captureDeferredForTyping = true
                return
            }

            await self.captureProfileState(force: false)
        }
    }

    private func captureProfileState(force: Bool) async {
        guard !isStagingRefresh, !retired, profile.kind != .guest else { return }
        let startingGeneration = sessionMutationGeneration
        if typingPriorityActive && !force {
            captureDeferredForTyping = true
            return
        }

        var detectedDisplayName: String?
        if !didDetectDisplayName || explicitLogoutDetected {
            detectedDisplayName = await detectCurrentAccountDisplayName()
        }

        guard !retired, startingGeneration == sessionMutationGeneration, !Task.isCancelled else { return }
        if explicitLogoutDetected {
            let logoutGeneration = logoutNavigationGeneration ?? navigationGeneration
            guard navigationGeneration > logoutGeneration,
                  provider.isAuthenticatedContentURL(webView.url),
                  let detectedDisplayName,
                  !detectedDisplayName.isEmpty else {
                cookieVault.delete(profileID: storageProfileID)
                browserStateVault.markLoggedOut(profileID: storageProfileID)
                return
            }

            sessionMutationGeneration += 1
            browserStateVault.markActive(profileID: storageProfileID)
            explicitLogoutDetected = false
            logoutNavigationGeneration = nil
            didDetectDisplayName = true
            onDetectedDisplayName(profile.id, detectedDisplayName)
        }

        let captureGeneration = sessionMutationGeneration

        // WebKit owns the primary session. Reading the entire origin back on
        // every navigation also blocks the page while Web Storage serializes.
        if profile.kind == .primary,
           (UserDefaults.standard.object(forKey: ChatGPTProfileSessionPool.restoreLastChatDefaultsKey) as? Bool ?? true),
           let url = webView.url, provider.isAuthenticatedContentURL(url) {
            ChatGPTSessionURLCheckpoint().save(url, profileID: storageProfileID)
        }

        if usesProfileSnapshotRestoration(profile) {
            guard let cookies = await providerCookies() else { return }
            guard captureGeneration == sessionMutationGeneration, !explicitLogoutDetected else {
                return
            }

            cookieVault.save(cookies, profileID: storageProfileID)
            let browserState = await captureCurrentBrowserState()
            guard captureGeneration == sessionMutationGeneration, !explicitLogoutDetected else {
                return
            }

            if let browserState {
                browserStateVault.save(
                    origin: browserState.origin,
                    localStorage: browserState.localStorage,
                    lastURL: provider.isAuthenticatedContentURL(webView.url)
                        ? browserState.lastURL
                        : nil,
                    profileID: storageProfileID
                )
            }
        }

        guard !didDetectDisplayName, let displayName = detectedDisplayName, !displayName.isEmpty else { return }

        didDetectDisplayName = true
        onDetectedDisplayName(profile.id, displayName)
    }

    private func restorePersistentProfileCookies() async {
        guard usesProfileSnapshotRestoration(profile),
              browserStateVault.shouldRestoreSession(profileID: storageProfileID) else {
            return
        }

        let deadline = ProcessInfo.processInfo.systemUptime + 5
        guard let existingCookies = await providerCookies(), !Task.isCancelled else { return }
        let existingCookieIDs = Set(existingCookies.map(cookieIdentity))
        let savedCookies = cookieVault.load(profileID: storageProfileID)
            .filter(isProviderCookie)

        for cookie in savedCookies where !existingCookieIDs.contains(cookieIdentity(cookie)) {
            guard !Task.isCancelled else { return }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return }
            let saved: Bool? = await boundedWebKit("cookie_write", seconds: remaining) { finish in
                self.webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) { finish(true) }
            }
            if saved == nil { return }
        }
    }

    private func providerCookies() async -> [HTTPCookie]? {
        let cookies: [HTTPCookie]? = await boundedWebKit("cookie_read") { finish in
            self.webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { finish($0) }
        }
        return cookies?.filter(isProviderCookie)
    }

    private func isProviderCookie(_ cookie: HTTPCookie) -> Bool {
        let host = cookie.domain
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        return provider.persistentCookieHostSuffixes.contains { suffix in
            host == suffix || host.hasSuffix("." + suffix)
        }
    }

    private func cookieIdentity(_ cookie: HTTPCookie) -> String {
        "\(cookie.name)\u{0}\(cookie.domain.lowercased())\u{0}\(cookie.path)"
    }

    private func captureCurrentBrowserState() async -> CapturedBrowserState? {
        let script = #"""
        (() => {
          if (window.__contextPortIncompleteProfileRestore) return null;
          const values = Object.create(null);
          const chat = location.origin === 'https://chatgpt.com';
          try {
            for (let index = 0; index < window.localStorage.length; index++) {
              const key = window.localStorage.key(index);
              if (key === null) continue;
              if (chat && (key.startsWith('statsig.cached.evaluations.') ||
                  key === 'statsig.last_modified_time.evaluations')) continue;
              const value = window.localStorage.getItem(key);
              if (value !== null) values[key] = value;
            }
          } catch (error) {
            throw new Error('Storage snapshot failed: ' + error.name);
          }

          return JSON.stringify({
            origin: window.location.origin || '',
            localStorage: values,
            lastURL: window.location.href || ''
          });
        })();
        """#

        guard let raw = await evaluateJavaScript(script) as? String,
              let data = raw.data(using: .utf8) else {
            return nil
        }

        return try? JSONDecoder().decode(CapturedBrowserState.self, from: data)
    }

    // WebKit callbacks arrive on main. A late callback must never resume a timed-out task twice.
    private func boundedWebKit<T>(_ operation: String, seconds: TimeInterval = 5,
                                  start: (@escaping (T?) -> Void) -> Void) async -> T? {
        await withCheckedContinuation { continuation in
            var pending = true
            let finish: (T?) -> Void = { value in
                guard pending else { return }
                pending = false
                continuation.resume(returning: value)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                guard pending else { return }
                finish(nil)
                DeveloperLiveInterceptorModel.native("webview", "callback_timeout", detail: operation)
            }
            start(finish)
        }
    }

    // Only evict reconstructible HTTP responses for ChatGPT after a blank
    // load. Preserve credentials, Web Storage, IndexedDB and other origins.
    func clearChatHTTPResponseCache() async {
        guard provider.id == .chatGPT, provider.isAuthenticatedContentURL(webView.url) else { return }
        let dataStore = webView.configuration.websiteDataStore
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        let records: [WKWebsiteDataRecord]? = await boundedWebKit("refresh_cache_lookup", seconds: 2) { finish in
            dataStore.fetchDataRecords(ofTypes: types) { finish($0) }
        }
        guard !Task.isCancelled, let records else { return }
        let related = records.filter { ["chatgpt.com", "oaistatic.com"].contains($0.displayName.lowercased()) }
        guard !related.isEmpty else { return }
        let _: Bool? = await boundedWebKit("refresh_cache_remove", seconds: 2) { finish in
            dataStore.removeData(ofTypes: types, for: related) { finish(true) }
        }
    }

    private func removeAllWebsiteData() async {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.removeData(
                ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                modifiedSince: .distantPast
            ) {
                continuation.resume()
            }
        }
    }

    private func detectCurrentAccountDisplayName() async -> String? {
        let script = #"""
        (() => {
          const clean = (value) => String(value || '')
            .replace(/\s+/g, ' ')
            .trim();
          const emailPattern = /[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}/i;
          // Only inspect account controls. Reading innerText on every button
          // forces layout and used to include the entire conversation.
          const candidates = document.querySelectorAll(
            '[data-testid*="profile" i], [data-testid*="account" i], [data-testid*="user-menu" i], ' +
            'button[aria-label*="profile" i], button[aria-label*="account" i], ' +
            '[role="button"][aria-label*="profile" i], [role="button"][aria-label*="account" i], ' +
            'button[title*="profile" i], button[title*="account" i]'
          );
          let name = '';
          for (const element of candidates) {
            const text = clean(element.textContent);
            const label = [element.getAttribute('aria-label'), element.getAttribute('title'), text].join(' ');
            const email = label.match(emailPattern);
            if (email) return email[0];
            if (!text || text.length > 80 || /^(profile|account|user|menu|open profile menu)$/i.test(text)) continue;
            if (!name) name = text;
          }
          return name;
        })();
        """#

        return await evaluateJavaScript(script) as? String
    }

    private func evaluateJavaScript(_ script: String) async -> Any? {
        await boundedWebKit("profile_script") { finish in
            self.webView.evaluateJavaScript(script) { value, error in
                if let error {
                    DeveloperLiveInterceptorModel.native("webview", "profile_script_error", detail: String((error as NSError).code))
                }
                finish(value)
            }
        }
    }

    private static let persistentProfileLogoutDetectionScript = #"""
    (() => {
      const normalize = (value) => String(value || '')
        .replace(/\s+/g, ' ')
        .trim()
        .toLowerCase();

      document.addEventListener('click', (event) => {
        const target = event.target instanceof Element
          ? event.target.closest('button,a,[role="menuitem"],[role="button"]')
          : null;
        if (!target) return;

        const labels = [
          target.innerText,
          target.textContent,
          target.getAttribute('aria-label'),
          target.getAttribute('title')
        ].filter(Boolean).map(normalize);

        if (!labels.some((label) => /^(log\s*out|logout|sign\s*out)$/.test(label))) return;
        try {
          window.webkit.messageHandlers.chatGPTProfileLogout.postMessage('logout');
        } catch (_) {}
      }, true);
    })();
    """#
}

final class SecureChatGPTWebViewCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKHTTPCookieStoreObserver, WKDownloadDelegate {
    static let profileLogoutMessageName = "chatGPTProfileLogout"

    private(set) var mainNavigationFailure: String?
    // A provisional URL is visible before there is a document to inspect.
    // Same-URL reloads also need a distinct identity for in-flight reads.
    private(set) var committedMainDocument: UUID?
    private(set) var terminatedChatURL: URL?

    func beginMainNavigation() {
        terminatedChatURL = nil
        committedMainDocument = nil
        mainNavigationFailure = nil
    }

    var navigationDidStartHandler: (() -> Void)?
    var navigationDidFinishHandler: ((WKWebView) -> Void)?
    var logoutDetectedHandler: (() -> Void)?
    var providerAuthenticationDidCompleteHandler: (() -> Void)?

    private static var downloadExtensions: Set<String> {
        let extra = UserDefaults.standard.string(forKey: "ExtraDownloadExtensions") ?? ""
        return defaultDownloadExtensions.union(extra.lowercased().split(separator: ",").map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        }.filter { !$0.isEmpty })
    }

    private static let defaultDownloadExtensions: Set<String> = [
        "ipa", "zip", "gz", "7z", "tar", "pdf", "ppt", "pptx", "pps", "ppsx",
        "doc", "docx", "xls", "xlsx", "csv", "txt", "md", "deb", "json", "py", "swift", "sh", "rar", "cpx"
    ]
    private var downloadDestinations: [WKDownload: URL] = [:]

    private let provider: AIProvider
    private let allowedHostSuffixes: [String]
    private weak var mainWebView: WKWebView?
    private weak var observedCookieStore: WKHTTPCookieStore?
    private var authPopupWebViews: [ObjectIdentifier: WKWebView] = [:]
    private var recentWebContentProcessRecoveries: [Date] = []
    private var grokAuthInProgress = false
    private var grokAuthLeftProvider = false
    private var grokAuthBridgeReloadRequested = false
    private var grokIntendedURL: URL?
    private var claudeSessionCookieSeen = false
    private let internalSchemes = [
        "https",
        "about",
        "blob",
        "data"
    ]
    private let externalSchemes = [
        "http",
        "https",
        "mailto",
        "tel",
        "sms"
    ]

    init(provider: AIProvider = AIProviderID.chatGPT.provider) {
        self.provider = provider
        self.allowedHostSuffixes = provider.allowedHostSuffixes
        super.init()
    }

    deinit {
        observedCookieStore?.remove(self)
    }

    func attachMainWebView(_ webView: WKWebView) {
        mainWebView = webView

        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        if observedCookieStore !== cookieStore {
            observedCookieStore?.remove(self)
            observedCookieStore = cookieStore
            cookieStore.add(self)
        }

        DeveloperLiveInterceptorModel.native("webview", "view_attached", detail: "provider=\(provider.id.rawValue)")
        if provider.id == .claude {
            inspectClaudeSessionCookie(in: cookieStore)
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.profileLogoutMessageName, message.frameInfo.isMainFrame,
              message.webView === mainWebView else { return }
        if provider.id == .claude { claudeSessionCookieSeen = false }
        logoutDetectedHandler?()
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        guard provider.id == .claude else { return }
        inspectClaudeSessionCookie(in: cookieStore)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === mainWebView {
            beginMainNavigation()
            navigationDidStartHandler?()
        }
        recordNavigationPhase("started", webView: webView)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView === mainWebView { committedMainDocument = UUID() }
        recordNavigationPhase("committed", webView: webView)
    }

    func recordInteraction(_ result: String) {
        DeveloperLiveInterceptorModel.native("webview", "after_touch",
            detail: "provider=\(provider.id.rawValue); result=\(result)")
    }

    private func recordNavigationPhase(_ phase: String, webView: WKWebView) {
        guard webView === mainWebView, !isAuthPopup(webView) else { return }
        DeveloperLiveInterceptorModel.native(
            "webview", "navigation_\(phase)",
            detail: "provider=\(provider.id.rawValue); persistent_store=\(webView.configuration.websiteDataStore.isPersistent); scheme=\(webView.url?.scheme ?? "pending")"
        )
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        recordNavigationPhase("finished", webView: webView)
        if provider.id == .grok {
            updateGrokAuthState(for: webView.url)

            if grokAuthInProgress, isGrokAuthBridgeCompletionURL(webView.url) {
                reloadGrokAfterAuthBridgeIfNeeded()
                return
            }

            if grokAuthInProgress,
               grokAuthLeftProvider,
               isCompletedGrokReturnURL(webView.url) {
                grokAuthInProgress = false
                grokAuthLeftProvider = false
                grokAuthBridgeReloadRequested = false
                providerAuthenticationDidCompleteHandler?()
            }
        }

        if isAuthPopup(webView) {
            return
        }

        if provider.id == .chatGPT, webView === mainWebView {
            NotificationCenter.default.post(name: Notification.Name("CPChatDocumentReady"), object: webView)
        }
        navigationDidFinishHandler?(webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let isMainWebView = webView === mainWebView
        if isMainWebView { committedMainDocument = nil }
        DeveloperLiveInterceptorModel.native(
            "webview",
            "content_process_terminated",
            detail: "provider=\(provider.id.rawValue); main=\(isMainWebView)"
        )

        guard isMainWebView, !isAuthPopup(webView), provider.id != .customAPI else { return }
        if provider.id == .chatGPT {
            // Only the foreground chat can recover. Cached profiles and pages
            // under verification must not start new navigations on termination.
            terminatedChatURL = webView.url
            mainNavigationFailure = "The ChatGPT web process stopped."
            return
        }
        guard webView.url?.scheme?.lowercased() == "https", reserveProcessRecovery() else { return }
        webView.reload()
    }

    func resumeTerminatedChat(_ webView: WKWebView, at target: URL) -> Bool {
        guard webView === mainWebView, terminatedChatURL == target, !webView.isLoading else { return false }
        // WebKit can clear its URL after delivering the termination callback.
        // A new main-frame navigation invalidates the captured URL.
        if let current = webView.url, !current.absoluteString.isEmpty, current != target {
            terminatedChatURL = nil
            return false
        }
        terminatedChatURL = nil
        guard reserveProcessRecovery() else {
            mainNavigationFailure = "The ChatGPT web process stopped repeatedly. Tap Retry to reopen the page."
            return false
        }
        // A fresh GET can retrieve a saved answer without replaying a form submission.
        beginMainNavigation()
        guard webView.load(URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData)) != nil else {
            mainNavigationFailure = "WebKit could not reopen the chat."
            return false
        }
        return true
    }

    private func reserveProcessRecovery() -> Bool {
        let now = Date()
        recentWebContentProcessRecoveries.removeAll {
            now.timeIntervalSince($0) >= 60
        }
        guard recentWebContentProcessRecoveries.count < 2 else {
            DeveloperLiveInterceptorModel.native(
                "webview",
                "content_process_recovery_suppressed",
                detail: "provider=\(provider.id.rawValue); retry_limit=2; window_seconds=60"
            )
            return false
        }

        recentWebContentProcessRecoveries.append(now)
        DeveloperLiveInterceptorModel.native(
            "webview",
            "content_process_recovery_started",
            detail: "provider=\(provider.id.rawValue); attempt=\(recentWebContentProcessRecoveries.count); window_seconds=60"
        )
        return true
    }

    func webView(_ webView: WKWebView,
                 didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        recordNavigationFailure("provisional", webView: webView, error: error)
    }

    func webView(_ webView: WKWebView,
                 didFail navigation: WKNavigation!,
                 withError error: Error) {
        recordNavigationFailure("committed", webView: webView, error: error)
    }

    private func recordNavigationFailure(_ stage: String, webView: WKWebView, error: Error) {
        guard !isAuthPopup(webView) else { return }
        let nativeError = error as NSError
        guard nativeError.code != NSURLErrorCancelled else { return }
        if webView === mainWebView { mainNavigationFailure = "\(nativeError.domain) (\(nativeError.code))" }

        DeveloperLiveInterceptorModel.native(
            "webview",
            "navigation_failed",
            detail: "phase=\(stage); provider=\(provider.id.rawValue); domain=\(nativeError.domain); code=\(nativeError.code)"
        )
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }

        #if DEBUG && targetEnvironment(simulator)
        if provider.id == .chatGPT, ContextPortSimulatorHTTPSFixture.allows(url) {
            decisionHandler(.allow)
            return
        }
        #endif

        if url.host?.lowercased() == "contextport.invalid" {
            decisionHandler(.cancel)
            if !isAuthPopup(webView), webView === mainWebView,
               navigationAction.sourceFrame.isMainFrame,
               navigationAction.navigationType == .linkActivated,
               let request = ChatDeviceRequest(url) {
                NotificationCenter.default.post(name: ChatDeviceRequest.notification, object: request)
            }
            return
        }
        if !isAuthPopup(webView), Self.requestsDownload(navigationAction, url: url) {
            if navigationAction.targetFrame == nil {
                // A new window has no navigation delegate to receive the download.
                startDownload(navigationAction.request, in: webView)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.download)
            }
            return
        }

        if provider.id == .grok {
            updateGrokAuthState(for: url)

            if navigationAction.targetFrame == nil,
               isAllowedInsideWebView(url: url) {
                webView.load(navigationAction.request)
                decisionHandler(.cancel)
                return
            }
        }

        if isAuthPopup(webView) {
            decisionHandler(allowsAuthPopupURL(url) ? .allow : .cancel)
            return
        }

        if navigationAction.targetFrame == nil,
           shouldUseProviderAuthPopup(url: url, openerURL: webView.url) {
            decisionHandler(.allow)
            return
        }

        if navigationAction.targetFrame?.isMainFrame == false {
            decisionHandler(allowsEmbeddedFrameURL(url) ? .allow : .cancel)
            return
        }

        if isAllowedInsideWebView(url: url) {
            decisionHandler(.allow)
            return
        }

        if let disposition = externalLinkDisposition(url: url, action: navigationAction, in: webView) {
            if navigationAction.targetFrame == nil {
                // The UI delegate owns new-window presentation. Do not open twice.
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                handleExternalLink(url, disposition: disposition)
            }
            return
        }

        DeveloperLiveInterceptorModel.native("link", "navigation_blocked",
            detail: "External navigation did not satisfy the link policy.")
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard !isAuthPopup(webView) else {
            decisionHandler(.allow)
            return
        }
        let response = navigationResponse.response
        if webView === mainWebView, navigationResponse.isForMainFrame,
           let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            mainNavigationFailure = "HTTP \(http.statusCode)"
        }
        let disposition = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let isAttachment = disposition?.split(separator: ";").first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "attachment"
        let filename = response.suggestedFilename ?? ""
        let fileExtension = (filename as NSString).pathExtension.lowercased()
        let isFile = Self.downloadExtensions.contains(fileExtension)
        let mainFrameFile = navigationResponse.isForMainFrame && (isFile || !navigationResponse.canShowMIMEType)
        decisionHandler(isAttachment || mainFrameFile ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload,
                  decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            completionHandler(nil)
            let message = "The file request returned HTTP \(http.statusCode). Try a fresh download link."
            showDownloadError(NSError(domain: "ContextPort.Download", code: http.statusCode,
                                      userInfo: [NSLocalizedDescriptionKey: message]))
            return
        }
        if response.mimeType?.lowercased() == "text/html" &&
            !(["html", "htm"].contains((suggestedFilename as NSString).pathExtension.lowercased())) {
            completionHandler(nil)
            showDownloadError(NSError(domain: "ContextPort.Download", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The link returned a web page. Open the page, sign in if needed, and tap its download button."
            ]))
            return
        }
        let invalidCharacters = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        var name = suggestedFilename.components(separatedBy: invalidCharacters).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name.hasPrefix(".") {
            name = "Download" + name
        }

        let folder = ContextPortStorage.temporaryURL().appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appendingPathComponent(name, isDirectory: false)
            ChatDeviceRequest.record("Started saving " + name)
            downloadDestinations[download] = destination
            completionHandler(destination)
        } catch {
            completionHandler(nil)
            showDownloadError(error)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let temporaryFile = downloadDestinations.removeValue(forKey: download) else { return }
        let files = FileManager.default
        defer { try? files.removeItem(at: temporaryFile.deletingLastPathComponent()) }

        do {
            let documents = try ContextPortStorage.documentsDirectory(fileManager: files)
            let folder = documents.appendingPathComponent("Downloads", isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let savedFile = try moveDownload(temporaryFile, to: folder)
            ChatDeviceRequest.record("Saved " + savedFile.lastPathComponent)
            showSavedDownload(savedFile)
        } catch {
            showDownloadError(error)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if let temporaryFile = downloadDestinations.removeValue(forKey: download) {
            try? FileManager.default.removeItem(at: temporaryFile.deletingLastPathComponent())
        }
        showDownloadError(error)
    }

    private func moveDownload(_ source: URL, to folder: URL) throws -> URL {
        let files = FileManager.default
        let name = source.deletingPathExtension().lastPathComponent
        let suffix = source.pathExtension
        var destination = folder.appendingPathComponent(source.lastPathComponent, isDirectory: false)
        var number = 2
        while files.fileExists(atPath: destination.path) {
            let filename = suffix.isEmpty ? "\(name) (\(number))" : "\(name) (\(number)).\(suffix)"
            destination = folder.appendingPathComponent(filename, isDirectory: false)
            number += 1
        }
        try files.moveItem(at: source, to: destination)
        return destination
    }

    private var downloadPresenter: UIViewController? {
        var presenter = mainWebView?.window?.rootViewController
        while let presented = presenter?.presentedViewController, !presented.isBeingDismissed {
            presenter = presented
        }
        return presenter
    }

    private func showSavedDownload(_ file: URL) {
        let alert = UIAlertController(title: "Download saved",
                                      message: "\(file.lastPathComponent)\nFiles → On My iPhone → ContextPort → Downloads",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Back to Chat", style: .cancel))
        if QLPreviewController.canPreview(file as NSURL) {
            alert.addAction(UIAlertAction(title: "Preview", style: .default) { [weak self] _ in
                self?.downloadPresenter?.present(ContextPortDownloadPreview(file: file), animated: true)
            })
        }
        downloadPresenter?.present(alert, animated: true)
    }

    private func showDownloadError(_ error: Error) {
        ChatDeviceRequest.record("Failed: " + (error as NSError).domain + " " + String((error as NSError).code))
        let alert = UIAlertController(title: "Download failed", message: error.localizedDescription,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Back to Chat", style: .cancel))
        downloadPresenter?.present(alert, animated: true)
    }

    private static func requestsDownload(_ action: WKNavigationAction, url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        guard scheme == "https" || scheme == "blob" || scheme == "data" else { return false }
        if action.shouldPerformDownload { return true }
        guard action.targetFrame?.isMainFrame != false else { return false }
        if scheme == "blob" { return true }
        let host = url.host?.lowercased() ?? ""
        let path = url.path
        if scheme == "https" {
            if host.hasSuffix(".oaiusercontent.com") && path.hasSuffix("/raw") { return true }
            if host == "release-assets.githubusercontent.com" { return true }
            if host == "chatgpt.com" && path.hasPrefix("/backend-api/files/") &&
                path.hasSuffix("/content") { return true }
        }
        return (action.navigationType == .linkActivated || action.navigationType == .other)
            && downloadExtensions.contains(url.pathExtension.lowercased())
    }

    private func startDownload(_ request: URLRequest, in webView: WKWebView) {
        webView.startDownload(using: request) { [weak self] download in
            download.delegate = self
        }
    }

    func webView(_ webView: WKWebView,
                 contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        guard !isAuthPopup(webView), let url = elementInfo.linkURL,
              ["https", "blob", "data"].contains(url.scheme?.lowercased() ?? "") else {
            completionHandler(UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { actions in
                UIMenu(children: actions)
            })
            return
        }

        completionHandler(UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self, weak webView] actions in
            let save = UIAction(title: "Download to Files", image: UIImage(systemName: "arrow.down.circle")) { _ in
                guard let self, let webView else { return }
                self.startDownload(URLRequest(url: url), in: webView)
            }
            var additional = [save]
            if url.scheme?.lowercased() == "https",
               url.host?.lowercased() != "contextport.invalid",
               self?.isAllowedInsideWebView(url: url) == false {
                additional.insert(UIAction(title: "Open Link in Browser", image: UIImage(systemName: "safari")) { _ in
                    self?.handleExternalLink(url, disposition: .direct)
                }, at: 0)
            }
            return UIMenu(children: additional + actions)
        })
    }

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard navigationAction.targetFrame == nil,
              let url = navigationAction.request.url else {
            return nil
        }

        if !isAuthPopup(webView), Self.requestsDownload(navigationAction, url: url) {
            startDownload(navigationAction.request, in: webView)
            return nil
        }

        // Keep Grok OAuth/new-window navigation in one provider WebView.
        // The Google -> xAI -> Grok cookie bridge must remain in one browsing context.
        if provider.id == .grok, isAllowedInsideWebView(url: url) {
            updateGrokAuthState(for: url)
            webView.load(navigationAction.request)
            return nil
        }

        // Claude keeps its dedicated auth popup flow.
        if isAuthPopup(webView) {
            webView.load(navigationAction.request)
            return nil
        }

        if shouldUseProviderAuthPopup(url: url, openerURL: webView.url) {
            return createAuthPopupWebView(configuration: configuration, opener: webView, initialURL: url)
        }

        if isAllowedInsideWebView(url: url) {
            webView.load(navigationAction.request)
        } else if let disposition = externalLinkDisposition(url: url, action: navigationAction, in: webView) {
            handleExternalLink(url, disposition: disposition)
        } else {
            DeveloperLiveInterceptorModel.native("link", "popup_blocked",
                detail: "New-window destination did not satisfy the link policy.")
        }

        return nil
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard isAuthPopup(webView) else { return }
        closeAuthPopup(webView)
    }

    private func createAuthPopupWebView(
        configuration: WKWebViewConfiguration,
        opener: WKWebView,
        initialURL: URL
    ) -> WKWebView {
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true

        let popupWebView = WKWebView(frame: .zero, configuration: configuration)
        popupWebView.navigationDelegate = self
        popupWebView.uiDelegate = self
        popupWebView.allowsBackForwardNavigationGestures = true
        popupWebView.scrollView.keyboardDismissMode = .interactive
        popupWebView.customUserAgent = opener.customUserAgent
        popupWebView.backgroundColor = .systemBackground
        popupWebView.isOpaque = true

        let sourceView = mainWebView ?? opener
        let hostView = sourceView.superview ?? sourceView
        if hostView === sourceView {
            popupWebView.frame = sourceView.bounds
        } else {
            popupWebView.frame = sourceView.convert(sourceView.bounds, to: hostView)
        }
        popupWebView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        popupWebView.layer.zPosition = 999
        hostView.addSubview(popupWebView)

        let popupID = ObjectIdentifier(popupWebView)
        if provider.id == .claude { claudeSessionCookieSeen = false }
        authPopupWebViews[popupID] = popupWebView

        return popupWebView
    }

    private func closeAuthPopup(_ webView: WKWebView) {
        let popupID = ObjectIdentifier(webView)
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        authPopupWebViews.removeValue(forKey: popupID)
    }

    private func updateGrokAuthState(for url: URL?) {
        guard provider.id == .grok, let url else { return }

        if isGrokAuthFlowURL(url) {
            if !grokAuthInProgress {
                grokAuthBridgeReloadRequested = false
                grokAuthLeftProvider = false

                if let currentURL = mainWebView?.url,
                   isCompletedGrokReturnURL(currentURL) {
                    grokIntendedURL = currentURL
                } else {
                    grokIntendedURL = provider.startURL
                }
            }

            grokAuthInProgress = true
            if !isGrokURL(url) {
                grokAuthLeftProvider = true
            }
            return
        }

        if !grokAuthInProgress, isCompletedGrokReturnURL(url) {
            grokIntendedURL = url
        }
    }

    private func isGrokAuthFlowURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }

        let path = url.path.lowercased()
        if isGrokURL(url) {
            return path.hasPrefix("/sign-in")
                || path.hasPrefix("/signin")
                || path.hasPrefix("/login")
                || path.hasPrefix("/auth")
                || path.hasPrefix("/api/auth")
                || path.hasPrefix("/oauth")
                || path.hasPrefix("/session")
                || path.hasPrefix("/callback")
        }

        if hostMatches(host, suffixes: ["x.com", "twitter.com"]) {
            return path.hasPrefix("/i/flow")
                || path.hasPrefix("/i/oauth2")
                || path.hasPrefix("/oauth")
                || path.hasPrefix("/login")
                || path.hasPrefix("/signup")
                || path.hasPrefix("/account/")
        }

        return hostMatches(
            host,
            suffixes: [
                "x.ai",
                "auth.grokipedia.com",
                "auth.grokusercontent.com",
                "accounts.google.com",
                "accounts.youtube.com",
                "id.google.com",
                "appleid.apple.com",
                "login.apple.com",
                "signin.apple.com",
                "challenges.cloudflare.com"
            ]
        )
    }

    private func isGrokAuthBridgeCompletionURL(_ url: URL?) -> Bool {
        guard grokAuthInProgress,
              let url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              hostMatches(
                host,
                suffixes: [
                    "accounts.x.ai",
                    "auth.grokipedia.com",
                    "auth.grokusercontent.com"
                ]
              ) else {
            return false
        }

        let path = url.path.lowercased()
        return path.hasPrefix("/set-cookie")
            || path.hasPrefix("/set-session")
            || path.hasPrefix("/success")
            || path.hasPrefix("/complete")
            || path.hasPrefix("/continue")
            || path.hasPrefix("/verify")
            || path.hasPrefix("/exchange-token")
            || path.hasPrefix("/callback")
            || path.hasPrefix("/auth/callback")
            || path.hasPrefix("/oauth/callback")
            || path.hasPrefix("/check-login")
    }

    private func reloadGrokAfterAuthBridgeIfNeeded() {
        guard provider.id == .grok,
              grokAuthInProgress,
              !grokAuthBridgeReloadRequested,
              let mainWebView else {
            return
        }

        grokAuthBridgeReloadRequested = true
        let targetURL = grokIntendedURL ?? provider.startURL
        mainWebView.stopLoading()
        mainWebView.load(URLRequest(url: targetURL))
    }

    private func hostMatches(_ host: String, suffixes: [String]) -> Bool {
        suffixes.contains { suffix in
            host == suffix || host.hasSuffix("." + suffix)
        }
    }

    private func completeProviderAuthentication() {
        providerAuthenticationDidCompleteHandler?()

        guard let mainWebView else { return }
        mainWebView.stopLoading()
        mainWebView.load(URLRequest(url: provider.startURL))
    }

    private func inspectClaudeSessionCookie(in cookieStore: WKHTTPCookieStore) {
        guard provider.id == .claude, !claudeSessionCookieSeen else { return }

        cookieStore.getAllCookies { [weak self] cookies in
            guard let self else { return }

            let hasClaudeSession = cookies.contains { cookie in
                let domain = cookie.domain
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    .lowercased()
                return cookie.name == "sessionKey"
                    && (domain == "claude.ai" || domain.hasSuffix(".claude.ai"))
                    && cookie.value.hasPrefix("sk-ant-sid01")
            }

            guard hasClaudeSession else { return }

            DispatchQueue.main.async { [weak self] in
                guard let self, !self.claudeSessionCookieSeen else { return }
                self.claudeSessionCookieSeen = true

                let popups = Array(self.authPopupWebViews.values)
                // Restoring cookies can precede the first navigation. Only a real
                // popup needs a handoff. Inline login owns its own redirect.
                guard !popups.isEmpty else {
                    DeveloperLiveInterceptorModel.native("webview", "claude_cookie_observed",
                        detail: "no popup; existing navigation retained")
                    return
                }
                for popup in popups {
                    self.closeAuthPopup(popup)
                }

                DeveloperLiveInterceptorModel.native("webview", "claude_popup_complete",
                    detail: "closing auth popup and resuming main session")
                self.completeProviderAuthentication()
            }
        }
    }

    private func shouldUseProviderAuthPopup(url: URL, openerURL: URL?) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let openerPath = openerURL?.path.lowercased() ?? ""

        switch provider.id {
        case .claude:
            let authHost = host == "accounts.google.com"
                || host == "appleid.apple.com"
                || host == "login.microsoftonline.com"
                || host == "accounts.anthropic.com"
                || host.hasSuffix(".workos.com")
                || host.hasSuffix(".auth0.com")
            return authHost || openerPath.hasPrefix("/login") || openerPath.hasPrefix("/auth")

        case .grok:
            return false

        default:
            return false
        }
    }

    private func isCompletedGrokReturnURL(_ url: URL?) -> Bool {
        guard let url, isGrokURL(url) else { return false }
        let path = url.path.lowercased()
        return !path.hasPrefix("/sign-in")
            && !path.hasPrefix("/signin")
            && !path.hasPrefix("/login")
            && !path.hasPrefix("/auth")
    }

    private func isGrokURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "grok.com" || host.hasSuffix(".grok.com")
    }

    private func isAuthPopup(_ webView: WKWebView) -> Bool {
        authPopupWebViews[ObjectIdentifier(webView)] != nil
    }

    private func allowsAuthPopupURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http"
            || scheme == "https"
            || scheme == "about"
            || scheme == "blob"
            || scheme == "data"
    }

    private func allowsEmbeddedFrameURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "https"
            || scheme == "about"
            || scheme == "blob"
            || scheme == "data"
    }

    private func isAllowedInsideWebView(url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), internalSchemes.contains(scheme) else {
            return false
        }

        if scheme == "about" || scheme == "blob" || scheme == "data" {
            return true
        }

        guard scheme == "https", let host = url.host?.lowercased() else {
            return false
        }

        return allowedHostSuffixes.contains { suffix in
            host == suffix || host.hasSuffix("." + suffix)
        }
    }

    private enum ExternalLinkDisposition {
        case direct
        case confirm
    }

    private func externalLinkDisposition(url: URL, action: WKNavigationAction,
                                         in webView: WKWebView) -> ExternalLinkDisposition? {
        guard let scheme = url.scheme?.lowercased(), externalSchemes.contains(scheme),
              url.host?.lowercased() != "contextport.invalid",
              !isAllowedInsideWebView(url: url),
              webView === mainWebView, action.sourceFrame.isMainFrame,
              action.targetFrame?.isMainFrame != false else {
            return nil
        }
        if action.navigationType == .linkActivated { return .direct }
        // React/JavaScript links may arrive as .other instead of .linkActivated.
        // Never silently launch a programmatic external URL, POST, or subframe.
        guard action.navigationType == .other, ["http", "https"].contains(scheme),
              (action.request.httpMethod ?? "GET").uppercased() == "GET",
              acceptsScriptedLinkSource(webView.url) else { return nil }
        return .confirm
    }

    private func acceptsScriptedLinkSource(_ url: URL?) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        // Only the local link test page can stand in for the provider origin.
        if let url, url.path == "/links", ContextPortSimulatorHTTPSFixture.allows(url) { return true }
        #endif
        return provider.isAuthenticatedContentURL(url)
    }

    private func handleExternalLink(_ url: URL, disposition: ExternalLinkDisposition) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch disposition {
            case .direct:
                self.openExternally(url)
            case .confirm:
                guard let presenter = self.downloadPresenter,
                      !(presenter is UIAlertController), !(presenter is SFSafariViewController) else {
                    DeveloperLiveInterceptorModel.native("link", "presentation_unavailable",
                        detail: "External link confirmation presenter unavailable.")
                    return
                }
                let alert = UIAlertController(title: "Open external link?",
                    message: url.host ?? "External website", preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "Open Link", style: .default) { [weak self] _ in
                    // Wait for the confirmation controller to dismiss before presenting Safari.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        self?.openExternally(url)
                    }
                })
                alert.addAction(UIAlertAction(title: "Copy Link", style: .default) { _ in
                    UIPasteboard.general.url = url
                })
                alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
                DeveloperLiveInterceptorModel.native("link", "confirmation_shown",
                    detail: "Script-driven link requires user confirmation.")
                presenter.present(alert, animated: true)
            }
        }
    }

    private func openExternally(_ url: URL) {
        if ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           let presenter = downloadPresenter,
           !(presenter is UIAlertController), !(presenter is SFSafariViewController) {
            let browser = SFSafariViewController(url: url)
            browser.dismissButtonStyle = .done
            DeveloperLiveInterceptorModel.native("link", "browser_presented",
                detail: "Opened ordinary web link in native Safari browser.")
            presenter.present(browser, animated: true)
            return
        }
        // Preserve system handling for mail, telephone, SMS and browser fallback.
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            DeveloperLiveInterceptorModel.native("link", "system_open",
                detail: opened ? "System accepted link." : "System rejected link.")
            guard !opened else { return }
            let alert = UIAlertController(title: "Unable to open link",
                message: "Copy the link to open it in a browser.", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Copy Link", style: .default) { _ in
                UIPasteboard.general.url = url
            })
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            self?.downloadPresenter?.present(alert, animated: true)
        }
    }

    @available(iOS 15.0, *)
    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.prompt)
    }
}


private final class ContextPortDownloadPreview: QLPreviewController, QLPreviewControllerDataSource {
    private let file: URL

    init(file: URL) {
        self.file = file
        super.init(nibName: nil, bundle: nil)
        dataSource = self
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        file as NSURL
    }
}

// Page-world exception restricted to ChatGPT's disposable Statsig evaluations.
// Session-local, synchronous Map with asynchronous IndexedDB backing. A cold
// read before hydration can miss. Native key enumeration exc

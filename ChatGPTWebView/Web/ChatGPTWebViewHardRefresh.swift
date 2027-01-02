import Foundation
import UIKit
import WebKit

@MainActor
extension ChatGPTWebViewStore {
    func hardRefreshCurrentSession() async {
        let targetURL = webView.url ?? provider.startURL

        // A hard refresh must work when page JavaScript is stalled. Do not
        // await a DOM snapshot or navigate through an intermediate blank page.
        stopCurrentActivity()

        let request = URLRequest(
            url: targetURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 60
        )
        webView.load(request)

        var observedLoading = webView.isLoading
        for _ in 0..<120 {
            guard !Task.isCancelled else { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
            observedLoading = observedLoading || webView.isLoading
            if observedLoading && !webView.isLoading {
                break
            }
        }
    }

    // A page can answer JavaScript and have a composer without ever
    // rendering the selected chat. Inspect only structural state and IDs.
    struct ChatPage: Decodable, Equatable {
        struct ModuleIssue: Decodable, Equatable {
            let required: Bool
            let retrying: Bool
            let refilled: Bool
            let count: Int
            let reason: String

            var message: String {
                let files = count == 1 ? "file" : "files"
                if retrying { return "Retrying \(count) JavaScript \(files)…" }
                if refilled { return "JavaScript downloaded again. Checking the chat…" }
                let action = required ? "load" : "preload"
                return "Couldn’t \(action) \(count) JavaScript \(files) (\(reason))."
            }
        }
        let state: String
        let userID: String
        let answered: Bool
        let editing: Bool
        var modules: ModuleIssue? = nil

        // An unused preload hint may fail while the real import still works.
        // Never replace a streaming answer, a draft or an unsaved turn for it.
        var brokenImport: Bool {
            guard let modules, modules.required, !modules.retrying else { return false }
            return state == "ready" || state == "no usable composer" || requiresReply
        }

        var mayRepair: Bool {
            !editing && modules?.retrying != true &&
                (brokenImport || state == "blank page" || state == "conversation still empty" || stalledDisplay ||
                (requiresReply && !userID.isEmpty))
        }

        var stalledDisplay: Bool {
            state == "rendering paused" || state == "viewport still reduced" || state == "WebKit stopped responding"
        }
        var requiresReply: Bool { state == "awaiting reply" }
        var protectsTurn: Bool {
            requiresReply || state == "streaming" || state == "unsaved turn" ||
                ((stalledDisplay || brokenImport) && !userID.isEmpty)
        }
    }

    func isSavedConversation(_ url: URL) -> Bool {
        url.deletingLastPathComponent().lastPathComponent == "c" && !url.lastPathComponent.isEmpty
    }

    func chatPage(at target: URL, verifyPaint: Bool = false) async throws -> ChatPage {
        let expected = isSavedConversation(target) ? target.lastPathComponent : ""
        let size = webView.bounds.inset(by: webView.safeAreaInsets).size
        let view = webView as? ContextPortChatWebView
        let touches = view?.touchHitTests
        let result: Any
        do {
            result = try await ChatHealth.boundedRead(webView, script: Self.chatPageProbe,
                arguments: ["chatID": expected, "verifyPaint": verifyPaint,
                            "nativeWidth": Double(size.width), "nativeHeight": Double(size.height)], seconds: 2)
        } catch let timeout as ChatHealth.ReadTimeout {
            try Task.checkCancellation()
            // If even the frame timer stopped running, a previous read may
            // still identify a pending prompt. Never use this as proof that
            // a replacement loaded, or infer a turn from the URL alone.
            guard !verifyPaint, !isRefreshCandidate, !webView.isLoading, !stoppedByUser,
                  webView.url == target, let turn = pendingTurn, turn.url == target,
                  turn.touches == view?.touchHitTests, !coordinator.hasPendingUploadURLs() else { throw timeout }
            return ChatPage(state: "WebKit stopped responding", userID: turn.id, answered: false, editing: false)
        }
        try Task.checkCancellation()
        guard let json = result as? String else { throw NativeFileError("Missing WebKit page state.") }
        let page = try JSONDecoder().decode(ChatPage.self, from: Data(json.utf8))
        if !verifyPaint && !isRefreshCandidate {
            pendingTurn = nil
            if !expected.isEmpty, webView.url == target, !page.editing, !page.answered,
               page.protectsTurn, !page.userID.isEmpty, let touches, touches == view?.touchHitTests {
                pendingTurn = (target, page.userID, touches)
            }
        }
        return page
    }

    // Only monitor the visible ChatGPT home or saved conversation. The
    // document check also excludes login/challenge controls and dialogs.
    private func monitoredRoute(_ url: URL) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
        if isChatRouteFixture(url) { return true }
        #endif
        guard url.scheme == "https", url.host == "chatgpt.com", url.port == nil,
              url.user == nil, url.password == nil else { return false }
        return url.path == "/" || url.path.range(of: #"(^|/)c/[a-zA-Z0-9-]+$"#, options: .regularExpression) != nil
    }

    // Replaces the old evaluateJavaScript("1") heartbeat. Recheck after SPA
    // transitions too, which do not invoke didCommit or didFinish.
    func watchVisibleChat(onStall: (URL, ChatPage) -> Void, report: (String) -> Void) async {
        guard provider.id == .chatGPT else { return }
        if let dependencyLoadError { report(dependencyLoadError); return }
        var previous: (URL, ChatPage, TimeInterval)?
        var reported: String?
        var incompleteSince: TimeInterval?
        var lastRoute: URL?
        var delay: UInt64 = 2
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) } catch { return }
            delay = 8
            guard !Task.isCancelled else { return }
            guard !stoppedByUser, let window = webView.window, window.isKeyWindow,
                  window.windowScene?.activationState == .foregroundActive, !isRefreshCandidate,
                  !coordinator.hasPendingUploadURLs() else { previous = nil; continue }
            if let target = coordinator.terminatedChatURL, monitoredRoute(target),
               coordinator.resumeTerminatedChat(webView, at: target) {
                previous = nil
                lastAutomaticRepair = nil
                incompleteSince = nil
                reported = nil
                report("")
                delay = 2
                continue
            }
            if ownsKeyboard {
                previous = nil
                incompleteSince = nil
                delay = 2
                continue
            }
            if let error = coordinator.mainNavigationFailure {
                if error != reported { report(error); reported = error }
                previous = nil
                continue
            }
            let now = ProcessInfo.processInfo.systemUptime
            if lastRoute != webView.url {
                previous = nil
                incompleteSince = nil
                if reported != nil { report("") }
                reported = nil
                lastRoute = webView.url
            }
            guard let target = webView.url, !webView.isLoading || coordinator.committedMainDocument != nil else {
                if incompleteSince == nil { incompleteSince = now }
                if now - (incompleteSince ?? now) >= 20, reported == nil {
                    let message = webView.url == nil ? "ChatGPT did not start loading." : "Waiting for the first page response."
                    reported = message
                    report(message)
                }
                previous = nil
                continue
            }
            guard monitoredRoute(target) else { previous = nil; continue }
            if let repair = lastAutomaticRepair, repair != target {
                report("")
                lastAutomaticRepair = nil
            }
            do {
                let page = try await chatPage(at: target)
                guard webView.url == target, !Task.isCancelled else { previous = nil; continue }
                if let issue = page.modules {
                    incompleteSince = nil
                    if reported != issue.message {
                        report(issue.message)
                        reported = issue.message
                    }
                } else if page.state == "loading" || page.state == "background" || page.state == "no usable composer" ||
                   page.state == "waiting for content" {
                    if incompleteSince == nil { incompleteSince = now }
                    if now - (incompleteSince ?? now) >= 20, reported == nil, !page.editing {
                        let message = "ChatGPT is still waiting (\(page.state))."
                        reported = message
                        report(message)
                    }
                } else {
                    incompleteSince = nil
                    if (reported != nil || lastAutomaticRepair == target) && page.state == "ready" {
                        report("")
                        reported = nil
                    }
                }
                guard page.mayRepair, (!page.protectsTurn || isSavedConversation(target)),
                      target != lastAutomaticRepair else {
                    if page.state == "ready" && page.modules == nil { lastAutomaticRepair = nil }
                    previous = nil
                    continue
                }
                guard let (url, prior, since) = previous, url == target, prior == page else {
                    previous = (target, page, now)
                    delay = page.brokenImport || page.stalledDisplay ? 2 : (page.requiresReply ? 10 : 4)
                    continue
                }
                // Slow replies get a read-only check for a finished copy,
                // never a restart or resubmission of the user's message.
                let minimum: TimeInterval = page.brokenImport || page.stalledDisplay ? 2 : (page.requiresReply ? 20 : 4)
                guard now - since >= minimum else { delay = page.requiresReply ? 10 : 2; continue }
                previous = nil
                guard !stoppedByUser, !coordinator.hasPendingUploadURLs() else { continue }
                onStall(target, page)
            } catch is CancellationError {
                return
            } catch {
                previous = nil
                guard webView.url == target, !stoppedByUser, !Task.isCancelled else { continue }
                let failure = error as NSError
                let detail = error is ChatHealth.ReadTimeout ? "WebKit did not respond. Tap Retry to reload." :
                    "WebKit page check failed (\(failure.domain) \(failure.code))"
                if reported != detail { report(detail); reported = detail }
            }
        }
    }

    // Verify the replacement with the old page still mounted. One extra
    // GET is allowed for a blank document or empty saved chat, and one for a prompt-only copy.
    func verifyChatRefresh(target: URL, pendingUserID: String, progress: (String) -> Void) async -> String? {
        if let dependencyLoadError { return dependencyLoadError }
        let deadline = ProcessInfo.processInfo.systemUptime + 25
        var blankSince: TimeInterval?
        var emptyState = ""
        var pendingSince: TimeInterval?
        var retriedBlank = false
        var retriedPending = false
        var retriedModule = false
        var consecutiveErrors = 0
        var lastState = "no document"
        var inspectedDocument: UUID?
        while ProcessInfo.processInfo.systemUptime < deadline {
            do {
                try await Task.sleep(nanoseconds: 400_000_000)
                if let failure = coordinator.mainNavigationFailure { return failure }
                // Do not start the short script deadline during network or
                // process startup. The overall refresh deadline still applies.
                guard let document = coordinator.committedMainDocument else {
                    lastState = webView.window == nil ? "waiting for layout" : "waiting for the page response"
                    continue
                }
                if inspectedDocument != document {
                    inspectedDocument = document
                    blankSince = nil
                    pendingSince = nil
                    consecutiveErrors = 0
                }
                guard let page = webView.url, page.scheme == "https", page.host == target.host,
                      page.port == target.port, webView.window != nil else {
                    blankSince = nil
                    lastState = "waiting for the requested page"
                    continue
                }
                let snapshot = try await chatPage(at: target, verifyPaint: true)
                consecutiveErrors = 0
                guard document == coordinator.committedMainDocument, page == webView.url else { continue }
                if let failure = coordinator.mainNavigationFailure { return failure }
                lastState = snapshot.state
                if let issue = snapshot.modules, issue.required {
                    lastState = issue.message
                    progress(issue.message)
                    if issue.retrying { continue }
                    guard issue.refilled else { return issue.message }
                    // Fetch cannot reset the failed module map of the current
                    // document. Give the verified copy one fresh document.
                    if webView.isLoading { continue }
                    guard !retriedModule, page.path == target.path else {
                        return "The JavaScript import failed again after download."
                    }
                    retriedModule = true
                    loadRecoveryPage(target)
                    continue
                }
                if lastState == "ready" {
                    if pendingUserID.isEmpty || (snapshot.userID == pendingUserID && snapshot.answered) { return nil }
                    lastState = "latest reply has not finished"
                }
                // A live page may still be displaying a completed GET that
                // contained just the prompt. Re-read that saved URL once.
                // Never restart a partial answer or submit from either page.
                if snapshot.requiresReply && !pendingUserID.isEmpty && snapshot.userID == pendingUserID &&
                    !webView.isLoading && page.path == target.path {
                    let now = ProcessInfo.processInfo.systemUptime
                    let since = pendingSince ?? now
                    pendingSince = since
                    if !retriedPending && now - since >= 4 {
                        retriedPending = true
                        progress("Checking for the saved reply…")
                        loadRecoveryPage(target)
                        continue
                    }
                } else {
                    pendingSince = nil
                }
                switch lastState {
                case "awaiting reply", "latest reply has not finished", "streaming":
                    progress("Waiting for the latest reply…")
                case "no usable composer": progress("Waiting for the message field…")
                case "conversation still empty", "waiting for content": progress("Loading messages…")
                case "blank page": progress("Checking an empty page…")
                case "rendering paused", "viewport still reduced": progress("Waiting for ChatGPT to redraw…")
                default: progress("Loading ChatGPT…")
                }
                // A saved route can finish loading with only the home composer.
                // Give hydration a fresh grace period after each state change.
                if emptyState != lastState {
                    emptyState = lastState
                    blankSince = nil
                }
                guard (lastState == "blank page" || lastState == "conversation still empty"),
                      !snapshot.editing, snapshot.modules?.required != true, !webView.isLoading, !retriedBlank, page.path == target.path else {
                    blankSince = nil
                    continue
                }
                let now = ProcessInfo.processInfo.systemUptime
                guard let start = blankSince else { blankSince = now; continue }
                guard now - start >= (lastState == "blank page" ? 3.0 : 6.0) else { continue }
                retriedBlank = true
                DeveloperLiveInterceptorModel.native("webview", "refresh_blank_retry", detail: lastState)
                await clearChatHTTPResponseCache()
                try Task.checkCancellation()
                guard document == coordinator.committedMainDocument, webView.url == page, !webView.isLoading else { continue }
                let state = try await chatPage(at: target)
                if state.state == lastState, !state.editing, state.modules?.required != true, document == coordinator.committedMainDocument,
                   webView.url == page, !webView.isLoading {
                    loadRecoveryPage(target)
                }
            } catch is CancellationError {
                return "cancelled"
            } catch {
                if let failure = coordinator.mainNavigationFailure { return failure }
                guard inspectedDocument == coordinator.committedMainDocument else { continue }
                blankSince = nil
                pendingSince = nil
                consecutiveErrors += 1
                let failure = error as NSError
                lastState = error is ChatHealth.ReadTimeout ? "WebKit did not respond" :
                    "WebKit callback failed \(failure.domain) (\(failure.code))"
                if consecutiveErrors >= 2 { return lastState }
                progress("Rechecking WebKit…")
            }
        }
        return "timed out waiting for ChatGPT, \(lastState)"
    }

    // Do not return message text, draft text, cookies or account details.
    // Both the legacy conversation layout and Work's turn-key layout count.
    static let chatPageProbe = #"""
    const check = () => {
      let userID = '', answered = false, editing = false;
      const result = state => {
        const modules = typeof window !== 'undefined' && window.__cpScriptHealth?.issue;
        return modules ? {state, userID, answered, editing, modules} : {state, userID, answered, editing};
      };
      if (!document.body || document.readyState === 'loading') return result('loading');
      if (document.visibilityState !== 'visible') return result('background');
      if (chatID) {
        const path = location.pathname.split('/').filter(Boolean);
        if (path.at(-2) !== 'c' || path.at(-1) !== chatID) return result('different conversation');
      }
      const painted = el => {
        if (!el || !el.isConnected || el.closest('[hidden],[inert],[aria-hidden="true"]')) return false;
        const rect = el.getBoundingClientRect(), style = getComputedStyle(el);
        return rect.width > 0 && rect.height > 0 && style.visibility === 'visible' && Number(style.opacity) > 0;
      };
      const interactive = el => {
        if (!painted(el) || el.matches(':disabled,[readonly],[aria-disabled="true"]')) return false;
        if (!el.isContentEditable && !el.matches('input,textarea')) return false;
        const r = el.getBoundingClientRect();
        const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
        return !!hit && (hit === el || el.contains(hit));
      };
      const editors = Array.from(document.querySelectorAll(
        '#prompt-textarea,main textarea,form textarea,main [contenteditable="true"],form [contenteditable="true"],' +
        '[data-composer-input] textarea,[data-composer-input] [contenteditable="true"],' +
        '[data-composer-markdown][contenteditable="true"],[data-testid="composer"] [contenteditable="true"]'
      ));
      // Sending can leave an empty editor focused. Treat actual input,
      // attachment previews, and selected files as work to preserve.
      editing = editors.some(e => !!(e.value || e.textContent || '').trim()) ||
        !!document.querySelector('form [data-testid="attachment"],form [data-testid^="attachment-"]:not(button),form [data-testid*="file-preview"],' +
          '[data-composer-attachments-scroll-container] [aria-label^="Remove"],[data-composer-input] [data-testid*="file-chip"]') ||
        Array.from(document.querySelectorAll('input[type=file]')).some(e => e.files?.length);
      if (document.querySelector('[aria-modal=true]:not([aria-hidden=true]),dialog[open],#challenge-form,input[type=password]'))
        return result('dialog');
      const composer = editors.find(interactive);
      const turn = '[data-turn-key],[data-message-author-role],[data-accepted-prompt-id],[data-conversation-role],[data-user-message-bubble]';
      if (!composer && !document.querySelector(turn)) {
        if (document.readyState === 'complete' && !document.body.innerText.trim() &&
            !Array.from(document.querySelectorAll('iframe,canvas,video,img,button,input')).some(painted))
          return result('blank page');
        return result('no usable composer');
      }
      const busy = !!document.querySelector('[data-testid="stop-button"],[aria-label="Stop generating"],[aria-label="Stop response"],[aria-label="Stop streaming"],[data-is-streaming="true"],[data-turn-finishing]');
      const user = '[data-accepted-prompt-id],[data-user-message-bubble],[data-conversation-role="user"],[data-message-author-role="user"],[data-turn="user"]';
      const answer = '[data-turn-response="answer"],[data-local-conversation-final-assistant],[data-markdown-text-style="assistant-message"],' +
        '[data-chatgpt-assistant-response][data-final-response],[data-final-response] [data-conversation-role="assistant"],' +
        '[data-conversation-role="assistant"][data-final-response],[data-message-author-role="assistant"],[data-turn="assistant"]';
      const messages = document.querySelectorAll(user + ',' + answer);
      let hasContent = false, hasUser = false;
      for (let i = messages.length - 1; i >= 0; --i) {
        const el = messages[i];
        if (!painted(el) || !(el.textContent.trim() || el.querySelector('img,video,audio'))) continue;
        hasContent = true;
        if (el.matches(user)) {
          hasUser = true;
          // The transient row key can change between sending and reading
          // a saved chat. Use the accepted prompt ID on both layouts first.
          userID = (el.closest('[data-accepted-prompt-id]')?.getAttribute('data-accepted-prompt-id') ||
            el.closest('[data-message-id]')?.getAttribute('data-message-id') ||
            el.closest('[data-chatgpt-search-message-ids]')?.getAttribute('data-chatgpt-search-message-ids')?.split(' ')[0] ||
            el.closest('[data-turn-key]')?.getAttribute('data-turn-key') || '').slice(0, 160);
          break;
        }
        answered = true;
      }
      // A spinner without a known prompt is never a safe handoff, even
      // if no animation frame arrives and the document looks empty.
      if ((!chatID && hasUser) || (!userID && (busy || (hasUser && !answered))))
        return result('unsaved turn');
      if (chatID && !hasContent) {
        // An existing but unknown turn layout or a partial stream is not
        // evidence of an empty conversation. Leave it on screen.
        if (messages.length || document.querySelector(turn + ',[data-testid^="conversation-turn-"]'))
          return result('waiting for content');
        return result('conversation still empty');
      }
      if (chatID && userID && !editing) {
        // Compare aspect ratios so CSS zoom and the device pixel ratio do
        // not masquerade as a keyboard. Only examine a thread's docked
        // footer, never the intentionally centered new-chat composer.
        const view = document.defaultView, viewport = view?.visualViewport;
        const width = viewport?.width || view?.innerWidth;
        const height = viewport?.height || view?.innerHeight;
        if (typeof nativeWidth === 'number' && nativeWidth > 0 && nativeHeight > 0 &&
            width > 0 && height > 0 && Math.abs((viewport?.scale || 1) - 1) < 0.02) {
          const expected = nativeHeight * width / nativeWidth;
          const footer = composer?.closest('[data-thread-scroll-footer]');
          const bottom = footer?.getBoundingClientRect().bottom - (viewport?.offsetTop || 0);
          const limit = Math.max(120, expected * 0.25);
          if (expected - height > limit || (bottom > 0 && height - bottom > limit))
            return result('viewport still reduced');
        }
      }
      if (chatID && userID && !answered) return result('awaiting reply');
      if (busy) return result('streaming');
      return result(composer ? 'ready' : 'no usable composer');
    };
    const first = check();
    if (!['ready','awaiting reply','streaming'].includes(first.state) || (!verifyPaint && first.editing))
      return JSON.stringify(first);
    // A timer callback alone does not demonstrate that WebKit paints frames.
    // Bound outstanding frame requests even when rendering has stopped.
    const painted = await new Promise(resolve => {
      let frame;
      const timeout = setTimeout(() => { cancelAnimationFrame(frame); resolve(false); }, 1200);
      frame = requestAnimationFrame(() => {
        frame = requestAnimationFrame(() => { clearTimeout(timeout); resolve(true); });
      });
    });
    if (!painted) return JSON.stringify({...first, state: 'rendering paused'});
    return JSON.stringify(verifyPaint || first.state !== 'ready' ? check() : first);
    """#
}

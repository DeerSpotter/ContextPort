import Foundation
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
        let state: String
        let userID: String
        let answered: Bool
        let editing: Bool

        var mayRepair: Bool {
            !editing && (state == "blank page" || state == "conversation still empty" || state == "rendering paused" ||
                (state == "awaiting reply" && !userID.isEmpty))
        }

        var requiresReply: Bool { state == "awaiting reply" }
    }

    func chatPage(at target: URL, verifyPaint: Bool = false) async throws -> ChatPage {
        let expected = target.deletingLastPathComponent().lastPathComponent == "c"
            ? target.lastPathComponent : ""
        let result = try await ChatHealth.boundedRead(webView, script: Self.chatPageProbe,
            arguments: ["chatID": expected, "verifyPaint": verifyPaint], seconds: 2)
        try Task.checkCancellation()
        guard let json = result as? String else { throw NativeFileError("Missing WebKit page state.") }
        return try JSONDecoder().decode(ChatPage.self, from: Data(json.utf8))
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
        var previous: (URL, ChatPage, TimeInterval)?
        var reported: String?
        var incompleteSince: TimeInterval?
        var lastRoute: URL?
        var delay: UInt64 = 4
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) } catch { return }
            delay = 8
            guard !stoppedByUser, webView.window != nil, !isRefreshCandidate,
                  !coordinator.hasPendingUploadURLs() else { previous = nil; continue }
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
            guard let target = webView.url else {
                if incompleteSince == nil { incompleteSince = now }
                if now - (incompleteSince ?? now) >= 20, reported == nil {
                    reported = "ChatGPT did not start loading."
                    report("ChatGPT did not start loading.")
                }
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
                if page.state == "loading" || page.state == "background" || page.state == "no usable composer" ||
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
                guard page.mayRepair, target != lastAutomaticRepair else {
                    if page.state == "ready" { lastAutomaticRepair = nil }
                    previous = nil
                    continue
                }
                guard let (url, prior, since) = previous, url == target, prior == page else {
                    previous = (target, page, now)
                    delay = page.requiresReply ? 10 : 4
                    continue
                }
                // Slow replies get a read-only check for a finished copy,
                // never a restart or resubmission of the user's message.
                guard now - since >= (page.requiresReply ? 20 : 4) else { delay = 4; continue }
                previous = nil
                guard !stoppedByUser, !coordinator.hasPendingUploadURLs() else { continue }
                onStall(target, page)
            } catch is CancellationError {
                return
            } catch {
                previous = nil
                guard webView.url == target, !stoppedByUser, !Task.isCancelled else { continue }
                let failure = error as NSError
                let detail = "WebKit page check failed (\(failure.domain) \(failure.code))"
                if reported != detail { report(detail); reported = detail }
            }
        }
    }

    // Verify the replacement with the old page still mounted. Retry a
    // completed blank document once, with a GET of the original route.
    func verifyChatRefresh(target: URL, pendingUserID: String = "") async -> String? {
        let deadline = ProcessInfo.processInfo.systemUptime + 25
        var blankSince: TimeInterval?
        var retried = false
        var lastState = "no document"
        while ProcessInfo.processInfo.systemUptime < deadline {
            do {
                try await Task.sleep(nanoseconds: 400_000_000)
                if let failure = coordinator.mainNavigationFailure { return failure }
                guard let page = webView.url, page.scheme == "https", page.host == target.host,
                      page.port == target.port, webView.window != nil else {
                    blankSince = nil
                    continue
                }
                let snapshot = try await chatPage(at: target, verifyPaint: true)
                guard page == webView.url else { blankSince = nil; continue }
                if let failure = coordinator.mainNavigationFailure { return failure }
                lastState = snapshot.state
                if lastState == "ready" {
                    if pendingUserID.isEmpty || (snapshot.userID == pendingUserID && snapshot.answered) { return nil }
                    lastState = "latest reply has not finished"
                }
                guard lastState == "blank page", !webView.isLoading, !retried, page.path == target.path else {
                    blankSince = nil
                    continue
                }
                let now = ProcessInfo.processInfo.systemUptime
                guard let start = blankSince else { blankSince = now; continue }
                guard now - start >= 3 else { continue }
                retried = true
                DeveloperLiveInterceptorModel.native("webview", "refresh_blank_retry", detail: "empty document after load")
                await clearChatHTTPResponseCache()
                try Task.checkCancellation()
                guard webView.url == page, !webView.isLoading else { continue }
                let state = try await chatPage(at: target)
                if state.state == "blank page", webView.url == page, !webView.isLoading {
                    loadRecoveryPage(target)
                }
            } catch is CancellationError {
                return "cancelled"
            } catch {
                blankSince = nil
                let error = error as NSError
                lastState = "WebKit callback failed \(error.domain) (\(error.code))"
            }
        }
        return "timed out waiting for ChatGPT, \(lastState)"
    }

    // Do not return message text, draft text, cookies or account details.
    // Both the legacy conversation layout and Work's turn-key layout count.
    static let chatPageProbe = #"""
    const check = () => {
      let userID = '', answered = false, editing = false;
      const result = state => ({state, userID, answered, editing});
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
        '#prompt-textarea,main textarea,form textarea,main [contenteditable="true"],form [contenteditable="true"]'
      ));
      // Sending can leave an empty editor focused. Treat actual input,
      // attachment previews, and selected files as work to preserve.
      editing = editors.some(e => !!(e.value || e.textContent || '').trim()) ||
        !!document.querySelector('form [data-testid="attachment"],form [data-testid^="attachment-"]:not(button),form [data-testid*="file-preview"]') ||
        Array.from(document.querySelectorAll('input[type=file]')).some(e => e.files?.length);
      if (document.querySelector('[aria-modal=true]:not([aria-hidden=true]),dialog[open],#challenge-form,input[type=password]'))
        return result('dialog');
      const composer = editors.some(interactive);
      if (!composer && !document.querySelector('[data-turn-key],[data-message-author-role]')) {
        if (document.readyState === 'complete' && !document.body.innerText.trim() &&
            !Array.from(document.querySelectorAll('iframe,canvas,video,img,button,input')).some(painted))
          return result('blank page');
        return result('no usable composer');
      }
      const busy = !!document.querySelector('[data-testid="stop-button"],[aria-label="Stop generating"],[aria-label="Stop response"],[aria-label="Stop streaming"],[data-is-streaming="true"],[data-turn-finishing]');
      const user = '[data-user-message-bubble],[data-message-author-role="user"],[data-turn="user"]';
      const answer = '[data-turn-response="answer"],[data-local-conversation-final-assistant],[data-markdown-text-style="assistant-message"],[data-message-author-role="assistant"],[data-turn="assistant"]';
      const messages = document.querySelectorAll(user + ',' + answer);
      let hasContent = false;
      for (let i = messages.length - 1; i >= 0; --i) {
        const el = messages[i];
        if (!painted(el) || !(el.textContent.trim() || el.querySelector('img,video,audio'))) continue;
        hasContent = true;
        if (el.matches(user)) {
          userID = (el.closest('[data-message-id]')?.getAttribute('data-message-id') ||
            el.closest('[data-turn-key]')?.getAttribute('data-turn-key') || '').slice(0, 160);
          break;
        }
        answered = true;
      }
      if (chatID && !hasContent) {
        // An existing but unknown turn layout or a partial stream is not
        // evidence of an empty conversation. Leave it on screen.
        if (busy || document.querySelector('[data-turn-key],[data-testid^="conversation-turn-"],[data-message-author-role]'))
          return result('waiting for content');
        return result('conversation still empty');
      }
      if (chatID && userID && !answered) return result('awaiting reply');
      if (busy) return result('streaming');
      return result(composer ? 'ready' : 'no usable composer');
    };
    const first = check();
    if (first.state !== 'ready' || (!verifyPaint && first.editing)) return JSON.stringify(first);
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
    return JSON.stringify(verifyPaint ? check() : first);
    """#
}

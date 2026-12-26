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

    // Never resend a message. The only retry is a GET of the original route,
    // after repeated evidence of a completed, empty document.
    func verifyChatRefresh(target: URL) async -> String? {
        let deadline = ProcessInfo.processInfo.systemUptime + 25
        let chatID = target.deletingLastPathComponent().lastPathComponent == "c"
            ? target.lastPathComponent : ""
        var blankSince: TimeInterval?
        var retried = false
        var lastState = "no document"
        while ProcessInfo.processInfo.systemUptime < deadline {
            do {
                try await Task.sleep(nanoseconds: 400_000_000)
                if let failure = coordinator.mainNavigationFailure { return failure }
                guard let page = webView.url, page.scheme == "https", webView.window != nil else {
                    blankSince = nil
                    continue
                }
                let result = try await ChatHealth.boundedRead(webView, script: Self.chatRefreshProbe,
                    arguments: ["chatID": chatID], seconds: 2)
                try Task.checkCancellation()
                guard page == webView.url else { blankSince = nil; continue }
                if let failure = coordinator.mainNavigationFailure { return failure }
                lastState = result as? String ?? "unknown page state"
                if lastState == "ready" { return nil }
                guard lastState == "blank page", !webView.isLoading, !retried,
                      page.host == target.host, page.path == target.path else {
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
                let state = try await ChatHealth.boundedRead(webView, script: Self.chatRefreshProbe,
                    arguments: ["chatID": chatID], seconds: 2)
                try Task.checkCancellation()
                if state as? String == "blank page", webView.url == page, !webView.isLoading {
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

    // Use the isolated content world. A hidden field or static shell cannot
    // prove that the document processes events or is ready for interaction.
    private static let chatRefreshProbe = #"""
    const check = () => {
      if (!document.body || document.readyState === 'loading') return 'loading';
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
      const edit = [...document.querySelectorAll(
        '#prompt-textarea,main textarea,form textarea,main [contenteditable="true"],form [contenteditable="true"]'
      )].some(interactive);
      if (!edit) {
        if (document.readyState === 'complete' && !document.body.innerText.trim() &&
            ![...document.querySelectorAll('iframe,canvas,video,img,button,input')].some(painted)) return 'blank page';
        return 'no usable composer';
      }
      if (chatID) {
        const path = location.pathname.split('/').filter(Boolean);
        if (path.at(-2) !== 'c' || path.at(-1) !== chatID) return 'different conversation';
        const turns = document.querySelectorAll('[data-message-author-role],[data-testid^="conversation-turn-"],[data-turn-key]');
        if (![...turns].some(el => painted(el) && (el.textContent.trim() || el.querySelector('img,video,audio'))))
          return 'conversation still empty';
      }
      return 'ready';
    };
    const first = check();
    if (first !== 'ready') return first;
    await new Promise(resolve => setTimeout(resolve, 160));
    return check();
    """#
}

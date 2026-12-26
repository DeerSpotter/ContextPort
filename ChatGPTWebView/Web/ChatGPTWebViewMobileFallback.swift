import Foundation
import WebKit

@MainActor
extension ChatGPTWebViewStore {
    func updateChatGPTMobileWebFallback(_ isEnabled: Bool) {
        mobileFallbackEnabled = isEnabled
    }

    // Prepare one request. A page that normalizes its own query string must
    // never be navigated again by a document-start or document-end callback.
    func preparedChatURL(_ url: URL) -> URL {
        guard provider.id == .chatGPT, url.scheme == "https", url.host == "chatgpt.com",
              url.port == nil, url.user == nil, url.password == nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let home = url.path == "/" || url.path.isEmpty
        guard home || url.deletingLastPathComponent().lastPathComponent == "c" else { return url }
        var items = parts.queryItems ?? []
        let temporary = UserDefaults.standard.object(forKey: "StartChatGPTChatsAsTemporary") as? Bool ?? true
        if home && temporary && items.allSatisfy({ $0.name == "mweb_fallback" }) {
            items.append(URLQueryItem(name: "temporary-chat", value: "true"))
        }
        if mobileFallbackEnabled && !items.contains(where: { $0.name == "mweb_fallback" }) {
            items.append(URLQueryItem(name: "mweb_fallback", value: "1"))
        }
        guard items != (parts.queryItems ?? []) else { return url }
        parts.queryItems = items
        return parts.url ?? url
    }

    func prepareNewHomeIfEmpty(_ url: URL) async {
        let destination = preparedChatURL(url)
        guard destination != url, !webView.isLoading, !stoppedByUser,
              URLComponents(url: destination, resolvingAgainstBaseURL: false)?.queryItems?
                .contains(where: { $0.name == "temporary-chat" && $0.value == "true" }) == true,
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .contains(where: { $0.name == "temporary-chat" }) != true else { return }
        // A saved chat can return to the home composer via pushState. Check
        // the live route and input together, without replacing History APIs.
        let script = #"""
        if (location.href !== expected || document.visibilityState !== 'visible' ||
            document.readyState === 'loading' ||
            document.querySelector('[data-message-author-role],[data-turn-key],[data-user-message-bubble],[data-testid="stop-button"],[data-is-streaming="true"],[data-testid*="attachment"]')) return false;
        const editor = document.querySelector('#prompt-textarea,main [contenteditable="true"],main textarea');
        if (!editor || editor.contains(document.activeElement) || (editor.value || editor.textContent || '').trim()) return false;
        location.replace(destination);
        return true;
        """#
        guard webView.url == url, !coordinator.hasPendingUploadURLs() else { return }
        do {
            _ = try await webView.callAsyncJavaScript(script, arguments: ["expected": url.absoluteString,
                "destination": destination.absoluteString], in: nil, contentWorld: .defaultClient)
        } catch {
            DeveloperLiveInterceptorModel.native("webview", "new_chat_navigation_error",
                detail: String((error as NSError).code))
        }
    }
}

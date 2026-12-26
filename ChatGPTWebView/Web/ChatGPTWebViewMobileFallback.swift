import Foundation
import WebKit

private final class ChatGPTMobileFallbackState: NSObject {
    var isEnabled = false
    var nativeBaseURL: String?
    var isScriptInstalled = false
    var bridge: ChatGPTMobileFallbackScriptBridge?
}

private final class ChatGPTMobileFallbackScriptBridge: NSObject, WKScriptMessageHandler {
    weak var store: ChatGPTWebViewStore?

    init(store: ChatGPTWebViewStore) {
        self.store = store
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == ChatGPTWebViewStore.chatGPTMobileFallbackReadyMessageName else {
            return
        }

        let store = self.store
        Task { @MainActor in
            store?.applyChatGPTMobileWebFallbackToPage()
        }
    }
}

@MainActor
private final class ChatGPTMobileFallbackRegistry {
    static let shared = ChatGPTMobileFallbackRegistry()

    private let states = NSMapTable<ChatGPTWebViewStore, ChatGPTMobileFallbackState>(
        keyOptions: .weakMemory,
        valueOptions: .strongMemory
    )

    func state(for store: ChatGPTWebViewStore) -> ChatGPTMobileFallbackState {
        if let existing = states.object(forKey: store) {
            return existing
        }

        let state = ChatGPTMobileFallbackState()
        states.setObject(state, forKey: store)
        return state
    }
}

@MainActor
extension ChatGPTWebViewStore {
    static let chatGPTMobileFallbackReadyMessageName = "contextPortChatGPTMobileFallbackReady"

    func preparedChatURL(_ url: URL) -> URL {
        guard provider.id == .chatGPT, url.scheme == "https",
              let host = url.host?.lowercased(), host == "chatgpt.com" || host.hasSuffix(".chatgpt.com"),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        // Set the preference on the first home GET. Starting the normal page
        // and replacing it from a document-start script cancels that load.
        if url == provider.startURL, CPStartChatGPTChatsAsTemporaryEnabled() {
            parts.queryItems = [URLQueryItem(name: "temporary-chat", value: "true")]
            return parts.url ?? url
        }
        guard url.deletingLastPathComponent().lastPathComponent == "c" else { return url }
        let state = ChatGPTMobileFallbackRegistry.shared.state(for: self)
        var items = parts.queryItems ?? []
        guard state.isEnabled, !items.contains(where: { $0.name == "mweb_fallback" }) else { return url }
        items.append(URLQueryItem(name: "mweb_fallback", value: "1"))
        parts.queryItems = items
        state.nativeBaseURL = url.absoluteString
        return parts.url ?? url
    }

    func updateChatGPTMobileWebFallback(_ isEnabled: Bool) {
        guard provider.id == .chatGPT else { return }

        let state = ChatGPTMobileFallbackRegistry.shared.state(for: self)
        state.isEnabled = isEnabled
        installChatGPTMobileFallbackScriptIfNeeded(state: state)
        // Do not launch JavaScript against the initial empty WKWebView.
        if webView.url != nil { applyChatGPTMobileWebFallbackToPage() }
    }

    func applyChatGPTMobileWebFallbackToPage() {
        guard provider.id == .chatGPT else { return }

        let state = ChatGPTMobileFallbackRegistry.shared.state(for: self)
        let baseData = try? JSONEncoder().encode(state.nativeBaseURL ?? "")
        let baseLiteral = baseData.flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        let enabledLiteral = state.isEnabled ? "true" : "false"
        let script = #"""
        (() => {
          const ownedURLKey = 'contextport_chatgpt_mweb_fallback_owned_url';

          const isConversationURL = (value) => {
            try {
              const url = new URL(value, location.href);
              const host = url.hostname.toLowerCase();
              if (host !== 'chatgpt.com' && !host.endsWith('.chatgpt.com')) return false;
              const components = url.pathname.split('/').filter(Boolean);
              const conversationIndex = components.indexOf('c');
              return conversationIndex >= 0 && conversationIndex < components.length - 1;
            } catch (_) {
              return false;
            }
          };

          const urlWithoutFallback = (value) => {
            const url = new URL(value, location.href);
            url.searchParams.delete('mweb_fallback');
            return url.toString();
          };

          if (!isConversationURL(location.href)) return false;
          // A late document-end callback can run after Send has changed the
          // route. Never replace a chat that has a draft or a reply in flight.
          const editor = document.querySelector('#prompt-textarea,main [contenteditable="true"],main textarea');
          const turns = document.querySelectorAll('[data-message-author-role]');
          if (document.querySelector('[data-testid="stop-button"],[aria-label="Stop generating"],[data-is-streaming="true"]') ||
              turns[turns.length - 1]?.getAttribute('data-message-author-role') === 'user' ||
              (editor && (editor === document.activeElement || (editor.value || editor.textContent || '').trim()))) return false;

          const currentURL = new URL(location.href);
          const currentBaseURL = urlWithoutFallback(currentURL.toString());
          if (\#(enabledLiteral)) {
            if (!currentURL.searchParams.has('mweb_fallback')) {
              try {
                sessionStorage.setItem(ownedURLKey, currentBaseURL);
              } catch (_) {}
              currentURL.searchParams.set('mweb_fallback', '1');
              location.replace(currentURL.toString());
              return true;
            }
            return false;
          }

          if (currentURL.searchParams.get('mweb_fallback') !== '1') return false;
          let ownedURL = '';
          try {
            ownedURL = sessionStorage.getItem(ownedURLKey) || '';
          } catch (_) {}

          if (ownedURL === currentBaseURL || currentBaseURL === \#(baseLiteral)) {
            try {
              sessionStorage.removeItem(ownedURLKey);
            } catch (_) {}
            currentURL.searchParams.delete('mweb_fallback');
            location.replace(currentURL.toString());
            return true;
          }

          return false;
        })();
        """#

        webView.evaluateJavaScript(script) { _, _ in }
    }

    private func installChatGPTMobileFallbackScriptIfNeeded(state: ChatGPTMobileFallbackState) {
        guard !state.isScriptInstalled else { return }

        let bridge = ChatGPTMobileFallbackScriptBridge(store: self)
        let controller = webView.configuration.userContentController
        controller.add(bridge, name: Self.chatGPTMobileFallbackReadyMessageName)
        controller.addUserScript(
            WKUserScript(
                source: Self.chatGPTMobileFallbackReadyScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )

        state.bridge = bridge
        state.isScriptInstalled = true
    }

    private static let chatGPTMobileFallbackReadyScript = #"""
    (() => {
      try {
        window.webkit?.messageHandlers?.contextPortChatGPTMobileFallbackReady?.postMessage('ready');
      } catch (_) {}
    })();
    """#
}

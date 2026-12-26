import SwiftUI
import WebKit

struct SecureChatGPTWebView: UIViewRepresentable {
    @ObservedObject var store: ChatGPTWebViewStore

    private func startVisibleSession() {
        // A SwiftUI view can be created before its WKWebView has a window or
        // usable bounds. Keep background worker startup independent of this view.
        if store.provider.id == .chatGPT {
            store.loadPresentedChatIfNeeded()
        } else {
            store.loadIfNeeded()
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        if store.provider.id == .chatGPT, !store.isRefreshCandidate {
            CPAttachChatScrollRecovery(store.webView)
        }
        startVisibleSession()
        return store.webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        startVisibleSession()
    }
}

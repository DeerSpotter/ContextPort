import SwiftUI
import WebKit

struct SecureChatGPTWebView: UIViewRepresentable {
    @ObservedObject var store: ChatGPTWebViewStore

    func makeUIView(context: Context) -> WKWebView {
        if store.provider.id == .chatGPT { CPAttachChatScrollRecovery(store.webView) }
        store.loadPresentedChatIfNeeded()
        return store.webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        store.loadPresentedChatIfNeeded()
    }
}

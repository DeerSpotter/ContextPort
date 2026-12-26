import SwiftUI
import UIKit
import WebKit

// Keep the same live document, first responder and scroll view across keyboard
// transitions. The host gets the space above the ribbon. The guide trims only
// the part of that space actually covered by a docked keyboard.
@MainActor
private final class ChatViewport: UIView {
    init(webView: WKWebView) {
        super.init(frame: .zero)
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("ChatViewport requires a live web view") }
}

struct SecureChatGPTWebView: UIViewRepresentable {
    @ObservedObject var store: ChatGPTWebViewStore

    func makeUIView(context: Context) -> UIView {
        guard store.provider.id == .chatGPT else {
            store.loadIfNeeded()
            return store.webView
        }
        let viewport = ChatViewport(webView: store.webView)
        if !store.isRefreshCandidate { CPAttachChatScrollRecovery(store.webView) }
        store.loadPresentedChatIfNeeded()
        return viewport
    }

    func updateUIView(_ view: UIView, context: Context) {
        if store.provider.id == .chatGPT {
            store.loadPresentedChatIfNeeded()
        } else {
            store.loadIfNeeded()
        }
    }
}

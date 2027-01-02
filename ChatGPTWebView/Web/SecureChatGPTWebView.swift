import SwiftUI
import UIKit
import WebKit

extension ChatGPTWebViewStore {
    // Keyboard notifications are app-wide. Measure in the key window because
    // SwiftUI may have already resized the web view above the keyboard.
    var ownsKeyboard: Bool {
        guard let window = webView.window, window.isKeyWindow,
              window.windowScene?.activationState == .foregroundActive else { return false }
        let overlap = window.bounds.intersection(window.keyboardLayoutGuide.layoutFrame).height
        return overlap > window.safeAreaInsets.bottom + 1 && hasInputFocus(webView)
    }

    private func hasInputFocus(_ view: UIView) -> Bool {
        if view.isFirstResponder { return true }
        for child in view.subviews where hasInputFocus(child) { return true }
        return false
    }
}

// Keep the same live document, first responder and scroll view across keyboard
// transitions. SwiftUI sizes the host above the ribbon and keyboard. Both
// documents must track that same host through dismissal and promotion.
@MainActor
private final class ChatViewport: UIView {
    private var current: WKWebView?
    private var candidate: WKWebView?

    // Keep the verification document in the window for layout and painting,
    // but only the foreground chat owns input and the accessibility tree.
    // Promotion removes the old document without detaching the new one.
    func present(_ store: ChatGPTWebViewStore, checking staged: ChatGPTWebViewStore?) {
        let active = store.webView
        let next = staged?.isReplacement(for: store) == true ? staged?.webView : nil
        if candidate !== next && candidate !== active {
            candidate?.removeFromSuperview()
        }
        if current !== active {
            current?.removeFromSuperview()
            if active.superview !== self { mount(active) }
            active.isUserInteractionEnabled = true
            active.accessibilityElementsHidden = false
            accessibilityElements = [active]
            current = active
            CPAttachChatScrollRecovery(active)
        }
        if let next, next !== candidate {
            next.isUserInteractionEnabled = false
            next.accessibilityElementsHidden = true
            mount(next)
        }
        candidate = next
        store.loadPresentedChatIfNeeded()
    }

    private func mount(_ webView: WKWebView) {
        webView.translatesAutoresizingMaskIntoConstraints = false
        insertSubview(webView, at: 0)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
}

struct SecureChatGPTWebView: UIViewRepresentable {
    @ObservedObject var store: ChatGPTWebViewStore
    var staged: ChatGPTWebViewStore?

    func makeUIView(context: Context) -> UIView {
        guard store.provider.id == .chatGPT else {
            store.loadPresentedChatIfNeeded()
            return store.webView
        }
        let viewport = ChatViewport(frame: .zero)
        viewport.present(store, checking: staged)
        return viewport
    }

    func updateUIView(_ view: UIView, context: Context) {
        if let viewport = view as? ChatViewport {
            viewport.present(store, checking: staged)
        } else {
            store.loadPresentedChatIfNeeded()
        }
    }
}

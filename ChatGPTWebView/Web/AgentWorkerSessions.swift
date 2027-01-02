import Foundation
import SwiftUI
import UIKit
import WebKit

// Each worker has its own WebView, history and composer. Reuse the enrolled
// profile's existing WebKit data store, not exported credentials or copied tokens.
@MainActor
final class AgentWorkerSessions: ObservableObject {
    static let shared = AgentWorkerSessions()
    static let capacity = 4

    @MainActor
    final class Worker: NSObject, WKNavigationDelegate, WKUIDelegate {
        let id: String
        let agent: ContextPortAgent
        let web: WKWebView
        var navigationError: String?
        init(id: String, agent: ContextPortAgent, source: WKWebView, destination: URL) {
            self.id = id
            self.agent = agent
            let config = WKWebViewConfiguration()
            config.websiteDataStore = source.configuration.websiteDataStore
            config.processPool = source.configuration.processPool
            config.allowsInlineMediaPlayback = true
            config.preferences.javaScriptCanOpenWindowsAutomatically = false
            web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 697), configuration: config)
            web.customUserAgent = source.customUserAgent
            super.init()
            web.navigationDelegate = self
            web.uiDelegate = self
            web.load(URLRequest(url: destination))
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let frame = navigationAction.targetFrame else { decisionHandler(.cancel); return }
            if !frame.isMainFrame { decisionHandler(.allow); return }
            guard let url = navigationAction.request.url,
                  AgentProviderAdapter.isWorkerURL(provider: agent.provider, url: url) else {
                navigationError = "Unexpected worker route or sign-in required. Review the enrolled provider profile."
                decisionHandler(.cancel); return
            }
            decisionHandler(.allow)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { navigationError = nil }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            navigationError = error.localizedDescription
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            navigationError = error.localizedDescription
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            navigationError = "Worker WebKit process terminated; no automatic submission replay."
        }
    }

    @Published private(set) var workers: [String: Worker] = [:]
    private weak var host: UIView?
    func existing(_ id: String) -> Worker? { workers[id] }
    func create(id: String, agent: ContextPortAgent, source: ChatGPTWebViewStore, destination: URL) throws -> Worker {
        if let existing = workers[id] {
            guard existing.agent.id == agent.id else { throw NativeFileError("Worker identity mismatch.") }
            return existing
        }
        guard workers.count < Self.capacity else { throw NativeFileError("All four worker slots are occupied.") }
        guard source.agentSessionAvailable, source.provider.id == agent.provider,
              AgentProviderAdapter.isWorkerURL(provider: agent.provider, url: destination) else {
            throw NativeFileError("Provider session or destination unavailable.")
        }
        let worker = Worker(id: id, agent: agent, source: source.webView, destination: destination)
        workers[id] = worker
        attachViews()
        return worker
    }
    func close(_ id: String) {
        guard let worker = workers.removeValue(forKey: id) else { return }
        worker.web.stopLoading()
        worker.web.navigationDelegate = nil
        worker.web.uiDelegate = nil
        worker.web.removeFromSuperview()
    }
    func retain(_ ids: Set<String>) {
        for id in Array(workers.keys) where !ids.contains(id) { close(id) }
    }
    func attach(_ view: UIView) { host = view; attachViews() }
    private func attachViews() {
        guard let host else { return }
        for worker in workers.values where worker.web.superview !== host {
            worker.web.removeFromSuperview()
            worker.web.frame = CGRect(x: 0, y: 0, width: max(390, host.bounds.width), height: max(697, host.bounds.height))
            worker.web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(worker.web)
        }
    }
}

// Real attached execution surfaces behind the normal app. No user-facing
// controls are replaced or disabled by the workers.
struct AgentWorkerHost: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        AgentWorkerSessions.shared.attach(view)
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        AgentWorkerSessions.shared.attach(uiView)
    }
}

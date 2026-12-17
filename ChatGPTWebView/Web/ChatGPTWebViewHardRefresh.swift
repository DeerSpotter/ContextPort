import Foundation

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
}

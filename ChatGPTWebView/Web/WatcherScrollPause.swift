import Foundation
import SwiftUI
import WebKit

// Only the visible ChatGPT WebView can pause its watcher. This does not alter
// scrolling, cancel an executing request or change authorization/receipts.
@MainActor
final class WatcherScrollPause: NSObject, ObservableObject, WKScriptMessageHandler {
    static let shared = WatcherScrollPause()
    nonisolated static let defaultsKey = "device.watcherScrollIdleSeconds"
    private static let handler = "contextPortWatcherScrollActivity"
    @Published private(set) var remainingSeconds = 0
    @Published private(set) var scrolling = false
    private weak var activeWeb: WKWebView?
    private var lastActivity: TimeInterval?
    private var dragging = false
    private var ticker: Task<Void, Never>?
    private var generation = UUID()

    static var delay: Int {
        let defaults = UserDefaults.standard
        let value = defaults.object(forKey: defaultsKey) == nil ? 5 : defaults.integer(forKey: defaultsKey)
        return min(30, max(0, value))
    }

    var isPaused: Bool { Self.delay > 0 && (scrolling || remainingSeconds > 0) }
    var status: String {
        scrolling ? "Watcher paused — scrolling" : "Watcher resumes in \(remainingSeconds)s"
    }

    func permits(_ web: WKWebView) -> Bool {
        activeWeb !== web || !isPaused
    }

    func activate(_ web: WKWebView) {
        guard activeWeb !== web else { return }
        reset()
        activeWeb = web
    }

    func deactivate(_ web: WKWebView) {
        guard activeWeb === web else { return }
        clearActive()
    }

    func clearActive() {
        reset()
        activeWeb = nil
    }

    private func reset() {
        generation = UUID()
        ticker?.cancel()
        ticker = nil
        lastActivity = nil
        dragging = false
        scrolling = false
        remainingSeconds = 0
    }

    func install(on controller: WKUserContentController) {
        controller.add(self, contentWorld: .defaultClient, name: Self.handler)
        controller.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .defaultClient))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handler, message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.host == "chatgpt.com",
              let web = message.webView, activeWeb === web, web.window != nil,
              web.url?.host == "chatgpt.com", let event = message.body as? String,
              ["activity", "drag", "release"].contains(event), Self.delay > 0 else { return }
        if event == "drag" { dragging = true }
        if event == "release" { dragging = false }
        lastActivity = ProcessInfo.processInfo.systemUptime
        update()
        guard ticker == nil else { return }
        let token = generation
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard let self, self.generation == token else { return }
                self.update()
                if !self.isPaused { self.reset(); return }
            }
        }
    }

    private func update() {
        guard let lastActivity, Self.delay > 0 else { reset(); return }
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - lastActivity)
        // Avoid a permanently paused watcher if the document disappears without a release event.
        if dragging && elapsed >= 30 { dragging = false; self.lastActivity = ProcessInfo.processInfo.systemUptime }
        let idle = max(0, ProcessInfo.processInfo.systemUptime - (self.lastActivity ?? lastActivity))
        let moving = dragging || idle < 0.25
        let remaining = dragging ? Self.delay : max(0, Int(ceil(Double(Self.delay) - max(0, idle - 0.25))))
        if scrolling != moving { scrolling = moving }
        if remainingSeconds != remaining { remainingSeconds = remaining }
    }

    // Observe trusted user movement without intercepting gestures or replacing
    // web APIs. Scroll events extend the delay only near user input, including
    // momentum; standalone programmatic scrolling cannot start a pause.
    private static let script = #"""
    (() => {
      if (location.hostname !== 'chatgpt.com' || globalThis.__cpWatcherScrollObserver) return;
      globalThis.__cpWatcherScrollObserver = true;
      let lastUser = -Infinity, lastSent = -Infinity, start = null, dragging = false;
      function activity(now, event = 'activity', immediate = false) {
        lastUser = now;
        if (!immediate && now - lastSent < 60) return;
        lastSent = now;
        window.webkit.messageHandlers.contextPortWatcherScrollActivity.postMessage(event);
      }
      function release() {
        start = null;
        if (!dragging) return;
        dragging = false;
        activity(performance.now(), 'release', true);
      }
      document.addEventListener('touchstart', e => {
        if (!e.isTrusted) return;
        if (e.touches.length !== 1) { release(); return; }
        start = {x:e.touches[0].clientX,y:e.touches[0].clientY};
      }, {capture:true,passive:true});
      document.addEventListener('touchmove', e => {
        if (!e.isTrusted || !start || e.touches.length !== 1) return;
        const t = e.touches[0];
        if (Math.hypot(t.clientX-start.x,t.clientY-start.y) >= 4) {
          const first = !dragging;
          dragging = true;
          activity(performance.now(), 'drag', first);
        }
      }, {capture:true,passive:true});
      for (const type of ['touchend','touchcancel']) {
        document.addEventListener(type, e => { if (e.isTrusted) release(); }, {capture:true,passive:true});
      }
      window.addEventListener('pagehide', release, {passive:true});
      document.addEventListener('visibilitychange', () => { if (document.hidden) release(); });
      document.addEventListener('wheel', e => {
        if (e.isTrusted && (e.deltaX || e.deltaY)) activity(performance.now());
      }, {capture:true,passive:true});
      document.addEventListener('scroll', e => {
        const now = performance.now();
        if (e.isTrusted && now-lastUser <= 350) activity(now);
      }, {capture:true,passive:true});
    })();
    """#
}

struct WatcherScrollPauseControls: View {
    @AppStorage(WatcherScrollPause.defaultsKey) private var seconds = 5
    var body: some View {
        Stepper(value: $seconds, in: 0...30) {
            HStack {
                Text("Watcher scroll-idle delay")
                Spacer()
                Text(seconds == 0 ? "Off" : "\(seconds)s").foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("contextPortWatcherScrollDelay")
        Text("Pause automatic commands and result delivery while scrolling; resume after the selected idle interval. Zero disables the pause.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

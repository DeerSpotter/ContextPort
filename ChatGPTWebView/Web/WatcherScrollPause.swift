import Foundation
import SwiftUI
import WebKit

// Only the visible ChatGPT WebView can pause its watcher. This does not alter
// scrolling, cancel an executing request or change authorization/receipts.
@MainActor
final class WatcherScrollPause: NSObject, ObservableObject, WKScriptMessageHandler {
    static let shared = WatcherScrollPause()
    nonisolated static let defaultsKey = "device.watcherScrollIdleSeconds"
    nonisolated static let waitDefaultsKey = "device.watcherScrollPreCountdownSeconds"
    nonisolated static let disabledKey = "device.commandWatcherDisabled"
    @Published var disabled = UserDefaults.standard.bool(forKey: WatcherScrollPause.disabledKey) {
        didSet {
            UserDefaults.standard.set(disabled, forKey: Self.disabledKey)
            if disabled {
                clearActive()
                manualPauseStarted = nil
                manuallyPaused = false
            }
        }
    }
    private static let handler = "contextPortWatcherScrollActivity"
    @Published private(set) var remainingSeconds = 0
    @Published private(set) var scrolling = false
    @Published private(set) var waiting = false
    @Published private(set) var manuallyPaused = false
    private var manualPauseStarted: TimeInterval?
    private weak var activeWeb: WKWebView?
    private var lastActivity: TimeInterval?
    private var ticker: Task<Void, Never>?
    private var generation = UUID()

    static var delay: Int {
        let defaults = UserDefaults.standard
        let value = defaults.object(forKey: defaultsKey) == nil ? 5 : defaults.integer(forKey: defaultsKey)
        return min(30, max(0, value))
    }

    static var preCountdownWait: Int {
        let defaults = UserDefaults.standard
        let value = defaults.object(forKey: waitDefaultsKey) == nil ? 15 : defaults.integer(forKey: waitDefaultsKey)
        return min(120, max(0, value))
    }

    private var automaticPauseActive: Bool { Self.delay > 0 && (scrolling || waiting || remainingSeconds > 0) }
    var isPaused: Bool { disabled || manuallyPaused || automaticPauseActive }
    var status: String {
        if manuallyPaused { return "Watcher manually paused — swipe up or tap play" }
        if scrolling { return "Watcher paused — scrolling" }
        if waiting { return "Watcher paused — idle wait" }
        return remainingSeconds > 0 ? "Watcher resumes in \(remainingSeconds)s" : "Watcher ready"
    }

    func permits(_ web: WKWebView) -> Bool {
        !disabled && !manuallyPaused && (activeWeb !== web || !automaticPauseActive)
    }

    func activate(_ web: WKWebView) {
        guard !disabled, activeWeb !== web else { return }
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

    // Manual override survives navigation within this app session. It is not
    // a permission change and never releases an approval or replays a receipt.
    func pauseManually() {
        guard !manuallyPaused else { return }
        manualPauseStarted = ProcessInfo.processInfo.systemUptime
        manuallyPaused = true
        generation = UUID()
        ticker?.cancel()
        ticker = nil
    }

    func resumeManually() {
        guard manuallyPaused else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let started = manualPauseStarted, let lastActivity {
            self.lastActivity = lastActivity + max(0, now - max(started, lastActivity))
        }
        manualPauseStarted = nil
        // Resume from the frozen idle timestamp, not a held-touch flag.
        if lastActivity != nil { update() }
        manuallyPaused = false
        if automaticPauseActive { startTickerIfNeeded() }
    }

    private func reset() {
        generation = UUID()
        ticker?.cancel()
        ticker = nil
        lastActivity = nil
        scrolling = false
        waiting = false
        remainingSeconds = 0
    }

    func install(on controller: WKUserContentController) {
        guard !disabled else { return }
        controller.add(self, contentWorld: .defaultClient, name: Self.handler)
        controller.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .defaultClient))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !disabled, message.name == Self.handler, message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.host == "chatgpt.com",
              let web = message.webView, activeWeb === web, web.window != nil,
              web.url?.host == "chatgpt.com", let event = message.body as? String,
              ["activity", "drag", "release"].contains(event), Self.delay > 0 else { return }
        // Automatic holds are based on the last movement timestamp, never
        // on a latched drag flag that depends on delivery of touchend.
        lastActivity = ProcessInfo.processInfo.systemUptime
        // While manually paused, track renewed scroll activity but never run
        // the automatic timer. A new movement replaces the frozen idle period.
        guard !manuallyPaused else {
            manualPauseStarted = lastActivity
            if !scrolling { scrolling = true }
            if waiting { waiting = false }
            if remainingSeconds != 0 { remainingSeconds = 0 }
            return
        }
        update()
        startTickerIfNeeded()
    }

    private func startTickerIfNeeded() {
        guard ticker == nil, !manuallyPaused, automaticPauseActive else { return }
        let token = generation
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard let self, self.generation == token else { return }
                self.update()
                if !self.automaticPauseActive { self.reset(); return }
            }
        }
    }

    private func update() {
        guard let lastActivity, Self.delay > 0 else { reset(); return }
        let idle = max(0, ProcessInfo.processInfo.systemUptime - lastActivity)
        let moving = idle < 0.25
        let idleSeconds = max(0, idle - 0.25)
        let wait = Double(Self.preCountdownWait)
        let preCountdown = !moving && idleSeconds < wait
        let remaining = moving || preCountdown ? 0 : max(0, Int(ceil(Double(Self.delay) - (idleSeconds - wait))))
        // Publish the new active phase before clearing the old one. The
        // shared presentation gate remains closed through both transitions.
        if moving && !scrolling { scrolling = true }
        if preCountdown && !waiting { waiting = true }
        if remainingSeconds != remaining { remainingSeconds = remaining }
        if scrolling != moving { scrolling = moving }
        if waiting != preCountdown { waiting = preCountdown }
    }

    // Observe trusted user movement without intercepting gestures or replacing
    // web APIs. Scroll events extend the delay only near user input, including
    // bounded momentum; scrolling itself cannot extend the input window.
    private static let script = #"""
    (() => {
      if (location.hostname !== 'chatgpt.com' || globalThis.__cpWatcherScrollObserver) return;
      globalThis.__cpWatcherScrollObserver = true;
      let lastPhysicalInput = -Infinity, lastSent = -Infinity, start = null, dragging = false;
      // A scroll event can be trusted even when caused by page layout or
      // programmatic scrolling. It must NEVER renew the physical-input window.
      const momentumWindowMs = 350;
      function activity(now, event = 'activity', immediate = false) {
        if (!immediate && now - lastSent < 60) return;
        lastSent = now;
        window.webkit.messageHandlers.contextPortWatcherScrollActivity.postMessage(event);
      }
      function physicalActivity(now, event = 'activity', immediate = false) {
        lastPhysicalInput = now;
        activity(now, event, immediate);
      }
      function release() {
        start = null;
        if (!dragging) return;
        dragging = false;
        physicalActivity(performance.now(), 'release', true);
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
          physicalActivity(performance.now(), 'drag', first);
        }
      }, {capture:true,passive:true});
      for (const type of ['touchend','touchcancel']) {
        document.addEventListener(type, e => { if (e.isTrusted) release(); }, {capture:true,passive:true});
      }
      window.addEventListener('pagehide', release, {passive:true});
      document.addEventListener('visibilitychange', () => { if (document.hidden) release(); });
      document.addEventListener('wheel', e => {
        if (e.isTrusted && (e.deltaX || e.deltaY)) physicalActivity(performance.now());
      }, {capture:true,passive:true});
      document.addEventListener('scroll', e => {
        const now = performance.now();
        if (e.isTrusted && now - lastPhysicalInput <= momentumWindowMs) activity(now);
      }, {capture:true,passive:true});
    })();
    """#
}

struct WatcherScrollPauseControls: View {
    @ObservedObject private var watcher = WatcherScrollPause.shared
    @AppStorage(WatcherScrollPause.defaultsKey) private var seconds = 5
    @AppStorage(WatcherScrollPause.waitDefaultsKey) private var waitSeconds = 15
    var body: some View {
        Toggle("Disable Command Watcher", isOn: $watcher.disabled)
            .accessibilityIdentifier("disableCommandWatcher")
        Text("Stops automatic and manual scans. After changing this switch, fully close and reopen ContextPort so every chat loads with the correct scroll listeners. Existing permissions and saved chats are preserved.")
            .font(.caption).foregroundStyle(.secondary)
        Stepper(value: $waitSeconds, in: 0...120) {
            HStack {
                Text("Wait before countdown")
                Spacer()
                Text("\(waitSeconds)s").foregroundStyle(.secondary)
            }
        }
        .disabled(watcher.disabled || seconds == 0)
        .accessibilityIdentifier("contextPortWatcherPreCountdownWait")
        Stepper(value: $seconds, in: 0...30) {
            HStack {
                Text("Resume countdown")
                Spacer()
                Text(seconds == 0 ? "Off" : "\(seconds)s").foregroundStyle(.secondary)
            }
        }
        .disabled(watcher.disabled)
        .accessibilityIdentifier("contextPortWatcherScrollDelay")
        Text("After scrolling stops, wait for the selected idle interval before starting the resume countdown. Any new scroll restarts both stages. Set the wait to zero for an immediate countdown; set the countdown to zero to disable scroll pausing.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

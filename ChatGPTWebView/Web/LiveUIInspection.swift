import Foundation
import WebKit
import UIKit

// Current authorized ChatGPT WebView only. This is a bounded, read-only
// structural inspection, not a remote browser, screenshot or arbitrary JS API.
@MainActor
enum LiveUIInspection {
    // In-memory only, so recovery can inspect the most recent structure even
    // when command recognition fails. Never capture other apps or background UI.
    private(set) static var lastSnapshot: Data?
    private(set) static var lastError = ""
    private static var nextCapture = Date.distantPast
    private static var capturedRoute: URL?

    static func refreshCacheIfDue(_ web: WKWebView, profile: String, expectedURL: URL) async {
        guard ChatHealth.enabled, AIFilePermissions.allows("inspect_ui"),
              UIApplication.shared.applicationState == .active else { return }
        if capturedRoute != expectedURL {
            lastSnapshot = nil; lastError = ""; nextCapture = .distantPast
            capturedRoute = expectedURL
        }
        guard Date() >= nextCapture else { return }
        nextCapture = Date().addingTimeInterval(20)
        do { _ = try await capture(web, profile: profile, expectedURL: expectedURL) }
        catch { lastError = "Current structural inspection unavailable: " + error.localizedDescription }
    }

    static func capture(_ web: WKWebView, profile: String, expectedURL: URL) async throws -> Data {
        func authorized() -> Bool {
            ChatHealth.enabled && AIFilePermissions.allows("inspect_ui") &&
            web.url == expectedURL && !web.isLoading && web.window != nil &&
            ChatHealth.thread(web, profile) != nil &&
            ChatHealth.thread(web, profile) == UserDefaults.standard.string(forKey: ChatHealth.key)
        }
        guard authorized() else { throw NativeFileError("Live UI inspection requires the active authorized saved chat.") }
        // Inspection can still report bundled structural metadata when the
        // active configuration is corrupt. Never use fallback rules to execute.
        let rules: ProviderSendRules
        let configurationError: Bool
        do { rules = try ProviderRuleStore.load().active; configurationError = false }
        catch { rules = ProviderSendRules(); configurationError = true }
        let args: [String: Any] = ["path": expectedURL.path, "expectedURL": expectedURL.absoluteString,
                                   "providerRules": rules.javascriptArguments]
        guard let raw = try await web.callAsyncJavaScript(script, arguments: args,
            in: nil, contentWorld: .defaultClient) as? String,
            raw.utf8.count <= 49152, authorized(),
            let page = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
            page["ok"] as? Bool == true else {
            throw NativeFileError("UI inspection unavailable, too large, or conversation changed.")
        }
        let companion = CompanionSession.shared
        let native: [String: Any] = [
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "commit": Bundle.main.object(forInfoDictionaryKey: "ContextPortSourceCommit") as? String ?? "unknown",
            "webview_width": Int(web.bounds.width),
            "webview_height": Int(web.bounds.height),
            "app_active": UIApplication.shared.applicationState == .active,
            "automatic_requests": ChatHealth.enabled,
            "shared_service_verified": companion.sampleVerified,
            "extension_safe_mode": ExtensionSafety.active,
            "extension_job_running": ExtensionEngine.shared.busy,
            "file_review_pending": PendingWriteReview.shared.expectedTicket != nil,
            "custom_tool_review_pending": CustomToolRegistry.shared.pending != nil,
            "developer_mode": UserDefaults.standard.bool(forKey: "developerModeEnabled")
        ]
        // No raw status strings (may include paths, tool output or request data).
        let data = try JSONSerialization.data(withJSONObject: [
            "schema_version": 1, "scope": "active_chatgpt_webview",
            "provider_configuration_invalid": configurationError,
            "native": native, "web": page, "captured_at": ISO8601DateFormatter().string(from: Date())
        ], options: [.sortedKeys])
        lastSnapshot = data
        lastError = ""
        return data
    }

    static let script = ChatHealth.probeHelpers + ChatHealth.composerHelpers + #"""
    if (location.origin !== 'https://chatgpt.com' || location.href !== expectedURL ||
        document.visibilityState !== 'visible') return JSON.stringify({ok:false});
    // Report known semantic labels only; arbitrary accessible labels, titles,
    // IDs, hrefs, values and all message/draft text are deliberately excluded.
    const knownLabels = new Set(['Send','Send prompt','Send message','Start Voice','Stop',
      'Stop generating','Stop response','Stop streaming','Dictate','Add files and more',
      'Copy','Read aloud','Share','More actions','Scroll to bottom','Expand',
      'Select ChatGPT model','New chat','Open sidebar','Close sidebar','Ask ChatGPT']);
    const knownIDs = new Set(['prompt-textarea','composer-submit-button','send-button',
      'stop-button','composer','composer-background']);
    const staticMarkers = ['data-turn-key','data-markdown-text-style','data-user-message-bubble',
      'data-turn-response','data-local-conversation-final-assistant','data-turn-finishing',
      'data-virtualized-turn','data-dil-response','data-d-streaming-reveal','data-d-stream-run',
      'data-message-author-role','data-message-id','data-turn-id','data-is-streaming',
      'data-composer-input','data-composer-body','data-composer-trailing-controls',
      'data-composer-attachments','data-composer-attachments-scroll-container',
      'data-composer-floating-surface','data-composer-layout','data-dictation-button',
      'data-dictation-recording-controls'];
    for (const name of markerAttributes) if (!staticMarkers.includes(name)) staticMarkers.push(name);
    const names = node => Array.from(node.attributes || [])
      .map(a=>a.name).filter(n=>/^data-[a-z0-9-]{1,79}$/.test(n)).slice(0,24);
    const geometry = node => {
      const r = node.getBoundingClientRect();
      return [r.x,r.y,r.width,r.height].map(n=>Number.isFinite(n)?Math.round(n):0);
    };
    const onscreen = node => {
      const [x,y,w,h] = geometry(node), s = getComputedStyle(node);
      return w>0 && h>0 && x+w>0 && y+h>0 && x<window.innerWidth && y<window.innerHeight &&
        s.display!=='none' && s.visibility!=='hidden' && !hiddenTurn(node);
    };
    const editor = findEditor(), chosenSend = findSendButton(editor);
    const describe = node => {
      const label = node.getAttribute('aria-label') || '';
      const id = node.getAttribute('id') || '';
      const testID = node.getAttribute('data-testid') || '';
      return {
        tag:node.tagName, rect:geometry(node),
        label:knownLabels.has(label)?label:null,
        id:knownIDs.has(id)?id:null, testID:knownIDs.has(testID)?testID:null,
        hasLabel:!!label, hasID:!!id, hasTestID:!!testID,
        markers:names(node), enabled:!node.disabled && node.getAttribute('aria-disabled')!=='true',
        focused:document.activeElement===node, composer:composerScopes(editor).some(scope=>scope.contains(node)),
        selectedEditor:node===editor, selectedSend:node===chosenSend,
        sendEligible:node.tagName==='BUTTON' && sendSemantic(node)
      };
    };
    // Prioritize composer candidates, then visible controls outside messages.
    // Never read hidden inputs, other frames, account content or message text.
    const controls = [...new Set([...editorChoices(),
      ...Array.from(document.querySelectorAll('button,[role="button"],textarea,[contenteditable="true"],[contenteditable="plaintext-only"]'))
        .filter(n=>!n.closest(modernTurnSelector) && !n.closest('[data-message-author-role]'))])]
      .filter(onscreen).slice(0,48).map(describe);
    const turn = latestRenderedTurn();
    const ancestors = [];
    for(let node=turn?.node, depth=0;node && depth<8;node=node.parentElement,depth++)
      ancestors.push({tag:node.tagName,markers:names(node)});
    const viewport = window.visualViewport;
    return JSON.stringify({ok:true,layout:currentLayout(),streaming:responseStreaming(),
      viewport:{width:Math.round(window.innerWidth),height:Math.round(window.innerHeight),
        visualWidth:Math.round(viewport?.width || window.innerWidth),
        visualHeight:Math.round(viewport?.height || window.innerHeight),
        scale:viewport?.scale || 1},
      composer:{editorCount:editorChoices().length,uniqueEditor:!!editor,
        uniqueSend:!!chosenSend,sendEnabled:buttonReady(chosenSend),
        draftPresent:!!editor && !!editorText(editor),attachmentsPresent:!!editor && hasComposerAttachments(editor),
        editorFocused:!!editor && (document.activeElement===editor || editor.contains(document.activeElement)),
        containers:composerScopeEntries(editor).map(item=>item.kind)},
      latestTurn:{role:turn?.role || 'unknown',hasIdentity:!!renderedTurnID(turn),ancestors},
      counts:Object.fromEntries(staticMarkers.map(name=>[name,document.querySelectorAll('['+name+']').length])),
      controls});
    """#
}

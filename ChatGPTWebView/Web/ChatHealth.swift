import Foundation
import WebKit

@MainActor
enum ChatHealth {
    static let authorize = Notification.Name("ContextPortAuthorizeHealth")
    static let key = "device.healthThread"
    static let defaults = UserDefaults.standard

    static var enabled: Bool { (defaults.object(forKey: "device.autoStart") as? Bool) ?? true }

    static func status(_ text: String) {
        if defaults.string(forKey: "device.healthStatus") != text {
            defaults.set(text, forKey: "device.healthStatus")
        }
    }

    static func thread(_ web: WKWebView, _ profile: String) -> String? {
        guard let url = web.url, url.scheme == "https", url.host == "chatgpt.com",
              url.port == nil, url.path.range(of: #"(^|/)c/[a-zA-Z0-9-]+$"#, options: .regularExpression) != nil
        else { return nil }
        return profile + "|" + url.path
    }

    static func bind(_ web: WKWebView, _ profile: String) {
        guard let id = thread(web, profile) else {
            defaults.set("Open a saved ChatGPT conversation first.", forKey: "device.healthStatus")
            return
        }
        defaults.set(id, forKey: key)
        defaults.set("Waiting for a diagnostics request.", forKey: "device.healthStatus")
    }

    // Only a fixed, non-sensitive report can leave the app through this route.
    static func monitor(_ web: WKWebView, _ profile: String) async {
        while !Task.isCancelled {
            if let id = thread(web, profile), id == defaults.string(forKey: key),
               web.window != nil, !web.isLoading {
                do {
                    let path = web.url?.path ?? ""
                    let args = ["path": path]
                    if let message = try await web.callAsyncJavaScript(probe, arguments: args,
                        in: nil, contentWorld: .page) as? String, !message.isEmpty,
                        message != defaults.string(forKey: "device.lastHealthRequest") {
                        status("Request detected. Checking the local companion…")
                        await CompanionSession.shared.refresh()
                        guard !Task.isCancelled, thread(web, profile) == id,
                              defaults.string(forKey: key) == id,
                              enabled else { return }
                        let events = defaults.stringArray(forKey: ChatDeviceRequest.history) ?? []
                        let saved = events.filter { $0.contains(" Saved ") }.count
                        let failed = events.filter { $0.contains(" Failed: ") }.count
                        let passed = CompanionSession.shared.status == "Connected locally. Approved sample read passed."
                        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
                        let report = "ContextPort device report. App build " + build +
                            ". MCP sample read " + (passed ? "passed" : "failed") +
                            ". Recent download events: \(saved) saved, \(failed) failed."
                        var result = try await web.callAsyncJavaScript(send,
                            arguments: ["path": path, "message": message, "report": report],
                            in: nil, contentWorld: .page) as? String
                        if result == "inserted" {
                            try await Task.sleep(nanoseconds: 350_000_000)
                            guard !Task.isCancelled, thread(web, profile) == id,
                                  defaults.string(forKey: key) == id, enabled else { return }
                            result = try await web.callAsyncJavaScript(submit,
                                arguments: ["path": path, "message": message, "report": report],
                                in: nil, contentWorld: .page) as? String
                        }
                        if let reason = result, reason.hasPrefix("Waiting:") {
                            status(reason)
                        } else {
                            defaults.set(message, forKey: "device.lastHealthRequest")
                            defaults.set(result ?? "Unable to submit report.", forKey: "device.healthStatus")
                        }
                    } else if defaults.string(forKey: "device.healthStatus")?.hasPrefix("Requested submission") != true {
                        status("Listening in this chat. The latest assistant message must end with the health request.")
                    }
                } catch {
                    defaults.set(error.localizedDescription, forKey: "device.healthStatus")
                }
            } else if defaults.string(forKey: key)?.isEmpty == false {
                status("Waiting for the authorized conversation to be open and loaded.")
            }
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
        }
    }

    static let checks = """
    function requestID() {
      if (location.origin !== 'https://chatgpt.com' || location.pathname !== path ||
          document.visibilityState !== 'visible' || document.querySelector('[data-testid="stop-button"]')) return '';
      const last = Array.from(document.querySelectorAll('[data-message-author-role]')).pop();
      if (!last || last.dataset.messageAuthorRole !== 'assistant' ||
          last.innerText.trim().split('\\n').pop().trim() !== 'CONTEXTPORT_HEALTH_REQUEST') return '';
      return last.dataset.messageId || last.closest('[data-turn-id]')?.dataset.turnId ||
        last.closest('[data-testid^=conversation-turn-]')?.dataset.testid || '';
    }
    """
    static let probe = checks + "\nreturn requestID();"
    static let composer = checks + """

    const editor = document.querySelector('#prompt-textarea[contenteditable="true"]');
    const form = editor?.closest('form') || editor?.closest('#composer-background');
    function clearToSend() {
      return requestID() === message && form && editor.isConnected &&
        !form.querySelector('img,video,audio,[data-testid*="attachment"],[aria-label*="Remove"]') &&
        !Array.from(form.querySelectorAll('input[type=file]')).some(x => x.files.length);
    }
    """
    static let send = composer + """

    if (!editor || !form) return 'Waiting: chat composer unavailable.';
    if (editor.innerText.trim()) return 'Waiting: clear the existing draft.';
    if (!clearToSend()) return 'Waiting: check for attachments or a changed conversation.';
    editor.focus();
    if (!document.execCommand('insertText', false, report)) return 'Could not insert report. Use manual diagnostics.';
    return "inserted";
    """
    static let submit = composer + """

    const button = form?.querySelector('[data-testid="send-button"],#composer-submit-button[aria-label*="Send"]');
    if (!clearToSend() || editor.innerText.trim() !== report || !button || button.disabled)
      return 'Review the draft and send manually.';
    button.click();
    return 'Requested submission. Check the conversation for delivery.';
    """
}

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
        if defaults.string(forKey: key) != id {
            defaults.removeObject(forKey: ContextPortFileGrant.key)
            defaults.removeObject(forKey: "device.lastHealthRequest")
        }
        defaults.set(id, forKey: key)
        defaults.set("Waiting for a diagnostics request.", forKey: "device.healthStatus")
    }

    private struct Request: Decodable {
        let id: String
        let operation: String
        let params: ContextPortNativeFiles.Parameters
    }

    // The conversation and selected folder must be authorized independently.
    // All filesystem operations are dispatched in native Swift, not in the page.
    static func monitor(_ web: WKWebView, _ profile: String) async {
        while !Task.isCancelled {
            if let id = thread(web, profile), id == defaults.string(forKey: key),
               web.window != nil, !web.isLoading {
                do {
                    let path = web.url?.path ?? ""
                    let args = ["path": path]
                    if let message = try await web.callAsyncJavaScript(probe, arguments: args,
                        in: nil, contentWorld: .page) as? String, !message.isEmpty,
                        let request = try? JSONDecoder().decode(Request.self, from: Data(message.utf8)),
                        request.id.range(of: #"^[A-Za-z0-9._-]{1,96}$"#, options: .regularExpression) != nil,
                        ["diagnostics", "list_files", "read_file"].contains(request.operation),
                        id + "|" + request.id != defaults.string(forKey: "device.lastHealthRequest") {
                        status("Request detected: " + request.operation)
                        let grantData = defaults.data(forKey: ContextPortFileGrant.key)
                        var passed = true
                        var data: Data
                        if request.operation == "diagnostics" {
                            await CompanionSession.shared.refresh()
                            let events = defaults.stringArray(forKey: ChatDeviceRequest.history) ?? []
                            let saved = events.filter { $0.contains(" Saved ") }.count
                            let failed = events.filter { $0.contains(" Failed: ") }.count
                            passed = CompanionSession.shared.sampleVerified
                            let grant = grantData.flatMap { ContextPortFileGrant.load($0) }
                            data = try JSONSerialization.data(withJSONObject: [
                                "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                                "local_mcp_sample_read": passed,
                                "native_file_grant": grant?.conversation == id,
                                "saved_downloads": saved, "failed_downloads": failed,
                                "transport": "contextport_native_webview"
                            ], options: [.sortedKeys])
                        } else {
                            do {
                                guard let grantData, let grant = ContextPortFileGrant.load(grantData),
                                      grant.conversation == id else {
                                    throw NativeFileError("Select a local folder for this conversation in ContextPort Settings.")
                                }
                                let operation = request.operation
                                let params = request.params
                                let result = try await Task.detached {
                                    try ContextPortNativeFiles.run(operation, params, grant: grant)
                                }.value
                                data = try JSONEncoder().encode(result)
                            } catch {
                                passed = false
                                data = try JSONSerialization.data(withJSONObject: ["error": error.localizedDescription])
                            }
                        }
                        guard !Task.isCancelled, thread(web, profile) == id,
                              defaults.string(forKey: key) == id, enabled,
                              request.operation == "diagnostics" || defaults.data(forKey: ContextPortFileGrant.key) == grantData
                        else { return }
                        let json = String(decoding: data, as: UTF8.self)
                        let report = "GF_COMPLETE\nid=" + request.id +
                            "\nworkspace=contextport\ncapability=local." + request.operation + "\nstate=" +
                            (passed ? "succeeded" : "failed") + "\npolling_required=false\nresult_json:\n" + json
                        var result = try await web.callAsyncJavaScript(send,
                            arguments: ["path": path, "message": message, "report": report],
                            in: nil, contentWorld: .page) as? String
                        if result == "inserted" {
                            try await Task.sleep(nanoseconds: 350_000_000)
                            guard !Task.isCancelled, thread(web, profile) == id,
                                  defaults.string(forKey: key) == id, enabled,
                                  request.operation == "diagnostics" || defaults.data(forKey: ContextPortFileGrant.key) == grantData else { return }
                            result = try await web.callAsyncJavaScript(submit,
                                arguments: ["path": path, "message": message, "report": report],
                                in: nil, contentWorld: .page) as? String
                        }
                        if let reason = result, reason.hasPrefix("Waiting:") {
                            status(reason)
                        } else {
                            if result == "Requested submission. Check the conversation for delivery." {
                                // Do not click twice when the provider has accepted a submission but
                                // the DOM has not rendered it yet. Confirm on this same conversation.
                                defaults.set(id + "|" + request.id, forKey: "device.lastHealthRequest")
                                var delivered = false
                                for _ in 0..<10 {
                                    try await Task.sleep(nanoseconds: 500_000_000)
                                    guard !Task.isCancelled, thread(web, profile) == id,
                                          defaults.string(forKey: key) == id else { return }
                                    delivered = (try await web.callAsyncJavaScript(confirm,
                                        arguments: ["path": path, "report": report],
                                        in: nil, contentWorld: .page) as? Bool) == true
                                    if delivered { break }
                                }
                                status(delivered ? "Delivered: matching GF_COMPLETE visible in the conversation."
                                    : "Submission requested, but delivery not verified. Send a new request ID to retry.")
                            } else {
                                status(result ?? "Unable to submit report.")
                            }
                        }
                    } else if defaults.string(forKey: "device.lastHealthRequest")?.hasPrefix(id + "|") != true {
                        status("Listening for native ContextPort requests in this authorized chat.")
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
      if (!last || last.dataset.messageAuthorRole !== 'assistant') return '';
      const text = last.innerText.trim();
      const match = text.match(/\\[\\[(CP_REQUEST|GFTASK)\\]\\]\\s*([\\s\\S]*?)\\s*\\[\\[\\/\\1\\]\\](?:\\s*\\x60{3})?\\s*$/);
      if (match) {
        try {
          const task = JSON.parse(match[2]);
          if (typeof task.id !== 'string' || !/^[A-Za-z0-9._-]{1,96}$/.test(task.id) ||
              task.workspace !== 'contextport' ||
              !['diagnostics','list_files','read_file'].includes(task.operation) ||
              !task.params || typeof task.params !== 'object' || Array.isArray(task.params) ||
              Object.keys(task.params).some(k => !['path','offset','limit'].includes(k))) return '';
          return JSON.stringify({id:task.id,operation:task.operation,params:task.params});
        } catch { return ''; }
      }
      if (text.split('\\n').pop().trim() !== 'CONTEXTPORT_HEALTH_REQUEST') return '';
      const id = last.dataset.messageId || last.closest('[data-turn-id]')?.dataset.turnId ||
        last.closest('[data-testid^=conversation-turn-]')?.dataset.testid || '';
      return id ? JSON.stringify({id,operation:'diagnostics',params:{}}) : '';
    }
    """
    static let probe = checks + "\nreturn requestID();"
    static let confirm = """
    if (location.origin !== 'https://chatgpt.com' || location.pathname !== path) return false;
    return Array.from(document.querySelectorAll('[data-message-author-role="user"]'))
      .some(node => node.innerText.trim() === report.trim());
    """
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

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
            DeveloperLiveInterceptorModel.native("permissions", "chat_denied", detail: "Not a saved ChatGPT conversation.", sessionID: profile)
            defaults.set("Open a saved ChatGPT conversation first.", forKey: "device.healthStatus")
            return
        }
        if defaults.string(forKey: key) != id {
            defaults.removeObject(forKey: ContextPortFileGrant.key)
            defaults.removeObject(forKey: "device.lastHealthRequest")
        }
        defaults.set(id, forKey: key)
        DeveloperLiveInterceptorModel.native("permissions", "chat_granted", detail: "Saved conversation authorized.", sessionID: profile)
        defaults.set("Waiting for a diagnostics request.", forKey: "device.healthStatus")
    }

    // Independent native handshake. Works without a saved conversation or Python.
    static func manualReport(_ web: WKWebView, _ profile: String) async -> String {
        let requestID = UUID().uuidString
        DeveloperLiveInterceptorModel.native("manual_test", "started", detail: "Independent local checks started.", sessionID: profile, requestID: requestID)
        let authorized = thread(web, profile).map { $0 == defaults.string(forKey: key) } ?? false
        let grant = defaults.data(forKey: ContextPortFileGrant.key).flatMap { ContextPortFileGrant.load($0) }
        let grantMatches = authorized && grant?.conversation == thread(web, profile)
        var native = "passed"
        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ContextPort-probe-" + requestID, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appendingPathComponent("probe.txt")
            let sample = Data(requestID.utf8)
            try sample.write(to: file, options: .atomic)
            if try Data(contentsOf: file) != sample { native = "failed: sample mismatch" }
        } catch { native = "failed: " + error.localizedDescription }
        var composer = "unavailable"
        do {
            composer = (try await web.callAsyncJavaScript(composerProbe, arguments: [:], in: nil, contentWorld: .page) as? String) ?? "no result"
        } catch { composer = "failed: " + error.localizedDescription }
        await CompanionSession.shared.refresh()
        let payload: [String: Any] = [
            "app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "native_file_io": native,
            "local_mcp_sample_read": CompanionSession.shared.sampleVerified,
            "composer": composer,
            "automatic_requests_enabled": enabled,
            "saved_conversation_authorized": authorized,
            "folder_grant_matches": grantMatches,
            "transport": "contextport_native_manual"
        ]
        DeveloperLiveInterceptorModel.native("manual_test", "completed", detail: "native_file_io_passed=\(native == "passed"); mcp_passed=\(CompanionSession.shared.sampleVerified); authorized=\(authorized); folder_granted=\(grantMatches); composer_ready=\(composer == "ready")", sessionID: profile, requestID: requestID)
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data("{}".utf8)
        return "CONTEXTPORT_DEVICE_REPORT\nid=" + requestID + "\nresult_json:\n" + String(decoding: data, as: UTF8.self)
    }

    enum ManualDelivery {
        case delivered
        case submittedUnverified
        case draftReady
        case unavailable
    }

    static func sendManualReport(_ report: String, in web: WKWebView,
                                 expectedURL: URL) async -> ManualDelivery {
        let rawID = report.split(separator: "\n").dropFirst().first.map(String.init) ?? ""
        let requestID = rawID.hasPrefix("id=") ? UUID(uuidString: String(rawID.dropFirst(3)))?.uuidString : nil
        func trace(_ phase: String, _ detail: String) {
            DeveloperLiveInterceptorModel.native("manual_delivery", phase, detail: detail, requestID: requestID)
        }
        trace("started", "User requested diagnostic report delivery.")
        guard report.hasPrefix("CONTEXTPORT_DEVICE_REPORT\n"), expectedURL.scheme == "https",
              expectedURL.host == "chatgpt.com", web.url == expectedURL,
              !web.isLoading else {
            trace("unavailable", "WebView is loading, unsupported, or changed URL.")
            return .unavailable
        }
        let args = ["report": report, "expectedURL": expectedURL.absoluteString]
        do {
            let inserted = (try await web.callAsyncJavaScript(manualInsert, arguments: args,
                in: nil, contentWorld: .page) as? Bool) == true
            trace("composer_insert", "inserted=\(inserted)")
            guard inserted else { return .unavailable }
            try await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled, web.url == expectedURL else {
                trace("cancelled", "URL changed or task cancelled after insertion.")
                return .draftReady
            }
            let clicked = (try await web.callAsyncJavaScript(manualSubmit, arguments: args,
                in: nil, contentWorld: .page) as? Bool) == true
            trace("composer_submit", "clicked=\(clicked)")
            guard clicked else { return .draftReady }
            // A new chat may acquire its permanent URL when the first message is sent.
            for _ in 0..<12 {
                try await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, web.url?.host == "chatgpt.com" else { break }
                let delivered = (try await web.callAsyncJavaScript(manualConfirm,
                    arguments: ["report": report], in: nil, contentWorld: .page) as? Bool) == true
                if delivered {
                    trace("delivery_confirmed", "Matching diagnostic report visible in chat.")
                    return .delivered
                }
            }
            trace("delivery_unverified", "Matching report not visible after submission.")
            return .submittedUnverified
        } catch {
            trace("failed", DeveloperLiveInterceptorModel.errorIdentity(error))
            return .submittedUnverified
        }
    }

    private struct Request: Decodable {
        let id: String
        let operation: String
        let params: ContextPortNativeFiles.Parameters
    }

    // Parse the latest provider-identified assistant turn, never arbitrary page text.
    private static func mapCommand(_ turn: ChatGPTLatestTurn) -> String? {
        guard turn.role == "assistant", turn.complete, !turn.id.isEmpty else { return nil }
        let text = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let markers = [("[[CP_REQUEST]]", "[[/CP_REQUEST]]"), ("[[GFTASK]]", "[[/GFTASK]]")]
        let starts = markers.compactMap { marker -> (Range<String.Index>, String)? in
            guard let range = text.range(of: marker.0, options: .backwards) else { return nil }
            return (range, marker.1)
        }
        guard let last = starts.max(by: { $0.0.lowerBound < $1.0.lowerBound }) else {
            if text.split(separator: "\n").last?.trimmingCharacters(in: .whitespacesAndNewlines) == "CONTEXTPORT_HEALTH_REQUEST" {
                let value: [String: Any] = ["id": turn.id, "operation": "diagnostics", "params": [:] as [String: Any]]
                if let data = try? JSONSerialization.data(withJSONObject: value) {
                    return String(decoding: data, as: UTF8.self)
                }
            }
            return nil
        }
        guard let close = text.range(of: last.1, range: last.0.upperBound..<text.endIndex) else { return nil }
        let suffix = text[close.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        // DIL escape wrapper and fenced code are permitted presentation delimiters only.
        guard suffix.isEmpty || suffix == "</escape>" || suffix == "```" ||
              suffix == "</escape>\n```" else { return nil }
        let body = Data(text[last.0.upperBound..<close.lowerBound].utf8)
        guard let value = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              value["workspace"] as? String == "contextport",
              let id = value["id"] as? String,
              id.range(of: #"^[A-Za-z0-9._-]{1,96}$"#, options: .regularExpression) != nil,
              let operation = value["operation"] as? String,
              ["diagnostics", "list_files", "read_file"].contains(operation),
              let params = value["params"] as? [String: Any],
              Set(params.keys).isSubset(of: ["path", "offset", "limit"]),
              let data = try? JSONSerialization.data(withJSONObject: ["id": id, "operation": operation, "params": params], options: [.sortedKeys])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // One executor for manual scans and foreground monitoring. Never replay chat history.
    private static var scanning = false
    private static var lastManualRequest: String?

    static func monitor(_ web: WKWebView, _ profile: String) async {
        while !Task.isCancelled {
            if enabled, let id = thread(web, profile), id == defaults.string(forKey: key),
               web.window != nil, !web.isLoading {
                _ = await scanOnce(web, profile, manual: false)
            }
            // A bounded provider read costs more than the old DOM-only poll.
            do { try await Task.sleep(nanoseconds: 8_000_000_000) } catch { return }
        }
    }

    static func scanOnce(_ web: WKWebView, _ profile: String, manual: Bool = true,
                         onProgress: ((String) -> Void)? = nil) async -> String {
        let started = Date()
        var correlation: String?
        func trace(_ phase: String, _ detail: String, distinct: Bool = false) {
            DeveloperLiveInterceptorModel.native("command", phase, detail: detail,
                sessionID: profile, requestID: correlation,
                durationMilliseconds: Date().timeIntervalSince(started) * 1000, distinct: distinct)
        }
        if manual { trace("scan_started", "Manual scan of latest assistant turn.") }
        if manual && scanning {
            trace("waiting", "Waiting for the automatic scan to release the executor.")
            onProgress?("Waiting for the current automatic scan…")
            for _ in 0..<150 {
                if !scanning || Task.isCancelled { break }
                do { try await Task.sleep(nanoseconds: 100_000_000) }
                catch { return "Command scan cancelled." }
            }
        }
        guard !Task.isCancelled else { return "Command scan cancelled." }
        guard !scanning else {
            if manual { trace("busy", "Executor still busy after bounded wait.") }
            return "Automatic scan is still busy. Tap Scan Last Command again."
        }
        guard let url = web.url, url.scheme == "https", url.host == "chatgpt.com",
              web.window != nil, !web.isLoading else {
            trace("webview_unavailable", "Missing, loading, or non-ChatGPT WebView.", distinct: !manual)
            return "Open the loaded ChatGPT conversation first."
        }
        let id = thread(web, profile)
        let authorized = id != nil && id == defaults.string(forKey: key)
        guard manual || (authorized && enabled) else { return "Automatic commands are not authorized." }
        scanning = true
        defer { scanning = false }
        func finish(_ text: String) -> String {
            if manual || !text.hasPrefix("No new command") { status(text) }
            return text
        }
        let path = url.path
        do {
            let message: String
            let mappedTurn: ChatGPTLatestTurn?
            if id != nil {
                onProgress?("Reading current conversation from Save Context transport…")
                let capture = try await ChatGPTConversationMapCapture.captureLatest(from: web)
                guard !Task.isCancelled else { return finish("Command scan cancelled.") }
                trace("capture", "source=\(capture.strategy); latest_role=\(capture.latest?.role ?? "none"); complete=\(capture.latest?.complete ?? false); reason=\(capture.reason)", distinct: !manual)
                guard let turn = capture.latest, let parsed = mapCommand(turn) else {
                    let reason = capture.latest == nil ? capture.reason :
                        capture.latest?.role != "assistant" ? "Latest turn is not an assistant response" :
                        capture.latest?.complete != true ? "Latest assistant turn is not finished" :
                        "Latest assistant turn contains no valid final command"
                    trace("probe_empty", reason, distinct: !manual)
                    return finish("No new command: " + reason)
                }
                mappedTurn = turn
                message = parsed
            } else {
                // Temporary Chat has no saved conversation map; retain explicit DOM
                // diagnostics only, with the original conversation permission rules.
                let raw = try await web.callAsyncJavaScript(probe, arguments: ["path": path],
                    in: nil, contentWorld: .page) as? String
                guard let raw, let envelope = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                      let parsed = envelope["message"] as? String, !parsed.isEmpty else {
                    trace("probe_empty", "Temporary-chat DOM command unavailable.", distinct: !manual)
                    return finish("No new command in Temporary Chat.")
                }
                mappedTurn = nil
                message = parsed
            }
            guard let request = try? JSONDecoder().decode(Request.self, from: Data(message.utf8)),
                  request.id.range(of: #"^[A-Za-z0-9._-]{1,96}$"#, options: .regularExpression) != nil,
                  ["diagnostics", "list_files", "read_file"].contains(request.operation) else {
                trace("invalid", "Native decoder rejected command schema.", distinct: !manual)
                return finish("Latest command is invalid or unsupported.")
            }
            correlation = request.id
            let requestKey = (id ?? profile + "|" + url.absoluteString) + "|" + request.id
            if defaults.string(forKey: "device.lastHealthRequest") == requestKey || lastManualRequest == requestKey {
                trace("duplicate", "Request already submitted.", distinct: !manual)
                return finish("No new command: the latest request has already been submitted.")
            }
            trace("detected", "operation=\(request.operation); source=\(manual ? "manual" : "automatic")")
            let grantData = defaults.data(forKey: ContextPortFileGrant.key)
            if request.operation != "diagnostics" && !authorized {
                trace("permission_denied", "Saved conversation not authorized.")
                return finish("Authorize this saved conversation and select a folder before running file commands.")
            }
            func stillAllowed() -> Bool {
                guard !Task.isCancelled, web.url == url, web.window != nil else { return false }
                if !manual && !enabled { return false }
                if authorized && (id != thread(web, profile) || defaults.string(forKey: key) != id) { return false }
                return request.operation == "diagnostics" ||
                    (authorized && defaults.data(forKey: ContextPortFileGrant.key) == grantData)
            }
            guard stillAllowed() else {
                trace("cancelled", "Conversation or permissions changed before execution.")
                return finish("Conversation or permissions changed.")
            }
            trace("execution_started", "authorized=\(authorized); operation=\(request.operation)")
            status("Running latest command: " + request.operation)
            onProgress?("Running " + request.operation + "…")
            var passed = true
            let data: Data
            if request.operation == "diagnostics" {
                await CompanionSession.shared.refresh()
                let events = defaults.stringArray(forKey: ChatDeviceRequest.history) ?? []
                let grant = grantData.flatMap { ContextPortFileGrant.load($0) }
                passed = CompanionSession.shared.sampleVerified
                data = try JSONSerialization.data(withJSONObject: [
                    "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                    "local_mcp_sample_read": passed,
                    "mcp_status": CompanionSession.shared.status,
                    "native_file_grant": authorized && grant?.conversation == id,
                    "saved_downloads": events.filter { $0.contains(" Saved ") }.count,
                    "failed_downloads": events.filter { $0.contains(" Failed: ") }.count,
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
                    trace("file_operation_failed", DeveloperLiveInterceptorModel.errorIdentity(error))
                    data = try JSONSerialization.data(withJSONObject: ["error": error.localizedDescription])
                }
            }
            trace("execution_finished", "success=\(passed); result_bytes=\(data.count)")
            func verifyLatest() async throws -> Bool {
                guard let mappedTurn else { return stillAllowed() }
                let fresh = try await ChatGPTConversationMapCapture.captureLatest(from: web)
                let same = fresh.latest == mappedTurn && stillAllowed()
                trace("revalidation", "latest_turn_unchanged=\(same)")
                return same
            }
            guard try await verifyLatest(), stillAllowed() else {
                trace("cancelled", "Conversation or permissions changed before composer insertion.")
                return finish("Command cancelled: conversation or permissions changed.")
            }
            let report = "GF_COMPLETE\nid=" + request.id +
                "\nworkspace=contextport\ncapability=local." + request.operation + "\nstate=" +
                (passed ? "succeeded" : "failed") + "\npolling_required=false\nresult_json:\n" + String(decoding: data, as: UTF8.self)
            onProgress?("Returning command result to chat…")
            let args: [String: Any] = ["path": path, "message": message, "report": report, "mapVerified": mappedTurn != nil]
            var result = try await web.callAsyncJavaScript(send, arguments: args,
                in: nil, contentWorld: .page) as? String
            trace("composer_insert", result ?? "No insertion result.")
            if result == "inserted" {
                try await Task.sleep(nanoseconds: 350_000_000)
                guard try await verifyLatest(), stillAllowed() else {
                    trace("cancelled", "Latest turn or permissions changed before submission; review draft.")
                    return finish("Command cancelled before submission; review the draft.")
                }
                result = try await web.callAsyncJavaScript(submit, arguments: args,
                    in: nil, contentWorld: .page) as? String
            }
            trace("composer_submit", result ?? "No submission result.")
            guard result == "Requested submission. Check the conversation for delivery." else {
                return finish(result ?? "Unable to submit result.")
            }
            if authorized {
                defaults.set(requestKey, forKey: "device.lastHealthRequest")
            } else {
                lastManualRequest = requestKey
            }
            for _ in 0..<(mappedTurn == nil ? 10 : 3) {
                try await Task.sleep(nanoseconds: mappedTurn == nil ? 500_000_000 : 1_500_000_000)
                guard stillAllowed() else { break }
                let delivered: Bool
                if mappedTurn != nil {
                    let fresh = try await ChatGPTConversationMapCapture.captureLatest(from: web)
                    delivered = fresh.latestUser?.content == report.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    delivered = (try await web.callAsyncJavaScript(confirm,
                        arguments: ["path": path, "report": report], in: nil, contentWorld: .page) as? Bool) == true
                }
                if delivered {
                    trace("delivery_confirmed", "Matching result visible in user message.")
                    return finish("Latest command result delivered: " + request.operation)
                }
            }
            trace("delivery_unverified", "Matching result not visible after submission.")
            return finish("Submission requested, but delivery not verified. Use a new request ID if retrying.")
        } catch {
            trace("failed", DeveloperLiveInterceptorModel.errorIdentity(error))
            return finish(Task.isCancelled ? "Command scan cancelled." : "Scan failed: " + error.localizedDescription)
        }
    }

    // Reuse a conservative composer search in both automatic and native paths.
    // No replacement of page APIs, no cookie extraction, and never overwrite a draft.
    static let composerHelpers = #"""
    function visible(el) {
      if (!el || !el.isConnected) return false;
      const r = el.getBoundingClientRect();
      const s = getComputedStyle(el);
      return r.width > 40 && r.height > 8 && s.visibility !== 'hidden' && s.display !== 'none';
    }
    function findEditor() {
      const selectors = ['#prompt-textarea', '[data-testid="composer"] [contenteditable="true"]',
        '[data-testid="composer"] textarea', '#composer-background [contenteditable="true"]',
        '#composer-background textarea', 'form [contenteditable="true"][role="textbox"]',
        'form textarea'];
      for (const selector of selectors) {
        const matches = Array.from(document.querySelectorAll(selector)).filter(el =>
          visible(el) && (el.tagName === 'TEXTAREA' || el.isContentEditable));
        if (matches.length === 1) return matches[0];
      }
      return null;
    }
    function editorText(el) {
      return (el.tagName === 'TEXTAREA' ? el.value : el.innerText || el.textContent || '').replace(/\r\n/g, '\n').trim();
    }
    function scopeFor(el) {
      return el?.closest('form') || el?.closest('#composer-background') || el?.closest('[data-testid="composer"]');
    }
    function hasAttachments(scope) {
      return !scope || !!scope.querySelector('img,video,audio,[data-testid*="attachment"],[aria-label*="Remove"]') ||
        Array.from(scope.querySelectorAll('input[type=file]')).some(el => el.files.length);
    }
    function insertReport(editor, report) {
      if (!editor || editorText(editor) || hasAttachments(scopeFor(editor))) return false;
      editor.focus();
      if (editor.tagName === 'TEXTAREA') {
        const setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')?.set;
        if (!setter) return false;
        setter.call(editor, report);
        editor.dispatchEvent(new Event('input', {bubbles:true}));
      } else {
        if (!document.execCommand('insertText', false, report)) return false;
      }
      return editorText(editor) === report.trim();
    }
    """#
    static let composerProbe = composerHelpers + """
    
    const editor = findEditor();
    return !editor ? 'not found' : hasAttachments(scopeFor(editor)) ? 'attachments present' :
        editorText(editor) ? 'draft present' : 'ready';
    """
    static let manualInsert = composerHelpers + """
    
    if (location.href !== expectedURL || location.origin !== 'https://chatgpt.com' ||
        document.querySelector('[data-testid="stop-button"]')) return false;
    return insertReport(findEditor(), report);
    """
    static let manualSubmit = composerHelpers + """

    if (location.href !== expectedURL || location.origin !== 'https://chatgpt.com' ||
        document.querySelector('[data-testid="stop-button"]')) return false;
    const editor = findEditor();
    const scope = scopeFor(editor);
    const button = scope?.querySelector('[data-testid="send-button"],#composer-submit-button[aria-label*="Send"],button[aria-label="Send prompt"],button[aria-label="Send message"]');
    if (!editor || editorText(editor) !== report.trim() || hasAttachments(scope) ||
        !visible(button) || button.disabled || button.getAttribute('aria-disabled') === 'true') return false;
    button.click();
    return true;
    """
    static let manualConfirm = """
    if (location.origin !== 'https://chatgpt.com') return false;
    return Array.from(document.querySelectorAll('[data-message-author-role="user"]'))
      .some(node => node.innerText.trim() === report.trim());
    """

    static let checks = """
    function requestID() {
      if (location.origin !== 'https://chatgpt.com' || location.pathname !== path ||
          document.visibilityState !== 'visible' || document.querySelector('[data-testid="stop-button"]')) return '';
      const messages = Array.from(document.querySelectorAll('[data-message-author-role]'));
      const last = messages.filter(node => !node.closest('[aria-hidden="true"]')).pop();
      if (!last || last.dataset.messageAuthorRole !== 'assistant') return '';
      const text = (last.innerText || last.textContent || '').replace(/\\u00a0/g, ' ').trim();
      // Inspect only the final command marker in the newest assistant turn.
      // Do not fall back to an earlier command if the last one is incomplete.
      const start = Math.max(text.lastIndexOf('[[CP_REQUEST]]'), text.lastIndexOf('[[GFTASK]]'));
      const match = start < 0 ? null : text.slice(start).match(/^\\[\\[(CP_REQUEST|GFTASK)\\]\\]\\s*([\\s\\S]*?)\\s*\\[\\[\\/\\1\\]\\](?:\\s*\\x60{3})?\\s*$/);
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
      if (start >= 0 || text.split('\\n').pop().trim() !== 'CONTEXTPORT_HEALTH_REQUEST') return '';
      const id = last.dataset.messageId || last.closest('[data-turn-id]')?.dataset.turnId ||
        last.closest('[data-testid^=conversation-turn-]')?.dataset.testid || '';
      return id ? JSON.stringify({id,operation:'diagnostics',params:{}}) : '';
    }
    """
    static let probe = checks + """

    const message = requestID();
    let reason = 'command_detected';
    if (!message) {
      if (location.origin !== 'https://chatgpt.com' || location.pathname !== path) reason = 'Conversation URL changed';
      else if (document.visibilityState !== 'visible') reason = 'Web document not visible';
      else if (document.querySelector('[data-testid="stop-button"]')) reason = 'Assistant response still streaming';
      else {
        const last = Array.from(document.querySelectorAll('[data-message-author-role]'))
          .filter(node => !node.closest('[aria-hidden="true"]')).pop();
        if (!last) reason = 'No message-role nodes found';
        else if (last.dataset.messageAuthorRole !== 'assistant') reason = 'Latest turn is not an assistant response';
        else {
          const text = last.innerText || last.textContent || '';
          const hasMarker = text.includes('[[CP_REQUEST]]') || text.includes('[[GFTASK]]') || text.includes('CONTEXTPORT_HEALTH_REQUEST');
          reason = hasMarker ? 'Latest command marker found but incomplete, invalid, or not at end of response' : 'Latest assistant response contains no supported command marker';
        }
      }
    }
    return JSON.stringify({message, reason});
    """
    static let confirm = """
    if (location.origin !== 'https://chatgpt.com' || location.pathname !== path) return false;
    return Array.from(document.querySelectorAll('[data-message-author-role="user"]'))
      .some(node => node.innerText.trim() === report.trim());
    """
    static let composer = checks + composerHelpers + """

    const editor = findEditor();
    const form = scopeFor(editor);
    function clearToSend() {
      const routeReady = location.origin === 'https://chatgpt.com' && location.pathname === path &&
        document.visibilityState === 'visible' && !document.querySelector('[data-testid="stop-button"]');
      return routeReady && (mapVerified === true || requestID() === message) &&
        editor && editor.isConnected && !hasAttachments(form);
    }
    """
    static let send = composer + """

    if (!editor || !form) return 'Waiting: chat composer unavailable.';
    if (editorText(editor) === report.trim() && clearToSend()) return 'inserted';
    if (editorText(editor)) return 'Waiting: clear the existing draft.';
    if (!clearToSend()) return 'Waiting: check for attachments or a changed conversation.';
    if (!insertReport(editor, report)) return 'Could not insert report. Open Connect & Test for the manual report.';
    return 'inserted';
    """
    static let submit = composer + """

    const button = form?.querySelector('[data-testid="send-button"],#composer-submit-button[aria-label*="Send"],button[aria-label="Send prompt"],button[aria-label="Send message"]');
    if (!clearToSend() || editorText(editor) !== report.trim() || !visible(button) || button.disabled || button.getAttribute('aria-disabled') === 'true')
      return 'Review the draft and send manually.';
    button.click();
    return 'Requested submission. Check the conversation for delivery.';
    """
}

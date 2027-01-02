import Foundation
import WebKit

// Provider-specific, data-only DOM identities. The adapter never reads credentials,
// alters network APIs, installs page hooks, or calls a private submission endpoint.
// Unknown/ambiguous controls fail closed; the manual reviewed route remains available.
@MainActor
enum AgentProviderAdapter {
    struct Rules {
        let host: String
        let route: String
        let editors: [String]
        let sends: String
        let users: String
        let assistants: String
        let stops: String
        let finalActions: String
        var arguments: [String: Any] {
            ["host": host, "editors": editors, "sends": sends, "users": users,
             "assistants": assistants, "stops": stops, "finalActions": finalActions]
        }
    }
    private static let commonStops = "button[data-testid='stop-button'],button[aria-label='Stop generating'],button[aria-label='Stop response'],button[aria-label='Stop streaming'],button[aria-label='Stop'],button[title='Stop generating']"
    private static let commonFinal = "button[aria-label='Copy'],button[aria-label='Copy response'],button[aria-label='Copy message'],button[aria-label='Good response'],button[aria-label='Bad response'],button[aria-label='Thumbs up'],button[data-testid='copy-turn-action-button'],button[data-testid='copy-button']"
    static func rules(_ provider: AIProviderID) -> Rules {
        switch provider {
        case .chatGPT:
            return Rules(host: "chatgpt.com", route: #"^/(?:[^/]+/)*c/[A-Za-z0-9-]{8,}/?$"#,
                editors: ["[data-composer-markdown][contenteditable='true']", "#prompt-textarea", "[data-testid='composer'] [contenteditable='true']"],
                sends: "button[data-testid='send-button'],button#composer-submit-button[aria-label='Send prompt'],button[aria-label='Send prompt'],button[aria-label='Send'],button[aria-label='Send message']",
                users: "[data-message-author-role='user'],[data-user-message-bubble]",
                assistants: "[data-message-author-role='assistant'],[data-markdown-text-style='assistant-message']",
                stops: commonStops + ",[data-turn-finishing]", finalActions: commonFinal)
        case .claude:
            return Rules(host: "claude.ai", route: #"^/chat/[A-Za-z0-9-]{8,}/?$"#,
                editors: [".ProseMirror[contenteditable='true']", "[data-testid='chat-input'][contenteditable='true']", "[role='textbox'][contenteditable='true']"],
                sends: "button[aria-label='Send message'],button[data-testid='send-button'],button[aria-label='Send Message']",
                users: "[data-message-author-role='user'],[data-testid='user-message'],.font-user-message,[data-testid*='human-message']",
                assistants: "[data-message-author-role='assistant'],[data-testid='assistant-message'],.font-claude-response",
                stops: commonStops + ",button[aria-label='Stop Response'],button[data-testid='stop-button']", finalActions: commonFinal + ",button[aria-label='Copy response to clipboard']")
        case .gemini:
            return Rules(host: "gemini.google.com", route: #"^/app/[A-Za-z0-9_-]{6,}/?$"#,
                editors: ["rich-textarea .ql-editor[contenteditable='true']", "rich-textarea [contenteditable='true']", ".ql-editor[contenteditable='true']"],
                sends: "button[aria-label='Send message'],button[aria-label='Send'],button.send-button",
                users: "user-query,[data-message-author-role='user'],[data-test-id='user-query'],[data-testid='user-query']",
                assistants: "model-response,[data-message-author-role='assistant'],[data-test-id='model-response'],[data-testid='model-response']",
                stops: commonStops + ",button[aria-label='Stop generating response'],button.stop-button", finalActions: commonFinal + ",button[aria-label='Copy response']")
        case .grok:
            return Rules(host: "grok.com", route: #"^/(?:chat|c)/[A-Za-z0-9_-]{8,}/?$"#,
                editors: ["textarea[placeholder='Ask anything']", "textarea", "[contenteditable='true'][role='textbox']"],
                sends: "button[aria-label='Send message'],button[aria-label='Submit'],button[data-testid='send-button']",
                users: "[data-testid='user-message']", assistants: "[data-testid='assistant-message']",
                stops: commonStops + ",button[aria-label='Stop generating response']", finalActions: commonFinal)
        case .deepSeek:
            return Rules(host: "chat.deepseek.com", route: #"^/(?:a/)?chat/s/[A-Za-z0-9_-]{8,}/?$"#,
                editors: ["#chat-input", "textarea[placeholder='Message DeepSeek']", "textarea"],
                sends: "button[aria-label='Send message'],button[aria-label='Send'],[role='button'][aria-label='Send'],button[data-testid='send-button']",
                users: "[data-virtual-list-item-key] .ds-message.d29f3d7d .fbb737a4",
                assistants: "[data-virtual-list-item-key] .ds-assistant-message-main-content",
                stops: commonStops + ",[role='button'][aria-label='Stop generating']", finalActions: commonFinal + ",[role='button'][aria-label='Copy']")
        case .customAPI:
            return Rules(host: "api.contextport.invalid", route: #"^/$"#,
                editors: [], sends: "", users: "", assistants: "", stops: "", finalActions: "")
        }
    }

    static func thread(provider: AIProviderID, slot: String, url: URL?) -> String? {
        let rule = rules(provider)
        guard let url, url.scheme == "https", url.host == rule.host, url.port == nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.range(of: rule.route, options: .regularExpression) != nil else { return nil }
        return slot + "|" + url.path
    }

    static func isNewConversation(provider: AIProviderID, url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.host == rules(provider).host,
              url.port == nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return false }
        switch provider {
        case .claude: return ["/new", "/new/"].contains(url.path)
        case .gemini: return ["", "/", "/app", "/app/"].contains(url.path)
        case .deepSeek: return ["", "/", "/a/chat", "/a/chat/"].contains(url.path)
        case .chatGPT, .grok: return ["", "/"].contains(url.path)
        case .customAPI: return false
        }
    }

    static func isWorkerURL(provider: AIProviderID, url: URL?) -> Bool {
        isNewConversation(provider: provider, url: url) || thread(provider: provider, slot: "worker", url: url) != nil
    }

    static func savedURL(provider: AIProviderID, slot: String, thread value: String) -> URL? {
        guard value.hasPrefix(slot + "|") else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = rules(provider).host
        components.path = String(value.dropFirst(slot.count + 1))
        guard let url = components.url, thread(provider: provider, slot: slot, url: url) == value else { return nil }
        return url
    }

    struct Observation {
        let state: String
        let draft: String
        let userMatched: Bool
        let answer: String?
        let finalProof: Bool
        let streaming: Bool
    }
    // Bounded callback; an uncertain mutating action is never automatically replayed.
    static func call(_ web: WKWebView, provider: AIProviderID, expectedURL: URL,
                     prompt: String, action: String, requireEmptyThread: Bool = false) async throws -> Observation {
        guard web.url == expectedURL, !web.isLoading else { throw NativeFileError("Target navigation changed.") }
        let args: [String: Any] = ["rule": rules(provider).arguments, "expectedURL": expectedURL.absoluteString,
                                   "prompt": prompt, "action": action, "requireEmptyThread": requireEmptyThread]
        let raw: Any = try await withCheckedThrowingContinuation { continuation in
            var finished = false
            func finish(_ result: Result<Any, Error>) {
                guard !finished else { return }
                finished = true
                continuation.resume(with: result)
            }
            web.callAsyncJavaScript(script, arguments: args, in: nil, in: .page) { result in finish(result) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                finish(.failure(NativeFileError("Provider adapter timed out; submission may be uncertain.")))
            }
        }
        guard web.url == expectedURL, let value = raw as? [String: Any],
              let state = value["state"] as? String else { throw NativeFileError("Target route or adapter result changed.") }
        return Observation(state: state, draft: value["draft"] as? String ?? "unknown",
                           userMatched: value["userMatched"] as? Bool ?? false,
                           answer: value["answer"] as? String, finalProof: value["finalProof"] as? Bool ?? false,
                           streaming: value["streaming"] as? Bool ?? false)
    }

    static let script = #"""
    const out = (state,extra={})=>({state,...extra});
    if(location.protocol!=='https:'||location.hostname!==rule.host||location.href!==expectedURL)
      return out('route_changed');
    const norm=s=>String(s||'').replace(/\s+/g,' ').trim();
    const text=e=>String(e?.innerText||e?.textContent||'').trim();
    const query=(s,root=document)=>Array.from(root.querySelectorAll(s));
    const shown=e=>{if(!e||!e.isConnected)return false;const r=e.getBoundingClientRect(),s=getComputedStyle(e);
      return r.width>0&&r.height>0&&s.display!=='none'&&s.visibility!=='hidden'&&!e.closest('[hidden],[inert],[aria-hidden="true"]');};
    const top=nodes=>nodes.filter(e=>!nodes.some(other=>other!==e&&other.contains(e)));
    const ready=e=>shown(e)&&!e.disabled&&e.getAttribute('aria-disabled')!=='true'&&!e.closest('[inert]');
    const streaming=query(rule.stops).some(shown);
    const users=top(query(rule.users).filter(e=>!e.closest('form,[contenteditable="true"]')));
    const assistants=top(query(rule.assistants).filter(e=>!e.closest('form,[contenteditable="true"]')&&!users.some(u=>u.contains(e)||e.contains(u))));
    const u=users.at(-1), a=assistants.at(-1);
    const userMatched=!!u&&norm(text(u))===norm(prompt);
    const follows=!!(u&&a&&(u.compareDocumentPosition(a)&Node.DOCUMENT_POSITION_FOLLOWING));
    // A positive action marker must be scoped to this assistant, not an old
    // message or a global toolbar. Do not mistake stability alone for completion.
    let finalProof=false;
    if(userMatched&&follows&&!streaming&&!a.closest('[aria-busy="true"]')){
      let scope=a;
      for(let i=0;scope&&i<5;i++,scope=scope.parentElement){
        if(scope===document.body||scope===document.documentElement||
          users.some(n=>scope.contains(n))||assistants.some(n=>n!==a&&scope.contains(n)))break;
        if(query(rule.finalActions,scope).some(shown)){finalProof=true;break;}
      }
    }
    const answer=userMatched&&follows?text(a):null;
    const observation={userMatched,answer,finalProof,streaming};
    if(action==='observe')return out('observed',observation);
    if(query('a[href*="/login"],a[href*="/sign-in"],a[href*="/signin"],button[data-testid="login-button"],button[data-testid="signup-button"]').some(shown))return out('sign_in_required',observation);
    if(streaming||query('[role="dialog"][aria-modal="true"]').some(shown))return out('provider_busy',observation);
    if(userMatched)return out('already_visible',observation);
    if(requireEmptyThread&&(users.length!==0||assistants.length!==0))return out('new_thread_not_empty',observation);
    let editor=null;
    for(const selector of rule.editors){
      const candidates=top(query(selector).filter(e=>shown(e)&&!e.readOnly&&!e.disabled));
      if(candidates.length>1)return out('ambiguous_composer',observation);
      if(candidates.length===1){editor=candidates[0];break;}
    }
    if(!editor||!(editor.matches('textarea,input')||editor.isContentEditable))return out('composer_not_found',observation);
    const read=()=>editor.matches('textarea,input')?editor.value:text(editor);
    const current=norm(read()), expected=norm(prompt);
    const draft=current===''?'empty':current===expected?'matching':'other';
    // A provider's attachment chips or pending uploads can accompany an empty
    // editor. Refuse to submit in that case; no file transfer is authorized.
    let scope=editor.closest('form,[data-testid="composer"],[data-testid="chat-input"],[data-composer-body],rich-textarea');
    if(!scope)scope=editor.parentElement?.parentElement;
    if(!scope||scope===document.body)return out('composer_scope_unknown',{...observation,draft});
    let attachmentScope=scope;
    for(let i=0;i<2;i++){const p=attachmentScope.parentElement;
      if(!p||p===document.body||users.some(n=>p.contains(n))||assistants.some(n=>p.contains(n)))break;
      attachmentScope=p;}
    if(query('input[type="file"],[data-testid*="file-chip"],[aria-label^="Remove file"],[aria-label^="Remove attachment"],[aria-label^="Remove image"],[class*="file-preview"],[data-composer-attachments-scroll-container]',attachmentScope).some(e=>e.matches('input[type="file"]')?!!e.files?.length:shown(e)))
      return out('attachments_present',{...observation,draft});
    if(draft==='other')return out('unrelated_draft',{...observation,draft});
    if(action==='probe')return out('ready',{...observation,draft});
    if(action==='insert'){
      if(draft!=='empty')return out('draft_not_empty',{...observation,draft});
      // An independent worker must not take keyboard focus from the visible chat.
      if(norm(read())!=='')return out('draft_changed',{...observation,draft:'other'});
      if(editor.matches('textarea,input')){
        const setter=Object.getOwnPropertyDescriptor(Object.getPrototypeOf(editor),'value')?.set;
        if(!setter)return out('editor_not_supported',{...observation,draft});
        setter.call(editor,prompt);
        editor.dispatchEvent(new InputEvent('input',{bubbles:true,inputType:'insertText',data:prompt}));
        editor.dispatchEvent(new Event('change',{bubbles:true}));
      }else{
        if(typeof DataTransfer!=='function'||typeof ClipboardEvent!=='function')
          return out('focus_free_paste_unavailable',{...observation,draft});
        const data=new DataTransfer();
        data.setData('text/plain',prompt);
        editor.dispatchEvent(new ClipboardEvent('paste',{
          clipboardData:data,bubbles:true,cancelable:true,composed:true
        }));
      }
      return out(norm(read())===expected?'inserted':'insert_uncertain',{...observation,draft:norm(read())===expected?'matching':'unknown'});
    }
    if(action==='send'||action==='sendProbe'){
      if(draft!=='matching')return out('draft_mismatch',{...observation,draft});
      const er=editor.getBoundingClientRect();
      const buttons=query(rule.sends).filter(b=>{
        if(!ready(b))return false;
        const r=b.getBoundingClientRect();
        return attachmentScope.contains(b)||(Math.abs(r.top-er.bottom)<100&&Math.abs(r.left-er.right)<180);
      });
      if(buttons.length!==1)return out(buttons.length?'ambiguous_send':'send_not_ready',{...observation,draft});
      if(location.href!==expectedURL||norm(read())!==expected||query(rule.stops).some(shown))
        return out('send_guard_changed',{...observation,draft});
      if(action==='sendProbe')return out('send_ready',{...observation,draft});
      buttons[0].click();
      return out('clicked',{...observation,draft});
    }
    return out('unsupported_action',observation);
    """#
}

import Foundation

enum DeveloperLiveInterceptorScript {
    // Runs only in WKContentWorld.defaultClient. Resource Timing exposes metadata,
    // not message bodies, socket frames or the HTTP method on iOS 16.
    // Capture early script events before the first Live poll. No response bodies or query strings.
    static let scriptHealth = """
    (() => {
        if (location.origin !== 'https://chatgpt.com' || window.__cpScriptHealth) return;
        const h = window.__cpScriptHealth = {loaded:0, failed:0, failures:[]};
        function observe(event) {
            const el = event.target;
            if (el?.tagName !== 'SCRIPT' || !el.src) return;
            let url;
            try { url = new URL(el.src); } catch { return; }
            if (url.origin !== location.origin || !url.pathname.startsWith('/cdn/assets/')) return;
            if (event.type === 'load') { h.loaded++; return; }
            h.failed++;
            if (h.failures.length >= 32) h.failures.shift();
            h.failures.push({url:url.pathname.slice(0,512),timestamp:Date.now()});
        }
        addEventListener('load',observe,true);
        addEventListener('error',observe,true);
    })();
    """

    static let disable = """
    const key = '__cpPassiveResources';
    window[key]?.observer?.disconnect();
    window[key]?.detachInput?.();
    delete window[key];
    return true;
    """

    static let installAndDrain = """
    const key = '__cpPassiveResources';
    let state = window[key];
    if (!state) {
        state = { events: [], dropped: 0, sequence: 0 };
        const record = event => {
            if (state.events.length >= 500) { state.events.shift(); state.dropped++; }
            state.events.push({ ...event, timestamp: Date.now(), id: String(performance.timeOrigin || Date.now()) + '-' + (++state.sequence) });
        };
        state.record = record;
        if (location.hostname === 'chatgpt.com' || location.hostname === 'claude.ai') {
            const counts = state.input = {touchstart:0, touchend:0, touchcancel:0, click:0, cancelledClicks:0, errors:0, rejections:0};
            const observe = e => {
                if (!e.isTrusted) return;
                counts[e.type]++;
                if (e.type === 'click') queueMicrotask(() => { if (e.defaultPrevented) counts.cancelledClicks++; });
            };
            const error = e => { if (e.target === window) counts.errors++; };
            const rejected = () => { counts.rejections++; };
            const types = ['touchstart','touchend','touchcancel','click'];
            for (const type of types) window.addEventListener(type,observe,{capture:true,passive:true});
            window.addEventListener('error',error,true);
            window.addEventListener('unhandledrejection',rejected,true);
            state.detachInput = () => {
                for (const type of types) window.removeEventListener(type,observe,true);
                window.removeEventListener('error',error,true);
                window.removeEventListener('unhandledrejection',rejected,true);
            };
        }
        record({kind:'navigation',phase:'document',url:location.href,detail:'Passive timing only. Browser body previews unavailable.'});
        state.observer = new PerformanceObserver(list => {
            for (const e of list.getEntries()) {
                record({kind:'resource',phase:'complete',url:e.name.slice(0,4096),
                    duration:e.duration, transferSize:e.transferSize || null,
                    status:e.responseStatus || null, detail:e.initiatorType + (e.name.includes("/cdn/assets/") ? " encoded=" + (e.encodedBodySize ?? "unknown") + " decoded=" + (e.decodedBodySize ?? "unknown") : "")});
            }
        });
        state.observer.observe({entryTypes:['resource']});
        window[key] = state;
    }
    if (location.hostname === 'chatgpt.com' || location.hostname === 'claude.ai') {
        const now = performance.now();
        if (!state.nextHealth || now >= state.nextHealth) {
            state.nextHealth = now + 3000;
            const nav = performance.getEntriesByType('navigation')[0];
            const composer = !!document.querySelector('#prompt-textarea,textarea,[contenteditable=true]');
            const streaming = !!document.querySelector('[data-testid=stop-button],[data-is-streaming=true],[data-turn-finishing],[aria-label="Stop generating"],[aria-label="Stop response"]');
            const modern = document.querySelectorAll('[data-turn-key]');
            const turns = modern.length ? modern : document.querySelectorAll('[data-message-author-role]');
            const messages = document.querySelectorAll('[data-message-author-role],[data-user-message-bubble],[data-turn-response="answer"],[data-local-conversation-final-assistant],[data-markdown-text-style="assistant-message"]');
            const last = messages[messages.length - 1];
            const role = last?.getAttribute('data-message-author-role') ||
                (last?.matches('[data-user-message-bubble]') ? 'user' : last ? 'assistant' : 'other');
            const assistant = role === 'assistant';
            const replyLength = assistant ? (last.textContent || '').length : 0;
            const progress = turns.length + ':' + role + ':' + replyLength + ':' + streaming;
            if (state.turnProgress !== progress) {
                state.turnProgress = progress;
                state.lastProgressAt = now;
            }
            const idle = Math.floor((now - state.lastProgressAt) / 1000);
            state.record({kind:'health',phase:'page_probe',detail:
                'ready=' + document.readyState + ' visibility=' + document.visibilityState +
                ' navigation=' + (nav?.type || 'unknown') + ' ageMs=' + Math.round(now) +
                ' composer=' + composer + ' streamingMarker=' + streaming +
                ' turns=' + turns.length + ' modern=' + !!modern.length + ' lastRole=' + (assistant ? 'assistant' : role === 'user' ? 'user' : 'other') +
                ' replyChars=' + replyLength + ' unchangedSeconds=' + idle});
        }
    }
    if (state.input) {
        const detail = JSON.stringify(state.input);
        if (detail !== state.previousInput) {
            state.previousInput = detail;
            state.record({kind:'health',phase:'input_state',detail});
        }
    }
    const health = window.__cpScriptHealth;
    if (health && state.lastCounts !== health.loaded + ':' + health.failed) {
        state.lastCounts = health.loaded + ':' + health.failed;
        state.record({kind:'script',phase:'summary',detail:'element loads=' + health.loaded + ', errors=' + health.failed});
        for (const failure of health.failures.splice(0)) state.record({kind:'script',phase:'error',...failure});
    }
    const result = JSON.stringify({events:state.events.splice(0),dropped:state.dropped});
    state.dropped = 0;
    return result;
    """
}

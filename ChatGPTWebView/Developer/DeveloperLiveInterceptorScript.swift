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
            const streaming = !!document.querySelector('[data-testid=stop-button],[data-is-streaming=true]');
            state.record({kind:'health',phase:'page_probe',detail:
                'ready=' + document.readyState + ' visibility=' + document.visibilityState +
                ' navigation=' + (nav?.type || 'unknown') + ' ageMs=' + Math.round(now) +
                ' composer=' + composer + ' streamingMarker=' + streaming});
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

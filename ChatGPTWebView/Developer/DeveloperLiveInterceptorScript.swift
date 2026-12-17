import Foundation

enum DeveloperLiveInterceptorScript {
    // Runs only in WKContentWorld.defaultClient. Resource Timing exposes metadata,
    // not message bodies, socket frames or the HTTP method on iOS 16.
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
        record({kind:'navigation',phase:'document',url:location.href,detail:'Passive timing only. Browser body previews unavailable.'});
        state.observer = new PerformanceObserver(list => {
            for (const e of list.getEntries()) {
                record({kind:'resource',phase:'complete',url:e.name.slice(0,4096),
                    duration:e.duration, transferSize:e.transferSize || null,
                    status:e.responseStatus || null, detail:e.initiatorType});
            }
        });
        state.observer.observe({entryTypes:['resource']});
        window[key] = state;
    }
    const result = JSON.stringify({events:state.events.splice(0),dropped:state.dropped});
    state.dropped = 0;
    return result;
    """
}

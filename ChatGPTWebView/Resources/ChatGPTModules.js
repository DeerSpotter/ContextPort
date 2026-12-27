// Installed at document start in WKContentWorld.defaultClient. WebKit owns
// module parsing, evaluation, integrity checks and the origin's HTTP cache.
(function installChatGPTModules(origin, testLegacyPreload) {
    'use strict';
    if (location.origin !== origin || window.__cpScriptHealth) return;
    const native = document.createElement('link').relList.supports?.('modulepreload') === true;
    const fallback = testLegacyPreload || !native;
    const health = window.__cpScriptHealth = {
        loaded: 0, failed: 0, failures: [], fallback, warmed: 0, repaired: 0, issue: null
    };
    const seen = new Set(), retries = new Set(), loaded = new Set();
    const failures = new Map(), queue = [];
    let active = 0;

    function asset(value) {
        if (!value) return;
        try {
            const url = new URL(value, document.baseURI);
            if (url.origin !== origin || url.username || url.password ||
                !/^\/cdn\/assets\/[a-z0-9_./-]+\.m?js$/i.test(url.pathname)) return;
            url.hash = '';
            return url.href;
        } catch { return; }
    }

    function summarize() {
        const issues = Array.from(failures.values());
        const required = issues.filter(item => item.required);
        const current = required.length ? required : issues;
        health.issue = current.length ? {
            required: required.length > 0,
            retrying: current.some(item => item.retrying),
            refilled: current.every(item => item.refilled),
            count: current.length,
            reason: current[0].reason
        } : null;
    }

    function record(url, reason, required) {
        const path = new URL(url).pathname;
        const previous = failures.get(url);
        if (previous?.required && !required) return;
        if (!previous || previous.reason !== reason || previous.required !== required) {
            health.failed++;
            if (health.failures.length === 32) health.failures.shift();
            health.failures.push({url:path.slice(0,512), detail:reason, timestamp:Date.now()});
        }
        failures.set(url, {reason, required, retrying: previous?.retrying || false});
        summarize();
    }

    // A fetch warms HTTP cache only. Never evaluate a fetched body or
    // insert another script tag. A failed module import needs a new document.
    async function warm(job) {
        const {url, repair, integrity, referrerPolicy} = job;
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), 7000);
        let failure;
        try {
            const options = {mode:'same-origin', credentials:'same-origin', redirect:'error',
                cache:repair ? 'reload' : 'default', signal:controller.signal};
            if (integrity) options.integrity = integrity;
            if (referrerPolicy) options.referrerPolicy = referrerPolicy;
            const response = await fetch(url, options);
            if (!response.ok) failure = 'HTTP ' + response.status;
            else if (!/^(?:application|text)\/(?:x-)?(?:java|ecma)script\b/i.test(response.headers.get('Content-Type') || ''))
                failure = 'unexpected script type';
            else if (response.body) {
                // Consume large bundles incrementally instead of retaining
                // several complete JavaScript files in the web process.
                const reader = response.body.getReader();
                while (!(await reader.read()).done) { /* drain the HTTP response */ }
            } else failure = 'empty script response';
        } catch (error) {
            failure = controller.signal.aborted ? 'request timed out' : 'request failed';
        } finally { clearTimeout(timer); }
        if (loaded.has(url) || (!repair && retries.has(url))) return;
        const item = failures.get(url);
        if (failure) record(url, failure, !!item?.required);
        else {
            if (repair) {
                health.repaired++;
                if (item) item.refilled = true;
            }
            else health.warmed++;
            if (!item?.required) failures.delete(url);
        }
        if (repair && failures.has(url)) failures.get(url).retrying = false;
        summarize();
    }

    function drain() {
        while (active < 4 && queue.length) {
            const job = queue.shift();
            if (loaded.has(job.url) || (!job.repair && retries.has(job.url))) continue;
            active++;
            warm(job).finally(() => { active--; drain(); });
        }
    }

    function failed(url, required, el, reason) {
        if (!url || (!required && loaded.has(url))) return;
        if (required) loaded.delete(url);
        record(url, reason, required);
        if (retries.has(url)) return;
        retries.add(url);
        failures.get(url).retrying = true;
        summarize();
        queue.unshift({url, repair:true, integrity:el?.integrity, referrerPolicy:el?.referrerPolicy});
        drain();
    }

    function resourceEvent(event) {
        if (!event.isTrusted) return;
        const el = event.target;
        if (event.type === 'error' && el === window) {
            importError(event.message);
            return;
        }
        const script = el?.tagName === 'SCRIPT';
        const hint = el?.tagName === 'LINK' &&
            (el.relList.contains('modulepreload') || (el.relList.contains('preload') && el.as === 'script'));
        if (!script && !hint) return;
        const url = asset(script ? el.src : el.href);
        if (!url) return;
        if (event.type === 'error') {
            failed(url, script, el, script ? 'script load failed' : 'preload failed');
        } else {
            if (script) { loaded.add(url); health.loaded++; }
            if (script || !failures.get(url)?.required) failures.delete(url);
            summarize();
        }
    }
    addEventListener('load', resourceEvent, true);
    addEventListener('error', resourceEvent, true);
    function importError(message) {
        const detail = String(message || '');
        if (!/failed to fetch dynamically imported module|importing a module script failed|loading chunk .* failed/i.test(detail)) return;
        const match = detail.match(/https:\/\/[^\s"'<>]+\.m?js(?:\?[^\s"'<>]*)?/i);
        if (match) failed(asset(match[0]), true, null, 'module import failed');
    }
    addEventListener('unhandledrejection', event => {
        if (event.isTrusted) importError(event.reason?.message || event.reason);
    });
    if (typeof PerformanceObserver === 'function' && typeof PerformanceResourceTiming !== 'undefined' &&
        'responseStatus' in PerformanceResourceTiming.prototype) {
        new PerformanceObserver(list => {
            for (const entry of list.getEntries()) {
                if (entry.initiatorType === 'script' && entry.responseStatus >= 400)
                    failed(asset(entry.name), true, null, 'HTTP ' + entry.responseStatus);
            }
        }).observe({entryTypes:['resource']});
    }

    if (!fallback) return;
    function hint(el) {
        if (el.tagName !== 'LINK' || !el.relList.contains('modulepreload') ||
            (el.as && el.as !== 'script') || (el.media && !matchMedia(el.media).matches)) return;
        const url = asset(el.href);
        if (!url || seen.has(url) || loaded.has(url)) return;
        seen.add(url);
        queue.push({url, repair:false, integrity:el.integrity, referrerPolicy:el.referrerPolicy});
        drain();
    }
    // Watch only the document head once it exists. Token-by-token message
    // updates in the body must never trigger a preload scan.
    function watchHead() {
        const head = document.head;
        if (!head) return false;
        const observer = new MutationObserver(records => {
            for (const record of records) {
                if (record.type === 'attributes') hint(record.target);
                for (const node of record.addedNodes) hint(node);
            }
        });
        observer.observe(head, {childList:true, subtree:true, attributes:true, attributeFilter:['rel','href']});
        for (const el of head.querySelectorAll('link[rel~="modulepreload"]')) hint(el);
        return true;
    }
    if (!watchHead()) {
        const startup = new MutationObserver(() => { if (watchHead()) startup.disconnect(); });
        startup.observe(document, {childList:true, subtree:true});
    }
})

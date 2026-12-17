#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>

@interface WKWebView (CPChatLifecycle)
- (void)cp_registerTemporaryChatDefault;
- (void)cp_installAssetFailureMonitorIfNeeded;
- (void)cp_workNavigationCommitted:(NSNotification *)note;
- (void)cp_assetNavigationCommitted:(NSNotification *)note;
@end

static const void *CPConversationScrollGuardInstalledKey = &CPConversationScrollGuardInstalledKey;

@interface WKWebView (ContextPortConversationScrollGuard)
- (void)cp_installConversationScrollGuardIfNeeded;
@end

@implementation WKWebView (ContextPortConversationScrollGuard)

void CPInstallConversationScrollGuard(WKWebView *webView) {
    if ([objc_getAssociatedObject(webView, CPConversationScrollGuardInstalledKey) boolValue]) return;
    [webView cp_registerTemporaryChatDefault];
    [webView cp_installAssetFailureMonitorIfNeeded];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:webView selector:@selector(cp_workNavigationCommitted:) name:@"CPChatNavigationCommitted" object:webView];
    [center addObserver:webView selector:@selector(cp_assetNavigationCommitted:) name:@"CPChatNavigationCommitted" object:webView];
    [webView cp_installConversationScrollGuardIfNeeded];
}

- (BOOL)cp_isChatGPTConversationScrollGuardURL:(NSURL *)url {
    NSString *host = url.host.lowercaseString;
    if (host.length == 0) return NO;
    return [host isEqualToString:@"chatgpt.com"] || [host hasSuffix:@".chatgpt.com"];
}

- (void)cp_installConversationScrollGuardIfNeeded {
    if ([objc_getAssociatedObject(self, CPConversationScrollGuardInstalledKey) boolValue]) return;

    NSString *source = @"(() => {"
        "if (!/(^|\\.)chatgpt\\.com$/.test(location.hostname)) return;"
        "if (window.__contextPortConversationScrollGuard?.installed) return;"
        "const turnSelector='[data-turn-key],[data-message-author-role],section[data-testid^=conversation-turn-],[data-testid*=conversation-turn]';"
        "const surfaceSelector='[role=dialog],[aria-modal=true],aside,nav,[data-testid*=sidebar],[data-testid*=settings],[data-testid*=modal],[class*=sidebar],[class*=settings],[class*=modal],[class*=drawer]';"
        "const guard={installed:true,pausedByGuard:false,resumeWasEnabled:false,scheduled:false,frame:null,timer:null,observer:null};"
        "const surfaces=new Set(), witnesses=new WeakMap();let indexed=false,lastRebuild=-Infinity;"
        "const visible=e=>{if(!(e instanceof Element)||!e.isConnected)return false;const r=e.getBoundingClientRect();const s=getComputedStyle(e);return r.width>0&&r.height>0&&s.display!=='none'&&s.visibility!=='hidden'&&s.opacity!=='0'};"
        "const pointTurn=()=>{const points=[[.5,.2],[.5,.4],[.5,.6],[.5,.8],[.25,.35],[.75,.35],[.25,.7],[.75,.7]];for(const p of points){const hit=document.elementFromPoint(innerWidth*p[0],innerHeight*p[1]);const turn=hit?.closest?.(turnSelector);if(turn&&visible(turn))return turn}return null};"
        "const state=()=>window.__contextPortChatScrollRecoveryState;"
        // Positive ownership witnesses are safe to reuse only while the node
        // still belongs to the same container and matches the current selector.
        "const ownsConversation=e=>{if(!(e instanceof HTMLElement))return false;let turn=witnesses.get(e);if(turn&&e.contains(turn)&&turn.matches(turnSelector))return true;turn=e.querySelector(turnSelector);if(turn){witnesses.set(e,turn);return true}witnesses.delete(e);return false};"
        // Keep candidate membership incremental; geometry and visibility are
        // deliberately never cached across evaluations.
        "const addSurface=e=>{if(e.matches(surfaceSelector))surfaces.add(e);else surfaces.delete(e)};"
        "const addTree=e=>{if(!(e instanceof Element)||!e.isConnected)return;addSurface(e);for(const child of e.querySelectorAll(surfaceSelector))surfaces.add(child)};"
        "const updateIndex=records=>{if(!indexed)return;let removed=false;for(const record of records){if(record.type==='attributes'){if(['role','aria-modal','data-testid','class'].includes(record.attributeName))addSurface(record.target);continue}for(const node of record.addedNodes)addTree(node);if(!removed)for(const node of record.removedNodes){if(node instanceof Element){removed=true;break}}}if(removed)for(const e of surfaces){if(!e.isConnected)surfaces.delete(e)}};"
        "const rebuild=()=>{surfaces.clear();for(const e of document.querySelectorAll(surfaceSelector))surfaces.add(e);indexed=true;lastRebuild=performance.now();guard.performanceCounters.index_rebuilds++};"
        "const blockingSurface=()=>{if(!indexed||performance.now()-lastRebuild>=2000)rebuild();for(const e of surfaces){if(!e.isConnected||!e.matches(surfaceSelector)){surfaces.delete(e);continue}const r=e.getBoundingClientRect();if(r.width<=0||r.height<=0)continue;if(!e.matches('[role=dialog],[aria-modal=true]')&&r.width<innerWidth*.65&&r.height<innerHeight*.65)continue;const style=getComputedStyle(e);if(style.display!=='none'&&style.visibility!=='hidden'&&style.opacity!=='0')return e}return null};"
        "const detachInvalidTarget=s=>{const target=s?.scrollTarget;if(!target||ownsConversation(target))return;if(s.scrollListener)try{target.removeEventListener('scroll',s.scrollListener)}catch(_){}s.scrollTarget=null;s.scrollListener=null;s.lastTop=0};"
        "const pause=()=>{if(!guard.active)return;const s=state();if(!s)return;if(!guard.pausedByGuard)guard.resumeWasEnabled=Boolean(s.followLatest);guard.pausedByGuard=true;s.followLatest=false;detachInvalidTarget(s)};"
        // A hit test cannot affect the normal unblocked/unpaused decision.
        "const evaluateCore=()=>{if(!guard.active)return;const s=state();if(!s)return;const pending=guard.observer?.takeRecords();if(pending?.length)updateIndex(pending);const target=s.scrollTarget;if(target&&!ownsConversation(target)){pause();return}const blocked=blockingSurface();if(blocked){pause();return}if(guard.pausedByGuard){const resume=guard.resumeWasEnabled;guard.pausedByGuard=false;guard.resumeWasEnabled=false;if(resume&&!s.historyReading){s.followLatest=true;s.followStartedAt=Date.now()}}};"
        "guard.performanceCounters={count:0,total_ms:0,max_ms:0,index_rebuilds:0,hit_test_passes:0,mutation_batches:0,index_total_ms:0,index_max_ms:0};"
        "const evaluate=()=>{if(guard.frame!==null){cancelAnimationFrame(guard.frame);guard.frame=null}guard.scheduled=false;const began=performance.now();try{return evaluateCore()}finally{const m=guard.performanceCounters;const elapsed=Math.max(0,performance.now()-began);m.count++;m.total_ms+=elapsed;m.max_ms=Math.max(m.max_ms,elapsed)}};"
        "const schedule=()=>{if(!guard.active||guard.scheduled)return;guard.scheduled=true;guard.frame=requestAnimationFrame(()=>{guard.frame=null;evaluate()})};"
        "document.addEventListener('scroll',event=>{if(!guard.active)return;const target=event.target===document?document.scrollingElement:event.target;if(!(target instanceof Element)||ownsConversation(target))return;if(target.matches(surfaceSelector)||target.closest(surfaceSelector))pause()},{capture:true,passive:true});"
        "for(const type of ['wheel','touchstart','pointerdown'])document.addEventListener(type,event=>{if(!guard.active)return;const target=event.target instanceof Element?event.target:null;if(!target)return;if(target.matches(surfaceSelector)||target.closest(surfaceSelector)){pause();return}const control=target.closest('button,a,[role=button]');if(control&&!control.closest(turnSelector)){const label=String(control.getAttribute('aria-label')||control.getAttribute('title')||control.textContent||'');if(/settings|sidebar|menu|navigation|profile|account/i.test(label))pause()}},{capture:true,passive:true});"
        "let touchY=null;document.addEventListener('touchstart',event=>{const target=event.target instanceof Element?event.target:null;touchY=target?.closest(turnSelector)?event.touches[0]?.clientY:null},{capture:true,passive:true});"
        "document.addEventListener('touchmove',event=>{if(touchY===null)return;const y=event.touches[0]?.clientY;if(typeof y!=='number'||Math.abs(y-touchY)<3)return;const s=state();if(s&&!s.gesture)s.beginReading?.();if(s)s.userUntil=Date.now()+1200},{capture:true,passive:true});"
        "const endTouch=()=>{touchY=null;const s=state();if(s?.gesture)s.endReading?.()};"
        "document.addEventListener('touchend',endTouch,{capture:true,passive:true});document.addEventListener('touchcancel',endTouch,{capture:true,passive:true});"
        "document.addEventListener('wheel',event=>{const target=event.target instanceof Element?event.target:null;if(!target?.closest(turnSelector))return;const s=state();if(!s)return;s.beginReading?.();s.gesture=false;s.userUntil=Date.now()+1200},{capture:true,passive:true});"
        "document.addEventListener('focusin',event=>{const target=event.target instanceof Element?event.target:null;if(target&&(target.matches(surfaceSelector)||target.closest(surfaceSelector)))pause()},true);"
        "guard.observer=new MutationObserver(records=>{guard.performanceCounters.mutation_batches++;const began=performance.now();try{updateIndex(records)}finally{const m=guard.performanceCounters;const elapsed=Math.max(0,performance.now()-began);m.index_total_ms+=elapsed;m.index_max_ms=Math.max(m.index_max_ms,elapsed)}schedule()});"
        "const observe=()=>{const root=document.documentElement;if(!root){setTimeout(observe,0);return}guard.observer.observe(root,{subtree:true,childList:true,attributes:true,attributeFilter:['aria-hidden','aria-modal','data-state','open','style','class','role','data-testid','hidden']})};"
        "window.__contextPortConversationScrollGuard=guard;"
        "guard.active=false;guard.setActive=active=>{if(guard.active===active)return;guard.active=active;indexed=false;surfaces.clear();if(active){observe();evaluate();return}guard.observer.disconnect();if(guard.pausedByGuard&&state())state().followLatest=guard.resumeWasEnabled;guard.pausedByGuard=false;guard.resumeWasEnabled=false};"
        "for(const name of ['resize','pageshow','transitionend','animationend','focusout'])window.addEventListener(name,schedule,true);document.addEventListener('visibilitychange',schedule);"
        "evaluate();"
    "})()";

    WKUserScript *script = [[WKUserScript alloc]
        initWithSource:source
        injectionTime:WKUserScriptInjectionTimeAtDocumentStart
        forMainFrameOnly:YES];
    [self.configuration.userContentController addUserScript:script];
    objc_setAssociatedObject(self, CPConversationScrollGuardInstalledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if ([self cp_isChatGPTConversationScrollGuardURL:self.URL]) {
        [self evaluateJavaScript:source completionHandler:nil];
    }
}

@end

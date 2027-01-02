#import <Foundation/Foundation.h>
#import <WebKit/WebKit.h>
NS_ASSUME_NONNULL_BEGIN
NSDictionary<NSString *, NSString *> *CPInvoke(NSString *source, NSString *mode, NSString *value, NSString *grants);
NSString *CPContextPortApplicationSupportPath(void);
NSString *CPContextPortDocumentsPath(void);
NSString *CPContextPortCachesPath(void);
NSString *CPContextPortTemporaryPath(void);
BOOL CPContextPortIsContainerFree(void);
NS_ASSUME_NONNULL_END

// Returns a POSIX error code. Output is written only to the caller's descriptor.
int CPDeviceRead(NSString * _Nonnull path, BOOL listing, int output);
int CPScopedOpen(int root, NSString * _Nonnull path);
NSString * _Nullable CPFileIdentity(int fd);
int CPReviewedChange(int parent, NSString * _Nonnull name, int payload, BOOL deleting);
NSString * _Nonnull CPReaderStage(void);

// Explicit lifecycle hooks for app-owned chat WebViews, no swizzling.
void CPInstallChatScrollRecovery(WKWebView * _Nonnull webView);
void CPAttachChatScrollRecovery(WKWebView * _Nonnull webView);
NSString * _Nullable CPChatDependencyScript(void);
void CPInstallConversationScrollGuard(WKWebView * _Nonnull webView);

// Read-only process metadata using the app's existing identity.
NSDictionary<NSString *, id> * _Nonnull CPProcessSnapshot(void);

// Locally approved terminal commands; normal app identity, not the protected helper.
NSDictionary<NSString *, id> * _Nonnull CPLocalShell(NSString * _Nonnull command, NSString * _Nonnull directory, NSString * _Nonnull interpreter, NSString * _Nonnull runtime);

// OS-authenticated sudo, used only by the locally reviewed native command bridge.
NSDictionary<NSString *, id> * _Nonnull CPSudoValidate(NSString * _Nonnull password);
NSDictionary<NSString *, id> * _Nonnull CPSudoRunReviewed(NSString * _Nonnull command, NSString * _Nonnull directory);
NSDictionary<NSString *, id> * _Nonnull CPSudoInvalidate(void);

// User-started local Fish PTY; no remote endpoint or elevated helper.
NSDictionary<NSString *, id> * _Nonnull CPStartFishTerminal(NSString * _Nonnull root, NSString * _Nonnull home, int cols, int rows);
// User-started local ZSH PTY, with ordinary app identity and manual authentication.
NSDictionary<NSString *, id> * _Nonnull CPStartRootlessZshTerminal(int cols, int rows);
int CPResizeFishTerminal(int fd, int cols, int rows);

// Read-only process measurements; app process only, not WebKit subprocesses.
NSDictionary<NSString *, id> * _Nonnull CPPerformanceProcessSample(void);

// Explicit native log stream. Main-actor lifecycle, session-token ownership.
NSDictionary<NSString *, id> * _Nonnull CPLogStreamStart(NSDictionary<NSString *, id> * _Nonnull options, NSString * _Nonnull token);
NSDictionary<NSString *, id> * _Nonnull CPLogStreamSnapshot(NSString * _Nonnull token, BOOL includeRecords);
NSDictionary<NSString *, id> * _Nonnull CPLogStreamStop(NSString * _Nonnull token, BOOL discard);

// Read-only executable metadata and current-process loaded image inventory.
NSDictionary<NSString *, id> * _Nonnull CPProcessDependencies(int pid);

NSDictionary<NSString *, id> * _Nonnull CPProcessExecutableMetadata(int pid);

// OS-permitted process resource and descriptor metadata; no foreign task attachment.
NSDictionary<NSString *, id> * _Nonnull CPProcessResources(int pid, BOOL details);

// Explicit local read-only runtime metadata; OS authorization is required.
NSDictionary<NSString *, id> * _Nonnull CPProcessRuntimeMetadata(int pid);

// Inspect only installed app signing metadata and non-invasive native probes.
NSDictionary<NSString *, id> * _Nonnull CPInstalledCapabilityReport(void);

#import <Foundation/Foundation.h>
#import <JavaScriptCore/JavaScriptCore.h>

// Check the bundled loader once using the device's JavaScriptCore parser.
// Only WebKit runs the loader, in its isolated client world.
NSString * _Nullable CPChatDependencyScript(void) {
    static NSString *source;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURL *path = [NSBundle.mainBundle URLForResource:@"ChatGPTModules" withExtension:@"js"];
        NSError *error = nil;
        NSString *script = path ? [NSString stringWithContentsOfURL:path
            encoding:NSUTF8StringEncoding error:&error] : nil;
        if (!script.length) {
            NSLog(@"[ContextPort] Cannot read ChatGPTModules.js: %@", error ?: @"missing resource");
            return;
        }
        JSGlobalContextRef context = JSGlobalContextCreate(NULL);
        JSStringRef code = JSStringCreateWithUTF8CString(script.UTF8String);
        JSValueRef exception = NULL;
        if (JSCheckScriptSyntax(context, code, NULL, 1, &exception)) {
            source = script;
        } else {
            JSStringRef text = exception ? JSValueToStringCopy(context, exception, NULL) : NULL;
            NSString *reason = text ? CFBridgingRelease(JSStringCopyCFString(NULL, text)) : @"invalid syntax";
            NSLog(@"[ContextPort] ChatGPTModules.js: %@", reason);
            if (text) JSStringRelease(text);
        }
        JSStringRelease(code);
        JSGlobalContextRelease(context);
    });
    return source;
}

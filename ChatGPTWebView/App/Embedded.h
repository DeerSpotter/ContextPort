#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
NSDictionary<NSString *, NSString *> *CPInvoke(NSString *source, NSString *mode, NSString *value, NSString *grants);
NS_ASSUME_NONNULL_END

// Returns a POSIX error code. Output is written only to the caller's descriptor.
int CPDeviceRead(NSString * _Nonnull path, BOOL listing, int output);
int CPScopedOpen(int root, NSString * _Nonnull path);

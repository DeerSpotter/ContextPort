#import "Embedded.h"

NSString *CPContextPortApplicationSupportPath(void) {
    return @"/var/mobile/Library/Application Support/ContextPort";
}

NSString *CPContextPortDocumentsPath(void) {
    return @"/var/mobile/Documents/ContextPort";
}

NSString *CPContextPortCachesPath(void) {
    return @"/var/mobile/Library/Caches/ContextPort";
}

NSString *CPContextPortTemporaryPath(void) {
    return @"/var/mobile/Library/Caches/ContextPort/Temporary";
}

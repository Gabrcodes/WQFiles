//
//  WQHotdog.m
//  WQ Files
//
//  hotd0g by Simon Münch (lostfnm), https://github.com/lostfnm/hotd0g,
//  GPL-3.0-or-later. See WQHotdog.h for what the bug is.
//
//  Ported from the public proof of concept, trimmed to the capability WQ
//  Files needs: turn a path into a consumed sandbox-extension handle, and
//  list a folder after granting it. The bookmark surgery (the hard,
//  byte-exact part) is kept faithfully.
//
//  Enhancements over the first port, adapted from iOSVNNews/M7C10
//  (WQHotd0gBridge.m, GPL-3.0-or-later) and rooootdev/blobswap:
//    - the PhotosFileProvider traversal also reaches /private/var/mobile and
//      /private/var/mobile/Library, so Library paths no longer depend on the
//      slow LocalStorage inode walk;
//    - a failed VoiceShortcuts connection is retried and reported with the
//      missing-entitlement hint (com.apple.developer.siri, XPC 4097);
//    - carrier discovery accepts the Mobile Documents bookmark itself, a
//      shared "File Provider Storage" folder, and the saved picker result;
//    - wq_hotdog_list_dir lets the container parents be listed directly,
//      which replaces the multi-hour inode scan on iOS 18.
//
//  worse_query stays the primary route where it works; hotd0g is used when
//  worse_query is unavailable (iOS < 26, no App Group, or iOS 27.3 beta 2+),
//  or first when the user selects Prefer hotd0g.
//

#import "WQHotdog.h"
#import "WQAccess.h"           // wq_log
#import "WQAccessSafety.h"     // WQSiriClientBundleID
#import "WQLocalization.h"
#import <objc/message.h>
#import <TargetConditionals.h>
#import <dlfcn.h>
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <sys/stat.h>
#import <libkern/OSByteOrder.h>
#import <unistd.h>

// Forward-declared only: we never build a FileProvider object, we read the
// wrapper the daemon returns by KVC, so the framework need not be linked.
@class FPSandboxingURLWrapper;

// The daemon's reply carries three arguments. A bare (id) reply block yields a
// misleading INTERRUPTED error, so the signature must match exactly.
@protocol WQHDVoiceShortcuts <NSObject>
- (void)getVoiceShortcutsWithCompletion:(void (^)(NSArray *shortcuts, NSError *error))completion;
- (void)resolveBookmarkData:(NSData *)data
                 completion:(void (^)(FPSandboxingURLWrapper *wrapper, NSData *bookmark, NSError *error))completion;
@end

// NSXPCConnection's initializer and accessors are marked unavailable on iOS,
// though the class and its machinery are present. Calling them through this
// locally-declared protocol (which carries no availability) compiles and runs,
// the way the original reaches them dynamically.
@protocol WQHDXPCConnection <NSObject>
- (instancetype)initWithMachServiceName:(NSString *)name options:(NSUInteger)options;
@property (readwrite, retain) NSXPCInterface *remoteObjectInterface;
- (void)setInterruptionHandler:(void (^)(void))handler;
- (void)setInvalidationHandler:(void (^)(void))handler;
- (id)remoteObjectProxyWithErrorHandler:(void (^)(NSError *error))handler;
- (void)resume;
- (void)invalidate;
@end

@protocol WQHDXPCInterface <NSObject>
+ (id)interfaceWithProtocol:(Protocol *)protocol;
- (void)setClasses:(NSSet<Class> *)classes forSelector:(SEL)sel argumentIndex:(NSUInteger)arg ofReply:(BOOL)ofReply;
- (NSSet<Class> *)classesForSelector:(SEL)sel argumentIndex:(NSUInteger)arg ofReply:(BOOL)ofReply;
@end

#pragma mark - state

static NSRecursiveLock *wq_hd_lock(void)
{
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSRecursiveLock new]; });
    return lock;
}

static NSString *gHDStatus = @"not probed yet";
static CFAbsoluteTime gHDLastConnectFailure;
static CFAbsoluteTime gHDLastCarrierAttempt;
static BOOL gHDConnected;
// Bumped by wq_hotdog_reset. A connection attempt publishes what it found
// only if this is unchanged since it began (review Dec 19), so a probe that
// was running when the route changed can't install a connection or a
// failure afterwards. Guarded by wq_hd_lock.
static uint64_t gHDConnectGeneration;
// Why the last attempt failed, for callers that waited for it.
static NSString *gHDLastConnectDetail;
// The service answered the connection test (resolving a bookmark to WQ Files'
// own temp folder) with EPERM. Seen on iOS 15.8.8 after many grants across
// launches: it then refuses everything until it is restarted (a device
// restart does that); a fresh WQ Files launch doesn't help.
static BOOL gHDServiceRefused;
// Why siriactionsd refuses WQ Files, when the signature is the reason (see
// wq_hd_identity_check); nil when it isn't, or not checked yet.
static NSString *gHDIdentityProblem;
static BOOL gHDCarrierSearched;
// The last full carrier search ran to the end and found none; cleared when
// a carrier is installed and on reset.
static BOOL gHDCarrierSearchFailed;
static NSData *gCarrierBM;
static NSString *gCarrierBlob;
static NSMutableDictionary<NSString *, NSNumber *> *gHDFailedPaths;

// A short negative cache: a folder that just failed is retried after a few
// seconds (a picker result, a cold daemon). It must not retry 200 containers
// per scan while the signature or carrier is broken.
static const NSTimeInterval kWQHDFailureRetry __attribute__((unused)) = 6.0;
static const NSTimeInterval kWQHDConnectRetry __attribute__((unused)) = 5.0;
// The automatic carrier search (bookmarks of several folders and one XPC
// call) finds nothing on a device without iCloud Drive, however often it is
// asked. The folder retry above made it run every few seconds of activity.
static const NSTimeInterval kWQHDCarrierSearchRetry __attribute__((unused)) = 300.0;

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
static void wq_hd_set_status(NSString *status)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    gHDStatus = [status copy] ?: @"unknown";
    [lock unlock];
}
#endif

NSString *wq_hotdog_status(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    NSString *status = [gHDStatus copy] ?: @"unknown";
    [lock unlock];
    return status;
}

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
static BOOL wq_hd_path_recently_failed(NSString *path)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    NSNumber *at = gHDFailedPaths[path];
    BOOL recent = at && CFAbsoluteTimeGetCurrent() - at.doubleValue < kWQHDFailureRetry;
    [lock unlock];
    return recent;
}

static void wq_hd_note_failure(NSString *path)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    if (!gHDFailedPaths) gHDFailedPaths = [NSMutableDictionary new];
    if (gHDFailedPaths.count > 2048) [gHDFailedPaths removeAllObjects];
    gHDFailedPaths[path] = @(CFAbsoluteTimeGetCurrent());
    [lock unlock];
}

#endif

static void wq_hd_clear_failures(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    [gHDFailedPaths removeAllObjects];
    gHDLastConnectFailure = 0;
    gHDLastCarrierAttempt = 0;
    [lock unlock];
}

#pragma mark - one connection attempt at a time

// Concurrent health checks, listings and grants each used to probe the
// service on their own: two successes left two live connections, and a late
// failure marked hotd0g disconnected after another caller had connected
// (review Dec 19). Now one attempt runs and the others wait for its result.
// The gate is held only to start and finish an attempt, never during the
// XPC wait itself, and never while wq_hd_lock is held.
static BOOL gHDConnecting;   // guarded by the gate

static NSCondition *wq_hd_connect_gate(void)
{
    static NSCondition *gate;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gate = [NSCondition new]; });
    return gate;
}

static __attribute__((unused)) uint64_t wq_hd_generation(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    uint64_t generation = gHDConnectGeneration;
    [lock unlock];
    return generation;
}

// `settled` says what is already known: 1 connected, 0 failed recently (no
// new attempt yet), -1 neither. It is asked again after waiting for the
// attempt in flight, so a waiter takes that attempt's result.
static __attribute__((unused)) BOOL wq_hd_connect_single(int (^settled)(void), BOOL (^attempt)(void))
{
    NSCondition *gate = wq_hd_connect_gate();
    [gate lock];
    while (gHDConnecting) [gate wait];
    int known = settled();
    if (known >= 0) {
        [gate unlock];
        return known == 1;
    }
    gHDConnecting = YES;
    [gate unlock];
    BOOL ok = NO;
    @try {
        ok = attempt();
    } @finally {
        [gate lock];
        gHDConnecting = NO;
        [gate broadcast];
        [gate unlock];
    }
    return ok;
}

// Takes the current connection out (called with wq_hd_lock held) and closes
// it (called without). Device code only; no-ops on the Mac.
static id wq_hd_take_connection(void);
static void wq_hd_close_connection(id connection);

#pragma mark - sandbox extension primitives (resolved like worse_query does)

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
static int64_t wq_hd_consume(const char *token)
{
    typedef int64_t (*consume_fn)(const char *);
    static consume_fn consume;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ consume = (consume_fn)dlsym(RTLD_DEFAULT, "sandbox_extension_consume"); });
    return consume ? consume(token) : -1;
}

static void wq_hd_release(int64_t handle)
{
    typedef int (*release_fn)(int64_t);
    static release_fn release;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ release = (release_fn)dlsym(RTLD_DEFAULT, "sandbox_extension_release"); });
    if (release && handle >= 0) release(handle);
}

// The extra extensions a reply carries were consumed and never released.
// The kernel limits how many extensions a process holds, and WQAccess keeps
// its own grants under that (192); these weren't counted, so with them on
// every reply (iOS 15.8.8) grants started failing after a few hundred
// folders. Keep the most recent ones and release the oldest.
static void wq_hd_hold_extra(int64_t handle, NSString *kind)
{
    if (handle < 0) return;
    static NSMutableArray<NSNumber *> *held;
    static NSUInteger seen;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ held = [NSMutableArray new]; lock = [NSLock new]; });
    [lock lock];
    if (seen++ == 0) wq_log(@"hotdog: replies carry an extra %@ extension; keeping at most 32 of them", kind);
    [held addObject:@(handle)];
    NSMutableArray<NSNumber *> *old = [NSMutableArray new];
    while (held.count > 32) { [old addObject:held.firstObject]; [held removeObjectAtIndex:0]; }
    [lock unlock];
    for (NSNumber *h in old) wq_hd_release(h.longLongValue);
}

static int64_t wq_hd_consume_scope(NSData *scope)
{
    if (!scope.length) return -1;
    NSMutableData *z = [scope mutableCopy];
    char nul = 0;
    [z appendBytes:&nul length:1];
    return wq_hd_consume((const char *)z.bytes);
}

#endif

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
// A path is usable after a token when it can be opened or listed. The daemon
// may answer with a parent (a "../" traversal), so compare by trying the
// request, not by trusting the reply's URL spelling.
static BOOL wq_hd_openable(NSString *path)
{
    const char *p = path.fileSystemRepresentation;
    if (!p) return NO;
    DIR *d = opendir(p);
    if (d) { closedir(d); return YES; }
    int fd = open(p, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd >= 0) { close(fd); return YES; }
    return NO;
}
#endif

#pragma mark - routes

static NSString *const kContainersRoot = @"/private/var/mobile/Containers";
static NSString *const kMediaRoot = @"/private/var/mobile/Media";
static NSString *const kLibraryRoot = @"/private/var/mobile/Library";
static NSString *const kMobileRoot = @"/private/var/mobile";
static NSString *const kPhotosProvider = @"com.apple.mobileslideshow.PhotosFileProvider";
static NSString *const kLocalStorageProvider = @"com.apple.FileProvider.LocalStorage";

static NSString *wq_hd_norm(NSString *path)
{
    // Standardize first, then add /private. On some releases
    // -stringByStandardizingPath returns the /var/... spelling; prefixing first
    // would then leave "/private/var/..." as "/var/..." (or vice versa), and
    // every supported-path test would fail silently. WQAccess's wq_norm uses
    // the same order for the same reason.
    NSString *p = (path ?: @"").stringByStandardizingPath;
    if ([p hasPrefix:@"/var/"]) p = [@"/private" stringByAppendingString:p];
    return p;
}

static BOOL wq_hd_under(NSString *path, NSString *root)
{
    return [path isEqualToString:root] || [path hasPrefix:[root stringByAppendingString:@"/"]];
}

BOOL wq_hotdog_supports(NSString *path)
{
    NSString *canonical = wq_hd_norm(path);
    BOOL supported = [canonical isEqualToString:kMobileRoot] ||
                     wq_hd_under(canonical, kContainersRoot) ||
                     wq_hd_under(canonical, kMediaRoot) ||
                     wq_hd_under(canonical, kLibraryRoot);
    // A path under mobile that normalization turned into an unsupported
    // spelling is exactly the bug that made hotd0g skip silently on iOS 18.
    if (!supported && ([canonical hasPrefix:@"/private/var/mobile"] || [canonical hasPrefix:@"/var/mobile"]))
        wq_log(@"hotdog: %@ (canonical %@) is outside the reachable roots", path, canonical);
    return supported;
}

// PhotosFileProvider's own tree sits four levels under Containers. Climbing
// out with "../" reaches Containers (4), the mobile home (5), Media (5, then
// into Media) and Library (5, then into Library).
static __attribute__((unused)) NSString *wq_hd_photos_item(NSString *canonical)
{
    if ([canonical isEqualToString:kMobileRoot]) return @"../../../../..";
    if ([canonical isEqualToString:kMediaRoot]) return @"../../../../../Media";
    if ([canonical hasPrefix:[kMediaRoot stringByAppendingString:@"/"]])
        return [@"../../../../../Media" stringByAppendingString:[canonical substringFromIndex:kMediaRoot.length]];
    if ([canonical isEqualToString:kLibraryRoot]) return @"../../../../../Library";
    if ([canonical hasPrefix:[kLibraryRoot stringByAppendingString:@"/"]])
        return [@"../../../../../Library" stringByAppendingString:[canonical substringFromIndex:kLibraryRoot.length]];
    if ([canonical isEqualToString:kContainersRoot]) return @"../../../..";
    if ([canonical hasPrefix:[kContainersRoot stringByAppendingString:@"/"]])
        return [@"../../../../" stringByAppendingString:[canonical substringFromIndex:kContainersRoot.length + 1]];
    return nil;
}

// Directory children as full paths. Kept separate so the host fixtures can
// check that a listing is never returned as bare names (the bug that made
// every app-container grant fail with "no token" on iOS 18.5).
// The entries of an open folder, without "." and "..". Names are converted
// as wq_list_each does; one that can't be (not valid UTF-8) is counted in
// *skipped, not dropped without a word (review Dec 19). A readdir error is
// reported in *readError instead of looking like the end of the folder.
static __attribute__((unused)) NSArray<NSString *> *wq_hd_read_names(DIR *dir, NSUInteger *skipped, int *readError)
{
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    *skipped = 0;
    *readError = 0;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) { *readError = errno; break; }
        if ((entry->d_namlen == 1 && entry->d_name[0] == '.') ||
            (entry->d_namlen == 2 && entry->d_name[0] == '.' && entry->d_name[1] == '.')) continue;
        NSString *name = [fm stringWithFileSystemRepresentation:entry->d_name length:entry->d_namlen];
        if (name.length) [names addObject:name];
        else (*skipped)++;
    }
    return names;
}

static __attribute__((unused)) NSArray<NSString *> *wq_hd_child_paths(NSString *dir, NSArray<NSString *> *names)
{
    NSMutableArray<NSString *> *children = [NSMutableArray arrayWithCapacity:names.count];
    for (NSString *name in names) {
        if (!name.length) continue;
        [children addObject:[dir stringByAppendingPathComponent:name]];
    }
    [children sortUsingSelector:@selector(compare:)];
    return children;
}

#pragma mark - bookmark blob surgery

// A bookmark (NSURL bookmark data) is a header, a body of length-typed records,
// and a table of contents mapping keys to record offsets. We read one key's
// record (the FileProvider identifier, key 0x2070) and rebuild the blob with
// that one record replaced, preserving every other record and the TOC chain.

static uint32_t wq_bm_read32(NSData *d, NSUInteger off, BOOL *ok)
{
    if (off + 4 > d.length) { *ok = NO; return 0; }
    uint32_t v = 0;
    [d getBytes:&v range:NSMakeRange(off, 4)];
    return OSSwapLittleToHostInt32(v);
}

// Record offset for a TOC key, or UINT32_MAX. Walks the whole TOC chain.
static uint32_t wq_bm_key_offset(NSData *bm, NSUInteger hdr, uint32_t key)
{
    BOOL ok = YES;
    uint32_t tocOff = wq_bm_read32(bm, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t next = wq_bm_read32(bm, t + 12, &ok);
        uint32_t count = wq_bm_read32(bm, t + 16, &ok);
        if (!ok || count > 256) break;
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = wq_bm_read32(bm, e, &ok);
            uint32_t o = wq_bm_read32(bm, e + 4, &ok);
            if (!ok) break;
            if (k == key) return o;
        }
        tocOff = next;
    }
    return UINT32_MAX;
}

// Appends one record, 4-byte aligned, and returns its new offset (from hdr).
static uint32_t wq_bm_append(NSMutableData *body, uint32_t type, const void *data, uint32_t len)
{
    while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
    uint32_t off = (uint32_t)body.length;
    uint32_t l = OSSwapHostToLittleInt32(len), t = OSSwapHostToLittleInt32(type);
    [body appendBytes:&l length:4];
    [body appendBytes:&t length:4];
    if (len) [body appendBytes:data length:len];
    while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
    return off;
}

// Re-emits the record at oldOff into body, following array records (0x0601)
// which hold child offsets, and substituting the one leaf we are replacing.
static uint32_t wq_bm_emit(NSData *src, NSUInteger hdr, uint32_t oldOff,
                           NSMutableData *body, NSMutableDictionary *memo,
                           uint32_t leafOldOff, NSData *leaf, uint32_t leafType, BOOL *bad)
{
    if (*bad) return 0;
    if (oldOff == leafOldOff && leaf)
        return wq_bm_append(body, leafType, leaf.bytes, (uint32_t)leaf.length);
    NSNumber *seen = memo[@(oldOff)];
    // An array that names itself or one it sits in (a damaged saved
    // bookmark) would recurse until the stack ran out, on every grant.
    if ((id)seen == (id)kCFNull) { *bad = YES; return 0; }
    if (seen) return seen.unsignedIntValue;

    BOOL ok = YES;
    NSUInteger base = hdr + oldOff;
    uint32_t len = wq_bm_read32(src, base, &ok);
    uint32_t type = wq_bm_read32(src, base + 4, &ok);
    if (!ok || base + 8 + len > src.length) { *bad = YES; return 0; }

    uint32_t newOff;
    if (type == 0x0601) {
        memo[@(oldOff)] = (id)kCFNull;   // being emitted
        NSMutableArray *children = [NSMutableArray array];
        for (uint32_t i = 0; i + 4 <= len; i += 4) {
            uint32_t c = wq_bm_read32(src, base + 8 + i, &ok);
            if (!ok) { *bad = YES; return 0; }
            [children addObject:@(wq_bm_emit(src, hdr, c, body, memo, leafOldOff, leaf, leafType, bad))];
            if (*bad) return 0;
        }
        NSMutableData *offs = [NSMutableData data];
        for (NSNumber *n in children) {
            uint32_t v = OSSwapHostToLittleInt32(n.unsignedIntValue);
            [offs appendBytes:&v length:4];
        }
        newOff = wq_bm_append(body, 0x0601, offs.bytes, (uint32_t)offs.length);
    } else {
        newOff = wq_bm_append(body, type, (const uint8_t *)src.bytes + base + 8, len);
    }
    memo[@(oldOff)] = @(newOff);
    return newOff;
}

// Raw bytes of the record a TOC key points at. Nil when the key is absent.
static NSData *wq_bm_record(NSData *bm, uint32_t key)
{
    BOOL ok = YES;
    uint32_t hdr = wq_bm_read32(bm, 12, &ok);
    if (!ok) return nil;
    uint32_t off = wq_bm_key_offset(bm, hdr, key);
    if (off == UINT32_MAX) return nil;
    NSUInteger base = hdr + off;
    uint32_t len = wq_bm_read32(bm, base, &ok);
    if (!ok || base + 8 + len > bm.length) return nil;
    return [bm subdataWithRange:NSMakeRange(base + 8, len)];
}

// Full rebuild replacing ONE TOC key's record wholesale (new bytes and type).
static __attribute__((unused)) NSData *wq_bm_rebuild(NSData *src, uint32_t key, NSData *newRec, uint32_t newType)
{
    BOOL ok = YES;
    uint32_t hdr = wq_bm_read32(src, 12, &ok);
    if (!ok || hdr < 16 || hdr > src.length) return nil;
    uint32_t targetOff = wq_bm_key_offset(src, hdr, key);
    if (targetOff == UINT32_MAX) return nil;   // we only replace an existing key

    NSMutableArray *tocIDs = [NSMutableArray array], *tocEntries = [NSMutableArray array];
    uint32_t tocOff = wq_bm_read32(src, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t tid = wq_bm_read32(src, t + 8, &ok), next = wq_bm_read32(src, t + 12, &ok);
        uint32_t count = wq_bm_read32(src, t + 16, &ok);
        if (!ok || count > 256) return nil;
        NSMutableArray *ents = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = wq_bm_read32(src, e, &ok), o = wq_bm_read32(src, e + 4, &ok);
            if (!ok) return nil;
            [ents addObject:@[@(k), @(o)]];
        }
        [tocIDs addObject:@(tid)];
        [tocEntries addObject:ents];
        tocOff = next;
    }
    if (!tocIDs.count) return nil;

    NSMutableData *body = [NSMutableData data];
    uint32_t zero = 0;
    [body appendBytes:&zero length:4];       // offset 0 reserved for the first-TOC pointer
    NSMutableDictionary *memo = [NSMutableDictionary dictionary];
    BOOL bad = NO;
    NSMutableArray *newEntries = [NSMutableArray array];
    for (NSArray *ents in tocEntries) {
        NSMutableArray *ne = [NSMutableArray array];
        for (NSArray *kv in ents) {
            uint32_t o = [kv[1] unsignedIntValue];
            uint32_t n = wq_bm_emit(src, hdr, o, body, memo, targetOff, newRec, newType, &bad);
            if (bad) return nil;
            [ne addObject:@[kv[0], @(n)]];
        }
        [newEntries addObject:ne];
    }

    NSMutableArray *tocOffsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < newEntries.count; i++) {
        while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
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

// The same bookmark without its sandbox extensions (keys 0xf080 read-write,
// 0xf081 read-only). On iOS 16, siriactionsd consumes the extension in every
// bookmark it resolves and never releases it: after about 240 the kernel logs
// "exhausted sandbox memory capacity; may be leaking extensions" and the
// daemon refuses everything until it restarts. Our carrier (WQ Files' own
// Documents) and the probe (our tmp) carry one; the daemon needs neither to
// resolve a FileProvider item or to answer. Unchanged when there is none.
static __attribute__((unused)) NSData *wq_bm_without_extensions(NSData *src)
{
    BOOL ok = YES;
    uint32_t hdr = wq_bm_read32(src, 12, &ok);
    if (!ok || hdr < 16 || hdr > src.length) return src;
    if (wq_bm_key_offset(src, hdr, 0xf080) == UINT32_MAX && wq_bm_key_offset(src, hdr, 0xf081) == UINT32_MAX) return src;
    NSMutableArray *tocIDs = [NSMutableArray array], *tocEntries = [NSMutableArray array];
    uint32_t tocOff = wq_bm_read32(src, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t tid = wq_bm_read32(src, t + 8, &ok), next = wq_bm_read32(src, t + 12, &ok);
        uint32_t count = wq_bm_read32(src, t + 16, &ok);
        if (!ok || count > 256) return src;
        NSMutableArray *ents = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = wq_bm_read32(src, e, &ok), o = wq_bm_read32(src, e + 4, &ok);
            if (!ok) return src;
            if (k == 0xf080 || k == 0xf081) continue;
            [ents addObject:@[@(k), @(o)]];
        }
        [tocIDs addObject:@(tid)];
        [tocEntries addObject:ents];
        tocOff = next;
    }
    if (!tocIDs.count) return src;
    NSMutableData *body = [NSMutableData data];
    uint32_t zero = 0;
    [body appendBytes:&zero length:4];
    NSMutableDictionary *memo = [NSMutableDictionary dictionary];
    BOOL bad = NO;
    NSMutableArray *newEntries = [NSMutableArray array];
    for (NSArray *ents in tocEntries) {
        NSMutableArray *ne = [NSMutableArray array];
        for (NSArray *kv in ents) {
            uint32_t n = wq_bm_emit(src, hdr, [kv[1] unsignedIntValue], body, memo, UINT32_MAX, nil, 0, &bad);
            if (bad) return src;
            [ne addObject:@[kv[0], @(n)]];
        }
        [newEntries addObject:ne];
    }
    NSMutableArray *tocOffsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < newEntries.count; i++) {
        while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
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

// What the daemon is sent: folder requests without extensions
// (WQHotdogKeepExtensions=1 keeps them, for tests); iOS 16.4.1, 17.3.1 and
// 18.5 leak every one they get. The startup probe (a bookmark of our tmp)
// keeps its own on every version: on 17.3.1 siriactionsd reads through it
// and refuses without ("deny(1) file-read-data .../tmp", EPERM), and an
// EPERM here must only ever mean a stuck service. One per launch.
static __attribute__((unused)) NSData *wq_hd_outgoing_bookmark(NSData *bm, BOOL probe)
{
    static BOOL keep;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keep = [NSUserDefaults.standardUserDefaults boolForKey:@"WQHotdogKeepExtensions"];
    });
    if (keep || probe) return bm;
    NSData *stripped = wq_bm_without_extensions(bm);
    static dispatch_once_t logged;
    if (stripped.length != bm.length)
        dispatch_once(&logged, ^{ wq_log(@"hotdog: sending bookmarks without their sandbox extension (%lu -> %lu bytes), so siriactionsd has none to leak", (unsigned long)bm.length, (unsigned long)stripped.length); });
    return stripped;
}

#pragma mark - the carrier bookmark

// A real FileProvider bookmark supplies the opaque prefix the daemon expects.
// The vulnerable resolve path does not recheck it against the replacement
// provider/domain/item, so a bookmark from LocalStorage ("On My iPhone") is
// just as usable as one from CloudDocs.
static NSString *const kWQHotdogCarrierPref = @"WQHotdogCarrierBookmark.v1";

// The blob is base64 and may itself contain "/", so split at the provider
// ("/com.") instead of taking the second "/"-separated component.
static BOOL wq_hd_parse_fp_blob(NSString *fpid, NSString **outBlob)
{
    if (![fpid isKindOfClass:NSString.class] || ![fpid hasPrefix:@"fp:/"]) return NO;
    NSRange provider = [fpid rangeOfString:@"/com." options:0 range:NSMakeRange(4, fpid.length - 4)];
    if (provider.location != NSNotFound && provider.location > 4) {
        NSString *blob = [fpid substringWithRange:NSMakeRange(4, provider.location - 4)];
        if (blob.length) { if (outBlob) *outBlob = blob; return YES; }
    }
    NSArray<NSString *> *parts = [fpid componentsSeparatedByString:@"/"];
    if (parts.count >= 4 && [parts[1] length]) {
        if (outBlob) *outBlob = parts[1];
        return YES;
    }
    return NO;
}

// Validate and split a bookmark's FileProvider identifier (key 0x2070).
static BOOL wq_hd_carrier_from_bookmark(NSData *b, NSData **outBM, NSString **outBlob)
{
    if (!b.length) return NO;
    NSData *rec = wq_bm_record(b, 0x2070);
    NSString *fpid = rec ? [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding] : nil;
    NSString *blob = nil;
    if (!wq_hd_parse_fp_blob(fpid, &blob)) return NO;
    if (outBM) *outBM = b;
    if (outBlob) *outBlob = blob;
    return YES;
}

static BOOL wq_hd_bookmark_for(NSString *path, NSData **outBM, NSError **outError)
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
// `label` names the source in the Log without exposing the blob itself.
static BOOL wq_hd_carrier_from_url(NSURL *url, NSString *label, NSData **outBM, NSString **outBlob)
{
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *b = nil;
    NSError *e = nil;
    BOOL made = wq_hd_bookmark_for(url.path, &b, &e);
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!made) {
        wq_log(@"hotdog: carrier %@: bookmark failed (%@ %ld)", label, e.domain, (long)e.code);
        return NO;
    }
    if (!wq_hd_carrier_from_bookmark(b, outBM, outBlob)) {
        wq_log(@"hotdog: carrier %@: bookmark has no FileProvider identifier", label);
        return NO;
    }
    wq_log(@"hotdog: carrier from %@", label);
    return YES;
}

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
static BOOL wq_hd_resolve_bookmark(NSData *bm, NSString **outURL, NSData **outScope,
                                   NSTimeInterval timeout, NSString **outError);

// Try one candidate path as a carrier.
static BOOL wq_hd_carrier_from(NSString *path, NSData **outBM, NSString **outBlob)
{
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) {
        wq_log(@"hotdog: carrier %@: not present (errno %d)", path.lastPathComponent, errno);
        return NO;
    }
    return wq_hd_carrier_from_url([NSURL fileURLWithPath:path], path.lastPathComponent, outBM, outBlob);
}

// Scan a folder for any real FileProvider bookmark (the folder itself or one
// of up to 16 children, depth-first). Used for "Mobile Documents" providers
// and for a shared "File Provider Storage" folder.
static BOOL wq_hd_scan_carrier_dir(NSString *dir, NSUInteger depth, NSData **outBM, NSString **outBlob)
{
    NSData *b = nil;
    if (wq_hd_bookmark_for(dir, &b, NULL) && wq_hd_carrier_from_bookmark(b, outBM, outBlob)) return YES;
    if (depth == 0) return NO;
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL];
    if (!entries) return NO;
    NSUInteger checked = 0;
    for (NSString *entry in [entries sortedArrayUsingSelector:@selector(compare:)]) {
        if ([entry hasPrefix:@"."]) continue;
        NSString *child = [dir stringByAppendingPathComponent:entry];
        if (wq_hd_bookmark_for(child, &b, NULL) && wq_hd_carrier_from_bookmark(b, outBM, outBlob)) return YES;
        if (depth > 1 && wq_hd_scan_carrier_dir(child, depth - 1, outBM, outBlob)) return YES;
        if (++checked >= 16) break;
    }
    return NO;
}

static NSArray<NSString *> *wq_hd_mobile_document_candidates(void)
{
    NSMutableArray *out = [NSMutableArray array];
    NSString *docs = [kLibraryRoot stringByAppendingPathComponent:@"Mobile Documents"];
    [out addObject:docs];
    [out addObject:[docs stringByAppendingPathComponent:@"com~apple~CloudDocs"]];
    NSArray *children = [NSFileManager.defaultManager contentsOfDirectoryAtPath:docs error:NULL];
    for (NSString *child in [children sortedArrayUsingSelector:@selector(compare:)]) {
        if ([child hasPrefix:@"."] || [child isEqualToString:@"com~apple~CloudDocs"]) continue;
        [out addObject:[docs stringByAppendingPathComponent:child]];
    }
    return out;
}

// A shared "File Provider Storage" folder is the on-disk half of an "On My
// iPhone" provider. The AppGroup parent is normally denied; when a grant from
// worse_query is around (iOS 26/27), this can still find a carrier without the
// picker. It is only a convenience: the picker below is the reliable route.
static BOOL wq_hd_file_provider_storage_carrier(NSData **outBM, NSString **outBlob)
{
    NSString *root = @"/private/var/mobile/Containers/Shared/AppGroup";
    NSArray<NSString *> *children = [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:NULL];
    for (NSString *child in children) {
        NSString *storage = [[root stringByAppendingPathComponent:child]
                             stringByAppendingPathComponent:@"File Provider Storage"];
        struct stat st;
        if (lstat(storage.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) continue;
        if (wq_hd_scan_carrier_dir(storage, 2, outBM, outBlob)) {
            wq_log(@"hotdog: carrier from File Provider Storage (%@)", child);
            return YES;
        }
    }
    return NO;
}

// The first automatic lookup. With iCloud Drive on, its Mobile Documents
// bookmark is itself a FileProvider bookmark; otherwise resolving it gives
// temporary access so CloudDocs and the other provider folders can be
// bookmarked. Every step is logged, so one device run shows what exists.
static BOOL wq_hd_find_automatic_carrier(NSData **outBM, NSString **outBlob)
{
    // WQ Files' own Documents folder is shared in Files (On My iPhone →
    // WQ Files: UIFileSharingEnabled), so it may belong to the LocalStorage
    // domain and its bookmark carry a FileProvider identifier. Needs no
    // access to anything else; logged either way.
    NSString *ownDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (ownDocs.length && wq_hd_carrier_from(ownDocs, outBM, outBlob)) {
        wq_log(@"hotdog: carrier is WQ Files' own Documents folder");
        return YES;
    }

    NSString *docs = [kLibraryRoot stringByAppendingPathComponent:@"Mobile Documents"];
    NSData *docsBM = nil;
    NSError *docsError = nil;
    if (wq_hd_bookmark_for(docs, &docsBM, &docsError) && docsBM.length) {
        if (wq_hd_carrier_from_bookmark(docsBM, outBM, outBlob)) {
            wq_log(@"hotdog: carrier is the Mobile Documents bookmark");
            return YES;
        }
        // Access to the folder first, or a denied parent looks like a missing
        // CloudDocs directory when its bookmark is made below.
        NSData *scope = nil;
        NSString *error = nil;
        if (wq_hd_resolve_bookmark(docsBM, NULL, &scope, 4.0, &error) && scope.length) {
            // Held like the other extra extensions, so the oldest are
            // released: consumed and dropped, each search leaked one.
            wq_hd_hold_extra(wq_hd_consume_scope(scope), @"Mobile Documents bootstrap");
            wq_log(@"hotdog: Mobile Documents bootstrap granted");
        } else {
            wq_log(@"hotdog: Mobile Documents bootstrap failed (%@)", error ?: @"no token");
        }
    } else {
        wq_log(@"hotdog: Mobile Documents bookmark failed (%@ %ld)", docsError.domain, (long)docsError.code);
    }

    for (NSString *candidate in wq_hd_mobile_document_candidates()) {
        if (wq_hd_carrier_from(candidate, outBM, outBlob)) return YES;
    }
    if (wq_hd_scan_carrier_dir(docs, 2, outBM, outBlob)) {
        wq_log(@"hotdog: carrier from a Mobile Documents child");
        return YES;
    }
    if (wq_hd_file_provider_storage_carrier(outBM, outBlob)) return YES;
    return NO;
}

#endif

static void wq_hd_install_carrier(NSData *bm, NSString *blob)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    gCarrierBM = bm;
    gCarrierBlob = blob;
    gHDCarrierSearched = YES;
    gHDCarrierSearchFailed = NO;
    [NSUserDefaults.standardUserDefaults setObject:bm forKey:kWQHotdogCarrierPref];
    [lock unlock];
    wq_hd_clear_failures();
}

// Prefer the explicitly chosen/persisted carrier. Only when none exists, try
// the automatic sources above. Unlike dispatch_once, this cache can be
// replaced after a successful picker result even when the first lookup failed.
#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
static BOOL wq_hd_carrier_search(NSData **outBM, NSString **outBlob);

// One search at a time, and whoever arrives during it waits for its result.
// Before, a second caller saw "searched a moment ago" and was told there is
// no carrier while the first was still finding one: at first launch that
// left the app lists empty.
static BOOL wq_hd_carrier(NSData **outBM, NSString **outBlob)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    BOOL cached = gCarrierBM.length && gCarrierBlob.length;
    if (cached) {
        if (outBM) *outBM = gCarrierBM;
        if (outBlob) *outBlob = gCarrierBlob;
    }
    [lock unlock];
    if (cached) return YES;
    static NSRecursiveLock *searching;   // recursive: a search that asks again gets "searched a moment ago"
    static dispatch_once_t once;
    dispatch_once(&once, ^{ searching = [NSRecursiveLock new]; });
    [searching lock];
    BOOL ok = wq_hd_carrier_search(outBM, outBlob);
    [searching unlock];
    return ok;
}

static BOOL wq_hd_carrier_search(NSData **outBM, NSString **outBlob)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    if (gCarrierBM.length && gCarrierBlob.length) {
        if (outBM) *outBM = gCarrierBM;
        if (outBlob) *outBlob = gCarrierBlob;
        [lock unlock];
        return YES;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gHDCarrierSearched && now - gHDLastCarrierAttempt < kWQHDCarrierSearchRetry) {
        [lock unlock];
        return NO;
    }
    gHDCarrierSearched = YES;
    gHDLastCarrierAttempt = now;
    [lock unlock];

    NSData *bm = nil;
    NSString *blob = nil;
    NSData *saved = [NSUserDefaults.standardUserDefaults dataForKey:kWQHotdogCarrierPref];
    if (wq_hd_carrier_from_bookmark(saved, &bm, &blob)) {
        wq_hd_install_carrier(bm, blob);
        wq_log(@"hotdog: using saved FileProvider carrier");
    } else {
        if (saved) [NSUserDefaults.standardUserDefaults removeObjectForKey:kWQHotdogCarrierPref];
        if (wq_hd_find_automatic_carrier(&bm, &blob)) {
            wq_hd_install_carrier(bm, blob);
        }
    }
    BOOL ok = bm.length && blob.length;
    [lock lock];
    gHDCarrierSearchFailed = !ok;
    [lock unlock];
    if (!ok) {
        NSString *reason = WQLocalized(@"no FileProvider carrier; choose a folder under On My iPhone in hotd0g Local Setup");
        wq_log(@"hotdog: %@", reason);
        wq_hd_set_status(reason);
    } else {
        if (outBM) *outBM = bm;
        if (outBlob) *outBlob = blob;
    }
    return ok;
}

#endif

BOOL wq_hotdog_set_carrier_url(NSURL *url)
{
    if (!url.isFileURL) return NO;
    NSData *bm = nil;
    NSString *blob = nil;
    if (!wq_hd_carrier_from_url(url, url.lastPathComponent ?: @"picked item", &bm, &blob)) return NO;
    wq_hd_install_carrier(bm, blob);
    wq_log(@"hotdog: local carrier saved (%lu bookmark bytes)", (unsigned long)bm.length);
    return YES;
}

static BOOL wq_hd_carrier_validated(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    BOOL ready = gCarrierBM.length && gCarrierBlob.length;
    [lock unlock];
    if (ready) return YES;
    NSData *saved = [NSUserDefaults.standardUserDefaults dataForKey:kWQHotdogCarrierPref];
    if (wq_hd_carrier_from_bookmark(saved, NULL, NULL)) return YES;
    // WQ Files' own Documents folder (shared in Files under On My iPhone).
    NSString *ownDocs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSData *ownBM = nil;
    if (ownDocs.length && wq_hd_bookmark_for(ownDocs, &ownBM, NULL) && wq_hd_carrier_from_bookmark(ownBM, NULL, NULL)) return YES;
    // A cheap look at the automatic sources: bookmark creation only, no XPC.
    // With iCloud Drive on, the Mobile Documents bookmark itself, or the
    // CloudDocs folder inside it, carries a FileProvider identifier even when
    // listing the folder is denied.
    NSString *docs = [kLibraryRoot stringByAppendingPathComponent:@"Mobile Documents"];
    NSData *docsBM = nil;
    if (wq_hd_bookmark_for(docs, &docsBM, NULL) && wq_hd_carrier_from_bookmark(docsBM, NULL, NULL)) return YES;
    NSData *cloudBM = nil;
    if (wq_hd_bookmark_for([docs stringByAppendingPathComponent:@"com~apple~CloudDocs"], &cloudBM, NULL) &&
        wq_hd_carrier_from_bookmark(cloudBM, NULL, NULL)) return YES;
    return NO;
}

WQHotdogCarrierState wq_hotdog_carrier_state(void)
{
    if (wq_hd_carrier_validated()) return WQHotdogCarrierReady;
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    BOOL searchFailed = gHDCarrierSearchFailed;
    [lock unlock];
    NSString *docs = [kLibraryRoot stringByAppendingPathComponent:@"Mobile Documents"];
    BOOL entries = !searchFailed && [[NSFileManager.defaultManager contentsOfDirectoryAtPath:docs error:NULL] count] > 0;
    return WQHotdogCarrierStateFrom(NO, searchFailed, entries);
}

BOOL wq_hotdog_has_carrier(void)
{
    return wq_hotdog_carrier_state() == WQHotdogCarrierReady;
}

void wq_hotdog_reset(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    gHDConnected = NO;
    gHDServiceRefused = NO;
    gHDIdentityProblem = nil;
    gHDLastConnectFailure = 0;
    gHDLastCarrierAttempt = 0;
    gCarrierBM = nil;
    gCarrierBlob = nil;
    gHDCarrierSearched = NO;
    gHDCarrierSearchFailed = NO;
    [gHDFailedPaths removeAllObjects];
    gHDStatus = @"reset; not probed yet";
    // A probe running now must not publish into the reset state, and the
    // live connection is closed rather than left to linger.
    gHDConnectGeneration++;
    gHDLastConnectDetail = nil;
    id old = wq_hd_take_connection();
    [lock unlock];
    wq_hd_close_connection(old);
}

#pragma mark - connection

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR

typedef struct __SecTask *WQHDTaskRef;
extern WQHDTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(WQHDTaskRef task, CFStringRef entitlement, CFErrorRef *error);

static BOOL wq_hd_bool_entitlement(CFStringRef key)
{
    WQHDTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) return NO;
    CFTypeRef value = SecTaskCopyValueForEntitlement(task, key, NULL);
    CFRelease(task);
    if (!value) return NO;
    BOOL on = (CFGetTypeID(value) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)value);
    CFRelease(value);
    return on;
}

BOOL wq_hotdog_entitled(void)
{
    return wq_hd_bool_entitlement(CFSTR("com.apple.developer.siri")) ||
           wq_hd_bool_entitlement(CFSTR("get-task-allow"));
}

extern CFStringRef SecTaskCopySigningIdentifier(WQHDTaskRef task, CFErrorRef *error);

// Whether LaunchServices has a record of WQ Files under this bundle ID, as
// siriactionsd asks it (+[LSBundleRecord bundleRecordWithBundleIdentifier:
// allowPlaceholder:error:]): 1 yes, 0 no, -1 couldn't ask. WQ Files' sandbox
// refuses lookups by ID, even its own (-10814, -54 on iPadOS 27.0.1), so it
// asks for the current process's record and compares the ID.
static int wq_hd_ls_record_exists(NSString *bundleID)
{
    Class bundleRecord = NSClassFromString(@"LSBundleRecord");
    SEL current = NSSelectorFromString(@"bundleRecordForCurrentProcess");
    if ([bundleRecord respondsToSelector:current]) {
        id record = ((id (*)(id, SEL))objc_msgSend)(bundleRecord, current);
        if (!record) return 0;
        SEL identifier = NSSelectorFromString(@"bundleIdentifier");
        if (![record respondsToSelector:identifier]) return -1;
        NSString *recorded = ((id (*)(id, SEL))objc_msgSend)(record, identifier);
        return [recorded isKindOfClass:NSString.class] && [recorded isEqualToString:bundleID] ? 1 : 0;
    }
    // iOS 15/16 may not have it: the older proxy answers for its own app.
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    SEL forIdentifier = NSSelectorFromString(@"applicationProxyForIdentifier:");
    SEL installed = NSSelectorFromString(@"isInstalled");
    if ([proxyClass respondsToSelector:forIdentifier]) {
        id proxy = ((id (*)(id, SEL, NSString *))objc_msgSend)(proxyClass, forIdentifier, bundleID);
        if (![proxy respondsToSelector:installed]) return -1;
        return ((BOOL (*)(id, SEL))objc_msgSend)(proxy, installed) ? 1 : 0;
    }
    return -1;
}

// siriactionsd only lets a third-party app connect when LaunchServices has a
// record under the bundle ID in its signature (WQSiriClientBundleID); a
// private com.apple.shortcuts.* entitlement is the only other way in, and
// com.apple.developer.siri isn't one. So a signer that writes another ID (or
// a wildcard) into application-identifier than the one the app is installed
// under, or an app iOS hasn't registered yet, gets the connection cut off:
// XPC interrupted, then 4097. Logs what the service sees and returns the
// reason for the user, or nil when the signature fits.
static NSString *wq_hd_identity_check(void)
{
    NSString *appID = nil, *signing = nil;
    WQHDTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (task) {
        CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("application-identifier"), NULL);
        if (value && CFGetTypeID(value) == CFStringGetTypeID()) appID = CFBridgingRelease(value);
        else if (value) CFRelease(value);
        CFStringRef identifier = SecTaskCopySigningIdentifier(task, NULL);
        if (identifier) signing = CFBridgingRelease(identifier);
        CFRelease(task);
    }
    NSString *seen = WQSiriClientBundleID(appID, signing);
    NSString *installed = NSBundle.mainBundle.bundleIdentifier ?: @"";
    // Only WQ Files' own record can be asked for; another ID is a mismatch
    // whatever LaunchServices says about it.
    int record = seen.length && [seen isEqualToString:installed] ? wq_hd_ls_record_exists(seen) : -1;
    wq_log(@"hotdog: the Siri Shortcuts service identifies WQ Files as \"%@\" (from %@), installed as \"%@\"; LaunchServices record: %@",
           seen ?: @"(nothing)",
           appID.length ? [NSString stringWithFormat:@"application-identifier %@", appID]
                        : signing.length ? @"the signing identifier" : @"neither application-identifier nor signing identifier",
           installed, record == 1 ? @"yes" : record == 0 ? @"no" : @"unknown");
    if (!seen.length)
        return WQLocalized(@"The Siri Shortcuts service, which hotd0g goes through, only answers apps it can identify, and WQ Files' signature has neither an application-identifier nor a signing identifier. Sign WQ Files again with another tool.");
    if (installed.length && ![seen isEqualToString:installed] && WQSiriIDLooksLikeSignulous(seen))
        return WQLocalizedFormat(@"The Siri Shortcuts service, which hotd0g goes through, only answers installed apps. Signulous signed WQ Files as \"%@\" but installed it as \"%@\". Sign it again in Signulous with Match provisioning identifier turned on (iOS installs it as a new app, so export your backups first).", seen, installed);
    if (installed.length && ![seen isEqualToString:installed])
        return WQLocalizedFormat(@"The Siri Shortcuts service, which hotd0g goes through, only answers installed apps. It identifies WQ Files by its signature as \"%@\", but WQ Files is installed as \"%@\". Sign WQ Files again so that the application-identifier matches the bundle ID (some signers change one but not the other).", seen, installed);
    // iOS 16 and 17 need the entitlement (iPadOS 17.7.11 cut off an install
    // without one and answered the .tipa); iOS 27.0.1 falls back to the
    // signing identifier; 18 and 26 are untested, and TrollStore Lite runs
    // there too. This only runs once the service has cut WQ Files off, and
    // then an install without the entitlement is best fixed with the .tipa
    // on any version (TrollStore keeps the IPA's entitlements, and the
    // release IPA has none: entitlements.plist stays portable).
    if (!appID.length)
        return WQLocalized(@"The Siri Shortcuts service, which hotd0g goes through, cut WQ Files off, and this install's signature has no application-identifier, which the service needs at least on iOS 16 and 17 (TrollStore keeps the IPA's own entitlements, and WQFiles.ipa has none). Install WQFiles-trollstore.tipa from the release with TrollStore; your data stays.");
    if (record == 0)
        return WQLocalizedFormat(@"The Siri Shortcuts service, which hotd0g goes through, only answers apps iOS has registered, and iOS has no record of WQ Files (%@) yet. Restart the device; on a jailbroken device, uicache registers it too.", seen);
    return nil;
}

static void wq_hd_load_frameworks(void)
{
    // So the daemon's real VCVoiceShortcutManagerXPCInterface protocol is
    // defined in this process and the wire signature can't be ours to get
    // wrong. Failures are harmless: the local declaration above is the fallback.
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

static int wq_hd_mach_lookup_status(void)
{
    typedef int (*sandbox_check_fn)(pid_t, const char *, int, ...);
    static sandbox_check_fn check;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ check = (sandbox_check_fn)dlsym(RTLD_DEFAULT, "sandbox_check"); });
    if (!check) return -1;
    // SANDBOX_FILTER_GLOBAL_NAME = 2, with no extra flags (Darwin rejects EINVAL otherwise).
    return check(getpid(), "mach-lookup", 2, "com.apple.siri.VoiceShortcuts.xpc");
}

static id<WQHDVoiceShortcuts> gProxy;
static id gConnection;

static id wq_hd_take_connection(void)
{
    id old = gConnection;
    gConnection = nil;
    gProxy = nil;
    return old;
}

static void wq_hd_close_connection(id connection)
{
    if (connection) [(id<WQHDXPCConnection>)connection invalidate];
}

static BOOL wq_hd_resolve_bookmark(NSData *bm, NSString **outURL, NSData **outScope,
                                   NSTimeInterval timeout, NSString **outError);

// One probe connection, using the daemon's real protocol when available and
// a local declaration otherwise. Returns the live connection and proxy only
// after the daemon actually replied: a proxy object is never nil, so a bare
// "remoteObjectProxy" is not evidence that the service is reachable.
static BOOL wq_hd_probe_connection(BOOL useLocalProtocol, NSData *selfBM,
                                   id *outConn, id<WQHDVoiceShortcuts> *outProxy,
                                   NSString **outError, NSInteger *outCode)
{
    Class connClass = NSClassFromString(@"NSXPCConnection");
    Class ifaceClass = NSClassFromString(@"NSXPCInterface");
    if (!connClass || !ifaceClass) {
        if (outError) *outError = @"NSXPCConnection unavailable";
        return NO;
    }
    id<WQHDXPCConnection> conn = [(id<WQHDXPCConnection>)[connClass alloc]
        initWithMachServiceName:@"com.apple.siri.VoiceShortcuts.xpc" options:0];
    if (!conn) {
        if (outError) *outError = @"could not open com.apple.siri.VoiceShortcuts.xpc";
        return NO;
    }
    Protocol *real = useLocalProtocol ? nil : NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface");
    id<WQHDXPCInterface> iface = [(id<WQHDXPCInterface>)ifaceClass
        interfaceWithProtocol:real ?: @protocol(WQHDVoiceShortcuts)];
    if (!real) {
        Class wrapper = NSClassFromString(@"FPSandboxingURLWrapper");
        SEL resolve = @selector(resolveBookmarkData:completion:);
        if (wrapper) {
            NSSet *existing = [iface classesForSelector:resolve argumentIndex:0 ofReply:YES];
            NSMutableSet *allowed = existing ? [existing mutableCopy] : [NSMutableSet set];
            [allowed addObject:wrapper];
            [iface setClasses:allowed forSelector:resolve argumentIndex:0 ofReply:YES];
        }
    }
    conn.remoteObjectInterface = (NSXPCInterface *)iface;
    // Compared by address only: a weak reference is already nil when a
    // connection that lost the race to become the current one is released,
    // and "nil" was then taken to mean the current one.
    const void *identity = (__bridge const void *)(id)conn;
    [conn setInterruptionHandler:^{
        wq_log(@"hotdog: VoiceShortcuts XPC interrupted");
    }];
    [conn setInvalidationHandler:^{
        NSRecursiveLock *lock = wq_hd_lock();
        [lock lock];
        if ((__bridge const void *)gConnection == identity) {
            gProxy = nil;
            gConnection = nil;
            gHDConnected = NO;
        }
        [lock unlock];
        wq_log(@"hotdog: VoiceShortcuts XPC invalidated");
    }];
    [conn resume];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL replied = NO;
    __block NSError *xpcError = nil;
    id<WQHDVoiceShortcuts> proxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *error) {
        if (!xpcError) xpcError = error;
        dispatch_semaphore_signal(sem);
    }];
    @try {
        [proxy resolveBookmarkData:wq_hd_outgoing_bookmark(selfBM, YES) completion:^(FPSandboxingURLWrapper *__unused wrapper, NSData *__unused reply, NSError *error) {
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
// broken signature does not make every grant wait five seconds.
static BOOL wq_hd_connect_attempt(NSString **outError);

static BOOL wq_hd_connect(NSString **outError)
{
    __block NSString *error = nil;
    BOOL ok = wq_hd_connect_single(^int {
        NSRecursiveLock *lock = wq_hd_lock();
        [lock lock];
        int known = -1;
        if (gHDConnected && gConnection && gProxy) {
            known = 1;
        } else if (gHDLastConnectFailure && CFAbsoluteTimeGetCurrent() - gHDLastConnectFailure < kWQHDConnectRetry) {
            known = 0;
            error = gHDLastConnectDetail;
        }
        [lock unlock];
        return known;
    }, ^BOOL {
        return wq_hd_connect_attempt(&error);
    });
    if (!ok && outError) *outError = error ?: @"VoiceShortcuts XPC unavailable";
    return ok;
}

// One attempt; only wq_hd_connect runs it, and never two at once.
static BOOL wq_hd_connect_attempt(NSString **outError)
{
    NSRecursiveLock *lock = wq_hd_lock();
    uint64_t generation = wq_hd_generation();
    wq_hd_load_frameworks();
    NSString *tmp = NSTemporaryDirectory() ?: NSHomeDirectory();
    NSData *selfBM = nil;
    if (!wq_hd_bookmark_for(tmp, &selfBM, NULL) || !selfBM.length) {
        wq_hd_set_status(@"connection failed: could not bookmark the app's own folder");
        if (outError) *outError = @"self bookmark failed";
        return NO;
    }
    int mach = wq_hd_mach_lookup_status();
    if (mach > 0) wq_log(@"hotdog: sandbox_check(mach-lookup com.apple.siri.VoiceShortcuts.xpc) = denied (%d)", mach);

    id conn = nil;
    id<WQHDVoiceShortcuts> proxy = nil;
    NSString *error = nil;
    NSInteger code = 0;
    BOOL ok = wq_hd_probe_connection(NO, selfBM, &conn, &proxy, &error, &code);
    // A service that didn't answer within the wait won't in the next two
    // either: one wait instead of three for everyone queued behind this.
    if (!ok && code != -1001) {
        // A cold siriactionsd can interrupt the first connection (4097).
        usleep(code == 4097 ? 150000 : 300000);
        ok = wq_hd_probe_connection(NO, selfBM, &conn, &proxy, &error, &code);
        // The real protocol can be missing or have a different reply shape on
        // an older release; the local declaration is the documented fallback.
        if (!ok) ok = wq_hd_probe_connection(YES, selfBM, &conn, &proxy, &error, &code);
    }

    if (!ok) {
        BOOL hasSiri = wq_hd_bool_entitlement(CFSTR("com.apple.developer.siri"));
        BOOL hasDev = wq_hd_bool_entitlement(CFSTR("get-task-allow"));
        BOOL hasProto = NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface") != nil;
        // 4097: the connection was cut off. siriactionsd does that to an app
        // whose signature names no app iOS knows (wq_hd_identity_check;
        // reproduced on iPadOS 27.0.1 with a mismatched application-identifier),
        // and a stuck service does it too. Siri and get-task-allow play no part.
        NSString *identity = code == 4097 ? wq_hd_identity_check() : nil;
        NSString *hint = identity ? @"; the Siri Shortcuts service doesn't recognize this app's signature (see the line above)"
            : code == 4097 ? @"; the Siri Shortcuts service isn't answering (the signature names an installed app, so a restart is the next step)" : @"";
        NSString *detail = [NSString stringWithFormat:@"%@ [siri=%d dev=%d proto=%d sb=%d%@]",
                            error ?: @"VoiceShortcuts XPC failed", hasSiri ? 1 : 0, hasDev ? 1 : 0,
                            hasProto ? 1 : 0, mach, hint];
        wq_log(@"hotdog: VoiceShortcuts XPC %@", detail);
        // EPERM on WQ Files' own folder (seen on iOS 15.8.8 after many grants)
        // or 4097, the connection cut off (iOS 16.5): either way the service
        // isn't working, and restarting the device restarts it.
        BOOL refused = ([error hasPrefix:@"NSPOSIXErrorDomain"] && code == EPERM) ||
                       ([error hasPrefix:@"NSCocoaErrorDomain"] && code == 4097);
        if (refused && !identity) wq_log(@"hotdog: the Siri Shortcuts service isn't working; restarting the device (or, jailbroken, killing siriactionsd) restarts it");
        wq_hd_set_status([@"connection failed: " stringByAppendingString:detail]);
        if (outError) *outError = detail;
        [lock lock];
        if (gHDConnectGeneration == generation) {
            gHDLastConnectFailure = CFAbsoluteTimeGetCurrent();
            gHDLastConnectDetail = detail;
            gHDConnected = NO;
            gHDServiceRefused = refused;
            gHDIdentityProblem = identity;
        }
        [lock unlock];
        return NO;
    }

    [lock lock];
    BOOL current = gHDConnectGeneration == generation;
    id replaced = nil;
    if (current) {
        if (gConnection != conn) replaced = gConnection;
        gConnection = conn;
        gProxy = proxy;
        gHDServiceRefused = NO;
        gHDIdentityProblem = nil;
        gHDConnected = YES;
        gHDLastConnectFailure = 0;
        gHDLastConnectDetail = nil;
    }
    [lock unlock];
    if (!current) {
        // hotd0g was reset while this probe ran (the Access Route changed):
        // its connection belongs to the old state.
        wq_hd_close_connection(conn);
        wq_log(@"hotdog: reset during the connection attempt; its connection was closed");
        if (outError) *outError = @"hotd0g was reset during the connection attempt";
        return NO;
    }
    // A connection left from before (gHDConnected was already NO) is closed
    // instead of staying open beside the new one.
    wq_hd_close_connection(replaced);
    wq_log(@"hotdog: connected to VoiceShortcuts");
    // Once, for comparison with Logs where the service cuts WQ Files off.
    static dispatch_once_t identityLogged;
    dispatch_once(&identityLogged, ^{ (void)wq_hd_identity_check(); });
    return YES;
}

// One synchronous resolveBookmarkData: round trip. Returns the scope token
// (the sandbox extension) and the path the daemon resolved to, or nil.
static BOOL wq_hd_resolve_bookmark(NSData *bm, NSString **outPath, NSData **outScope,
                                   NSTimeInterval timeout, NSString **outError)
{
    if (outPath) *outPath = nil;
    if (outScope) *outScope = nil;
    if (!bm.length) {
        if (outError) *outError = @"empty bookmark";
        return NO;
    }
    if (!wq_hd_connect(outError)) return NO;
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    id<WQHDXPCConnection> connection = gConnection;
    [lock unlock];
    if (!connection) {
        if (outError) *outError = @"no VoiceShortcuts proxy";
        return NO;
    }
    __block NSData *scope = nil;
    __block NSString *path = nil;
    __block NSData *promiseScope = nil;
    __block NSData *originalScope = nil;
    __block NSError *resolveError = nil;
    __block NSString *kvcError = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    // A proxy of its own: NSXPC calls either the reply or the proxy's error
    // handler. The shared proxy's handler belonged to the connection probe,
    // so a service that died during this call was only noticed by timeout.
    __block NSError *connectionError = nil;
    id<WQHDVoiceShortcuts> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        connectionError = error;
        dispatch_semaphore_signal(sem);
    }];
    @try {
        [proxy resolveBookmarkData:wq_hd_outgoing_bookmark(bm, NO) completion:^(FPSandboxingURLWrapper *wrapper, NSData *__unused reply, NSError *error) {
            id w = (id)wrapper;
            if (w) {
                // Types are checked: the reply comes from another process.
                // The token and the path first, each optional key on its own:
                // iOS 15's wrapper has no promiseScope or original document,
                // and reading them in one statement threw away the token too
                // (every folder refused on iPadOS 15.8.8).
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
        // The service is gone or not answering. Without this, every folder
        // waited out the full timeout for each of its three attempts while
        // the route still counted as working. Drop the connection and let
        // the connect retry delay make the following grants fail at once.
        NSString *reason = timedOut ? [NSString stringWithFormat:@"no reply within %.0f s", timeout]
            : [NSString stringWithFormat:@"%@ %ld", connectionError.domain, (long)connectionError.code];
        wq_log(@"hotdog: resolveBookmarkData failed (%@); dropping the connection", reason);
        [lock lock];
        // Only the connection in use says something about the route. One
        // that a reset or a newer connection has replaced fails here because
        // it was closed: stamping that as a fresh failure made the new
        // connection count as lost, and every grant fail for the retry delay.
        BOOL current = (id)gConnection == (id)connection;
        if (current) {
            gProxy = nil;
            gConnection = nil;
            gHDConnected = NO;
            gHDLastConnectFailure = CFAbsoluteTimeGetCurrent();
            gHDLastConnectDetail = [@"connection lost: " stringByAppendingString:reason];
            // 4097: the connection was cut off, i.e. the service isn't running.
            // A timeout alone doesn't say that; the next connection test decides.
            if ([connectionError.domain isEqualToString:NSCocoaErrorDomain] && connectionError.code == 4097)
                gHDServiceRefused = YES;
        }
        [lock unlock];
        [connection invalidate];
        if (current) wq_hd_set_status([@"connection lost: " stringByAppendingString:reason]);
        if (outError) *outError = timedOut ? @"resolveBookmarkData got no reply" : reason;
        return NO;
    }
    // The wrapper can carry two more extensions (a promised file, the original
    // document); consume them so the grant is complete.
    if (promiseScope.length) wq_hd_hold_extra(wq_hd_consume_scope(promiseScope), @"promised file");
    if (originalScope.length) wq_hd_hold_extra(wq_hd_consume_scope(originalScope), @"original document");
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
// *outError (optional) receives why the resolve failed.
static int64_t wq_hd_resolve_item_ex(NSString *provider, NSString *domain, NSString *item,
                                     NSString **outPath, NSString **outError)
{
    if (outPath) *outPath = nil;
    if (outError) *outError = nil;
    NSData *carrier = nil;
    NSString *blob = nil;
    if (!wq_hd_carrier(&carrier, &blob)) {
        if (outError) *outError = @"no carrier";
        return -4;
    }
    NSString *fpid = [NSString stringWithFormat:@"fp:/%@/%@/%@/%@", blob, provider, domain ?: @"", item];
    NSData *forged = wq_bm_rebuild(carrier, 0x2070, [fpid dataUsingEncoding:NSUTF8StringEncoding], 0x0101);
    if (!forged) {
        if (outError) *outError = @"bookmark rebuild failed";
        return -4;
    }
    NSString *resolved = nil;
    NSData *scope = nil;
    if (!wq_hd_resolve_bookmark(forged, &resolved, &scope, 8.0, outError)) return -4;
    int64_t handle = wq_hd_consume_scope(scope);
    if (handle < 0) {
        if (outError && !*outError) *outError = @"the scope token could not be consumed";
        return -5;
    }
    if (outPath) *outPath = resolved;
    return handle;
}

static int64_t wq_hd_resolve_item(NSString *provider, NSString *domain, NSString *item, NSString **outPath)
{
    return wq_hd_resolve_item_ex(provider, domain, item, outPath, NULL);
}

static NSMutableDictionary<NSString *, NSNumber *> *gHDKnownInodes;

// LocalStorage resolves fid=<inode>. The inode comes from lstat when the
// path's metadata is readable; otherwise walk down from the data-volume home,
// granting each directory so the next component can be listed.
static unsigned long long wq_hd_inode(NSString *path)
{
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) == 0 && st.st_ino) return st.st_ino;

    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    if (!gHDKnownInodes) gHDKnownInodes = [NSMutableDictionary new];
    NSNumber *known = gHDKnownInodes[path];
    [lock unlock];
    if (known.unsignedLongLongValue) return known.unsignedLongLongValue;

    unsigned long long curIno = 0;
    NSString *curPath = nil;
    // The boot-root search below probes up to 512 inode ids, each an XPC round
    // trip. If the Shortcuts daemon answers slowly, that can run for minutes
    // and the UI appears hung. Stop after a wall-clock budget: a slow daemon
    // then fails fast and the caller falls back (worse_query, or the picker).
    CFAbsoluteTime inodeDeadline = CFAbsoluteTimeGetCurrent() + 8.0;
    for (NSString *boot in @[@"/private/var/mobile", @"/private/var"]) {
        if (!wq_hd_under(path, boot)) continue;
        NSNumber *rootKnown = nil;
        [lock lock];
        rootKnown = gHDKnownInodes[boot];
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
            gHDKnownInodes[boot] = @(bootStat.st_ino);
            [lock unlock];
            break;
        }
        for (unsigned long long i = 1; i <= 512; i++) {
            if (CFAbsoluteTimeGetCurrent() > inodeDeadline) {
                wq_log(@"hotdog: inode search for %@ gave up after the time budget (daemon too slow)", boot);
                break;
            }
            NSString *resolved = nil;
            int64_t handle = wq_hd_resolve_item(kLocalStorageProvider, @"",
                                                [NSString stringWithFormat:@"fid=%llu", i], &resolved);
            if (handle < 0) continue;
            BOOL match = [wq_hd_norm(resolved ?: @"") isEqualToString:boot];
            wq_hd_release(handle);
            if (match) {
                curIno = i;
                curPath = boot;
                [lock lock];
                gHDKnownInodes[boot] = @(i);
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
        NSNumber *step = gHDKnownInodes[nextPath];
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
            gHDKnownInodes[curPath] = @(curIno);
            [lock unlock];
            continue;
        }
        NSString *ignored = nil;
        int64_t parent = wq_hd_resolve_item(kLocalStorageProvider, @"",
                                            [NSString stringWithFormat:@"fid=%llu", curIno], &ignored);
        if (parent < 0) return 0;
        DIR *d = opendir(curPath.fileSystemRepresentation);
        if (!d) { wq_hd_release(parent); return 0; }
        unsigned long long next = 0;
        struct dirent *e;
        while ((e = readdir(d))) {
            if (!strcmp(e->d_name, want.fileSystemRepresentation)) { next = e->d_ino; break; }
        }
        closedir(d);
        wq_hd_release(parent);
        if (!next) return 0;
        curIno = next;
        curPath = nextPath;
        [lock lock];
        gHDKnownInodes[curPath] = @(curIno);
        [lock unlock];
    }
    return curIno;
}

static int64_t wq_hd_try_photos(NSString *canonical, NSString **outError)
{
    NSString *item = wq_hd_photos_item(canonical);
    if (!item) {
        if (outError) *outError = @"not a Pictures/Containers path";
        return -1;
    }
    int64_t handle = wq_hd_resolve_item(kPhotosProvider, @"", item, NULL);
    if (handle < 0) {
        if (outError) *outError = @"PhotosFileProvider refused";
        return handle;
    }
    if (!wq_hd_openable(canonical)) {
        if (outError) *outError = @"token didn't open the path";
        wq_hd_release(handle);
        return -5;
    }
    return handle;
}

static int64_t wq_hd_try_fid(NSString *canonical, NSString **outError)
{
    if (!wq_hotdog_supports(canonical)) {
        if (outError) *outError = @"unsupported path";
        return -1;
    }
    unsigned long long ino = wq_hd_inode(canonical);
    if (!ino) {
        if (outError) *outError = @"inode unknown";
        return -3;
    }
    int64_t handle = wq_hd_resolve_item(kLocalStorageProvider, @"",
                                        [NSString stringWithFormat:@"fid=%llu", ino], NULL);
    if (handle < 0) {
        if (outError) *outError = [NSString stringWithFormat:@"LocalStorage fid=%llu refused", ino];
        return handle;
    }
    if (!wq_hd_openable(canonical)) {
        if (outError) *outError = [NSString stringWithFormat:@"fid=%llu token didn't open the path", ino];
        wq_hd_release(handle);
        // The remembered number may belong to a folder that was since
        // removed and made again: forget it, so the next try looks it up
        // instead of failing the same way until the app is restarted.
        NSRecursiveLock *lock = wq_hd_lock();
        [lock lock];
        [gHDKnownInodes removeObjectForKey:canonical];
        [lock unlock];
        return -5;
    }
    return handle;
}

// The daemon can resolve a plain bookmark of a path it can reach even when we
// cannot make a FileProvider identifier for it. On iOS 15-17 this needs no
// carrier at all; from iOS 18 it is refused for the container paths.
static int64_t wq_hd_try_plain(NSString *canonical, NSString **outError)
{
    NSData *bm = nil;
    NSError *e = nil;
    if (!wq_hd_bookmark_for(canonical, &bm, &e) || !bm.length) {
        if (outError) *outError = [NSString stringWithFormat:@"bookmark failed (%@ %ld)", e.domain, (long)e.code];
        return -4;
    }
    NSData *scope = nil;
    NSString *path = nil;
    if (!wq_hd_resolve_bookmark(bm, &path, &scope, 8.0, outError)) return -4;
    int64_t handle = wq_hd_consume_scope(scope);
    if (handle < 0) {
        if (outError) *outError = @"token could not be consumed";
        return -5;
    }
    if (!wq_hd_openable(canonical)) {
        if (outError) *outError = @"plain bookmark token didn't open the path";
        wq_hd_release(handle);
        return -5;
    }
    return handle;
}

NSString *wq_hotdog_identity_problem(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    NSString *problem = gHDIdentityProblem;
    [lock unlock];
    return problem;
}

BOOL wq_hotdog_service_refused(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    BOOL refused = gHDServiceRefused;
    [lock unlock];
    return refused;
}

WQHotdogServiceState wq_hotdog_probe_service(NSTimeInterval *seconds, NSString **detail)
{
    if (seconds) *seconds = 0;
    if (detail) *detail = nil;
    wq_hd_load_frameworks();
    NSData *selfBM = nil;
    if (!wq_hd_bookmark_for(NSTemporaryDirectory() ?: NSHomeDirectory(), &selfBM, NULL) || !selfBM.length) {
        if (detail) *detail = @"could not bookmark the app's own folder";
        return WQHotdogServiceUnknown;
    }
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    id connection = nil;
    NSString *error = nil;
    NSInteger code = 0;
    // A connection of its own, closed again: the one grants use is untouched.
    BOOL ok = wq_hd_probe_connection(NO, selfBM, &connection, NULL, &error, &code);
    // Not after a timeout: a second three-second wait says nothing new.
    if (!ok && code != -1001) ok = wq_hd_probe_connection(YES, selfBM, &connection, NULL, &error, &code);
    if (seconds) *seconds = CFAbsoluteTimeGetCurrent() - start;
    if (ok) {
        [(id<WQHDXPCConnection>)connection invalidate];
        return WQHotdogServiceAnswering;
    }
    if (detail) *detail = error;
    if (code == -1001) return WQHotdogServiceNotAnswering;
    if ([error hasPrefix:@"NSCocoaErrorDomain"] && (code == 4097 || code == 4099)) return WQHotdogServiceNotRunning;
    if ([error hasPrefix:@"NSPOSIXErrorDomain"] && code == EPERM) return WQHotdogServiceRefusing;
    return WQHotdogServiceUnknown;
}

BOOL wq_hotdog_plain_bookmark_available(void)
{
    return WQHotdogPlainBookmarkAvailableForVersion(NSProcessInfo.processInfo.operatingSystemVersion.majorVersion);
}

BOOL wq_hotdog_available(void)
{
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    BOOL connected = gHDConnected;
    [lock unlock];
    if (connected) return YES;
    NSString *error = nil;
    BOOL ok = wq_hd_connect(&error);
    return ok;
}

int64_t wq_hotdog_token(NSString *path)
{
    NSString *canonical = wq_hd_norm(path);
    if (!wq_hotdog_supports(canonical)) return -1;
    if (wq_hd_path_recently_failed(canonical)) return -4;

    int64_t handle = -1;
    NSString *photosError = nil, *fidError = nil, *plainError = nil;
    if (!wq_hd_connect(NULL)) {
        wq_hd_note_failure(canonical);
        return -2;
    }
    // The forged routes (Photos "../", LocalStorage fid=) need a carrier. The
    // plain bookmark doesn't: on iOS 15/16/17 the daemon resolves it with no
    // carrier at all, so it is always tried. Without a carrier, skip the
    // forged routes instead of failing each one per folder (a device log on
    // iOS 27.0.1 showed 1,154 such failures with Prefer hotd0g).
    BOOL carrier = wq_hd_carrier(NULL, NULL);
    if (carrier) {
        handle = wq_hd_try_photos(canonical, &photosError);
        if (handle < 0) handle = wq_hd_try_fid(canonical, &fidError);
    } else {
        photosError = fidError = @"no carrier";
    }
    if (handle < 0) handle = wq_hd_try_plain(canonical, &plainError);
    // iOS 27.2 refuses the grant for some folders in Library (Caches,
    // Preferences) while the grant for Library itself still covers them: on
    // 27.2.1 both list, and their files open for writing except a few iOS
    // blocks one by one (com.apple.springboard.plist). The caller checks the
    // handle really opens the target (wq_grant_opens), so a Library grant that
    // doesn't reach it is released again.
    if (handle < 0 && carrier && wq_hd_under(canonical, kLibraryRoot) && ![canonical isEqualToString:kLibraryRoot]) {
        NSString *libraryError = nil;
        handle = wq_hd_try_photos(kLibraryRoot, &libraryError);
        if (handle < 0) handle = wq_hd_try_fid(kLibraryRoot, &libraryError);
        static dispatch_once_t announced;
        if (handle >= 0) dispatch_once(&announced, ^{
            wq_log(@"hotdog: %@ refused its own grant; using the grant for Library instead", canonical);
        });
    }

    if (handle >= 0) {
        wq_hd_set_status([NSString stringWithFormat:@"active (%@)", canonical.lastPathComponent ?: canonical]);
        // A resolved-path mismatch is not fatal (the token can cover the
        // parent); the openable check above is what decides.
        // One line per folder buried the rest of the Log (1,430 of 1,462
        // lines on an iPad listing): log the first grant, then a count.
        static NSUInteger granted;
        NSRecursiveLock *lock = wq_hd_lock();
        [lock lock];
        NSUInteger count = ++granted;
        [lock unlock];
        NSString *route = carrier ? @"" : @" (plain bookmark, no carrier)";
        if (count == 1) wq_log(@"hotdog: granted %@%@", canonical, route);
        else if (count % 500 == 0) wq_log(@"hotdog: %lu folders granted (latest %@%@)", (unsigned long)count, canonical, route);
        return handle;
    }
    wq_hd_note_failure(canonical);
    NSString *detail = [NSString stringWithFormat:@"grant failed for %@ (photos=%@, fid=%@, plain=%@)",
                        canonical, photosError ?: @"skip", fidError ?: @"skip", plainError ?: @"skip"];
    if (!carrier) {
        // The same failure for every folder: log the first and then a count.
        static NSUInteger failedWithoutCarrier;
        NSRecursiveLock *lock = wq_hd_lock();
        [lock lock];
        NSUInteger count = ++failedWithoutCarrier;
        [lock unlock];
        wq_hd_set_status(WQLocalized(@"no FileProvider carrier, and the plain bookmark route is refused on this iOS version; choose a folder under On My iPhone in hotd0g Local Setup"));
        if (count == 1) wq_log(@"hotdog: %@", detail);
        else if (count % 500 == 0) wq_log(@"hotdog: %lu grants failed without a carrier (latest %@)", (unsigned long)count, canonical);
        return -4;
    }
    wq_hd_set_status(detail);
    wq_log(@"hotdog: %@", detail);
    return handle < 0 ? handle : -4;
}

NSArray<NSString *> *wq_hotdog_list_dir(NSString *path)
{
    NSString *canonical = wq_hd_norm(path);
    if (!wq_hotdog_supports(canonical)) return nil;
    int64_t handle = -1;
    DIR *dir = opendir(canonical.fileSystemRepresentation);
    if (!dir) {
        handle = wq_hotdog_token(canonical);
        if (handle < 0) return nil;
        dir = opendir(canonical.fileSystemRepresentation);
        if (!dir) { wq_hd_release(handle); return nil; }
    }
    NSUInteger skipped = 0;
    int readError = 0;
    NSArray<NSString *> *names = wq_hd_read_names(dir, &skipped, &readError);
    closedir(dir);
    if (handle >= 0) wq_hd_release(handle);
    if (skipped) wq_log(@"hotdog: %lu name(s) in %@ aren't valid UTF-8 and are not listed", (unsigned long)skipped, canonical);
    if (readError) {
        // A partial listing would look complete: report it as failed.
        wq_log(@"hotdog: listing %@ stopped: %s", canonical, strerror(readError));
        return nil;
    }
    return wq_hd_child_paths(canonical, names);
}

#pragma mark - lab access (WQLab)

int64_t wq_hotdog_lab_resolve_item(NSString *provider, NSString *domain, NSString *item,
                                   NSString **outPath, NSString **outError)
{
    return wq_hd_resolve_item_ex(provider, domain, item, outPath, outError);
}

unsigned long long wq_hotdog_lab_inode(NSString *path)
{
    return wq_hd_inode(wq_hd_norm(path));
}

BOOL wq_hotdog_lab_openable(NSString *path)
{
    return wq_hd_openable(path);
}

void wq_hotdog_lab_release(int64_t handle)
{
    wq_hd_release(handle);
}

BOOL wq_hotdog_lab_carrier(NSString **outBlob)
{
    return wq_hd_carrier(NULL, outBlob);
}

NSString *wq_hotdog_lab_carrier_identifier(void)
{
    NSData *bm = nil;
    NSString *blob = nil;
    if (!wq_hd_carrier(&bm, &blob)) return nil;
    NSData *rec = wq_bm_record(bm, 0x2070);
    return rec ? [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding] : nil;
}

BOOL wq_hotdog_lab_connect(NSString **outError)
{
    NSString *error = nil;
    BOOL ok = wq_hd_connect(&error);
    if (outError) *outError = ok ? nil : error;
    return ok;
}

int64_t wq_hotdog_lab_plain(NSString *path, NSString **outError)
{
    return wq_hd_try_plain(wq_hd_norm(path), outError);
}

// One probe of the daemon's full XPC interface. The selectors dmaynor's
// research listed are not declared in any header the app can see, so they go
// through objc_msgSend; the reply-block arity is not in the protocol
// metadata either, so each arity is tried until one gets a clean reply.
static NSString *wq_hd_lab_describe_slot(id slot)
{
    if (!slot || slot == [NSNull null]) return @"nil";
    if ([slot isKindOfClass:NSString.class]) {
        NSString *text = [slot description];
        return text.length > 160 ? [text substringToIndex:160] : text;
    }
    if ([slot isKindOfClass:NSNumber.class]) return [slot description];
    if ([slot isKindOfClass:NSError.class]) {
        NSError *error = slot;
        NSString *why = error.localizedDescription ?: @"";
        if (why.length > 160) why = [why substringToIndex:160];
        return [NSString stringWithFormat:@"NSError %@ %ld: %@",
                error.domain ?: @"?", (long)error.code, why];
    }
    if ([slot isKindOfClass:NSData.class]) {
        NSData *data = slot;
        return [NSString stringWithFormat:@"NSData %lu bytes", (unsigned long)data.length];
    }
    if ([slot isKindOfClass:NSURL.class]) return [slot description];
    if ([slot isKindOfClass:NSArray.class] || [slot isKindOfClass:NSDictionary.class]
        || [slot isKindOfClass:NSSet.class]) {
        NSString *text = [slot description];
        return text.length > 240 ? [text substringToIndex:240] : text;
    }
    // FPSandboxingURLWrapper and friends: read by KVC, the way the resolve
    // reply is read everywhere else in this file.
    @try {
        id url = [slot valueForKey:@"url"];
        id scope = [slot valueForKey:@"scope"];
        if ([url isKindOfClass:NSURL.class] || [scope isKindOfClass:NSData.class]) {
            return [NSString stringWithFormat:@"%@ url=%@ scope=%lu bytes",
                    [slot class], url ?: @"?",
                    (unsigned long)([scope isKindOfClass:NSData.class] ? [(NSData *)scope length] : 0)];
        }
    } @catch (NSException *__unused ex) {}
    NSString *text = [slot description] ?: @"";
    if (text.length > 160) text = [text substringToIndex:160];
    return [NSString stringWithFormat:@"%@ %@", [slot class], text];
}

NSString *wq_hotdog_lab_xpc_call(NSString *selectorName, NSArray *args,
                                 NSInteger *outArity, NSString **outError)
{
    if (outArity) *outArity = 0;
    if (outError) *outError = nil;
    SEL selector = selectorName.length ? NSSelectorFromString(selectorName) : NULL;
    if (!selector) {
        if (outError) *outError = @"empty selector";
        return nil;
    }
    if (!wq_hd_connect(outError)) return nil;
    NSRecursiveLock *lock = wq_hd_lock();
    [lock lock];
    id connection = gConnection;
    [lock unlock];
    if (!connection) {
        if (outError) *outError = @"no VoiceShortcuts proxy";
        return nil;
    }
    __block NSError *proxyError = nil;
    __block dispatch_semaphore_t currentSem = nil;
    id proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        if (!proxyError) proxyError = error;
        dispatch_semaphore_t sem = currentSem;
        if (sem) dispatch_semaphore_signal(sem);
    }];
    if (![proxy respondsToSelector:selector]) {
        if (outError) *outError = @"the proxy does not respond to this selector";
        return nil;
    }
    // "a:b:c:" splits into four parts; the last segment takes the block, so
    // the real-argument count is parts minus two.
    NSUInteger parts = [selectorName componentsSeparatedByString:@":"].count;
    NSUInteger argCount = parts >= 2 ? parts - 2 : 0;
    if (argCount > 3) argCount = 3;
    NSUInteger argc = args.count ?: 0;
    if (argc > argCount) argc = argCount;

    typedef void (*msgSend0)(id, SEL, id);
    typedef void (*msgSend1)(id, SEL, id, id);
    typedef void (*msgSend2)(id, SEL, id, id, id);
    typedef void (*msgSend3)(id, SEL, id, id, id, id);
    msgSend0 send0 = (msgSend0)dlsym(RTLD_DEFAULT, "objc_msgSend");
    msgSend1 send1 = (msgSend1)dlsym(RTLD_DEFAULT, "objc_msgSend");
    msgSend2 send2 = (msgSend2)dlsym(RTLD_DEFAULT, "objc_msgSend");
    msgSend3 send3 = (msgSend3)dlsym(RTLD_DEFAULT, "objc_msgSend");

    // 2 first: the Siri services reply (result, error) most often.
    const int arities[] = {2, 3, 1};
    for (unsigned attempt = 0; attempt < 3; attempt++) {
        int arity = arities[attempt];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block id s0 = nil, s1 = nil, s2 = nil;
        id block1 = ^(id r0) {
            s0 = r0; s1 = nil; s2 = nil;
            dispatch_semaphore_signal(sem);
        };
        id block2 = ^(id r0, id r1) {
            s0 = r0; s1 = r1; s2 = nil;
            dispatch_semaphore_signal(sem);
        };
        id block3 = ^(id r0, id r1, id r2) {
            s0 = r0; s1 = r1; s2 = r2;
            dispatch_semaphore_signal(sem);
        };
        id block = arity == 1 ? block1 : (arity == 2 ? block2 : block3);
        currentSem = sem;
        @try {
            if (argCount == 0) send0(proxy, selector, block);
            else if (argCount == 1) send1(proxy, selector, argc > 0 ? args[0] : @"", block);
            else if (argCount == 2) send2(proxy, selector, argc > 0 ? args[0] : @"",
                                          argc > 1 ? args[1] : @"", block);
            else send3(proxy, selector, argc > 0 ? args[0] : @"", argc > 1 ? args[1] : @"",
                       argc > 2 ? args[2] : @"", block);
        } @catch (NSException *ex) {
            currentSem = nil;
            if (outError) *outError = [NSString stringWithFormat:@"%@ raised: %@",
                                       selectorName, ex.reason ?: ex.name];
            return nil;
        }
        BOOL timedOut = dispatch_semaphore_wait(sem,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC))) != 0;
        currentSem = nil;
        NSError *error = proxyError;
        if (timedOut && !error) {
            // No reply at this arity: either the block signature is wrong or
            // the method does not answer. Try the next arity.
            continue;
        }
        if (error && (error.code == 4101
                      || [error.localizedDescription.lowercaseString containsString:@"interrupt"])) {
            // The signature-mismatch symptom the resolveBookmarkData probe
            // documents: keep looking for the arity that matches.
            continue;
        }
        if (outArity) *outArity = arity;
        id slots[3] = {s0, s1, s2};
        NSUInteger filled = 0;
        for (NSUInteger i = 0; i < 3; i++) if (slots[i]) filled = i + 1;
        NSMutableString *detail = [NSMutableString stringWithFormat:@"arity %d:", arity];
        for (NSUInteger i = 0; i < filled; i++)
            [detail appendFormat:@" %@ |", wq_hd_lab_describe_slot(slots[i])];
        if (error) [detail appendFormat:@" proxy error: %@", error];
        // A bookmark-sized reply: resolve it like any other, so a method that
        // vends bookmarks is shown to vend working grants, not just data.
        for (NSUInteger i = 0; i < filled; i++) {
            id slot = slots[i];
            if (![slot isKindOfClass:NSData.class] || [(NSData *)slot length] < 100) continue;
            NSString *path = nil, *resolveError = nil;
            BOOL ok = wq_hd_resolve_bookmark(slot, &path, nil, 2.0, &resolveError);
            [detail appendFormat:@" bookmark-> %@ %@", ok ? @"resolves to" : @"resolve failed:",
                     ok ? (path ?: @"?") : (resolveError ?: @"?")];
            break;
        }
        return detail;
    }
    if (outError) *outError = @"no reply at any block arity (2, 3, 1)";
    return nil;
}

#else   // macOS / simulator: the regression fixtures only exercise the blob code.

static id wq_hd_take_connection(void) { return nil; }
static void wq_hd_close_connection(id connection) { (void)connection; }

BOOL wq_hotdog_entitled(void) { return NO; }

BOOL wq_hotdog_plain_bookmark_available(void)
{
    return WQHotdogPlainBookmarkAvailableForVersion(NSProcessInfo.processInfo.operatingSystemVersion.majorVersion);
}

BOOL wq_hotdog_available(void) { return NO; }
BOOL wq_hotdog_service_refused(void) { return gHDServiceRefused; }
NSString *wq_hotdog_identity_problem(void) { return gHDIdentityProblem; }
WQHotdogServiceState wq_hotdog_probe_service(NSTimeInterval *seconds, NSString **detail)
{
    if (seconds) *seconds = 0;
    if (detail) *detail = @"not on a device";
    return WQHotdogServiceUnknown;
}

int64_t wq_hotdog_token(NSString *path) { (void)path; return -2; }

NSArray<NSString *> *wq_hotdog_list_dir(NSString *path) { (void)path; return nil; }

int64_t wq_hotdog_lab_resolve_item(NSString *provider, NSString *domain, NSString *item,
                                   NSString **outPath, NSString **outError)
{
    (void)provider; (void)domain; (void)item;
    if (outPath) *outPath = nil;
    if (outError) *outError = @"not on a device";
    return -2;
}
unsigned long long wq_hotdog_lab_inode(NSString *path) { (void)path; return 0; }
BOOL wq_hotdog_lab_openable(NSString *path) { (void)path; return NO; }
void wq_hotdog_lab_release(int64_t handle) { (void)handle; }
BOOL wq_hotdog_lab_carrier(NSString **outBlob) { if (outBlob) *outBlob = nil; return NO; }
NSString *wq_hotdog_lab_carrier_identifier(void) { return nil; }
BOOL wq_hotdog_lab_connect(NSString **outError) { if (outError) *outError = @"not on a device"; return NO; }
int64_t wq_hotdog_lab_plain(NSString *path, NSString **outError)
{
    (void)path;
    if (outError) *outError = @"not on a device";
    return -2;
}

NSString *wq_hotdog_lab_xpc_call(NSString *selectorName, NSArray *args,
                                 NSInteger *outArity, NSString **outError)
{
    (void)selectorName; (void)args;
    if (outArity) *outArity = 0;
    if (outError) *outError = @"not on a device";
    return nil;
}

#endif

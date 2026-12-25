//
//  WQHotdog.h
//  WQ Files
//
//  hotd0g by Simon Münch (lostfnm), https://github.com/lostfnm/hotd0g,
//  GPL-3.0-or-later. A second sandbox-escape route, independent of
//  worse_query.
//
//  siriactionsd vends com.apple.siri.VoiceShortcuts.xpc, whose
//  -resolveBookmarkData: turns a caller-supplied bookmark into a sandbox
//  extension without the access check its siblings have, and never checks the
//  bookmark's FileProvider signature. By forging the FileProvider identifier
//  we make a provider resolve a file outside its own tree:
//    - PhotosFileProvider accepts "../" and reaches /private/var/mobile,
//      .../Containers, .../Media and .../Library;
//    - LocalStorage accepts fid=<inode> and is the fallback for Library.
//
//  The daemon hands back a sandbox-extension token. Consumed, it yields a
//  handle just like a worse_query token: the same sandbox_extension_release
//  frees it, so wq_grant holds and evicts both the same way.
//
//  On iPadOS 27.0.1 the XPC connection worked with development and
//  distribution signatures, with and without com.apple.developer.siri, so
//  the signature is not checked up front. A refused connection shows up as
//  NSCocoaErrorDomain 4097 in wq_hotdog_status() and the Log.
//

#ifndef WQHotdog_h
#define WQHotdog_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// A consumed sandbox-extension handle for `path` (>= 0), or a negative code:
//   -1 unsupported path (not under a reachable root)
//   -2 the Shortcuts service can't be reached on this device
//   -3 the target can't be located (no inode for a Library path)
//   -4 the daemon returned no token (denied, or the forge was rejected)
//   -5 the token could not be consumed, or didn't open the target
// Release the handle with sandbox_extension_release, exactly like a
// worse_query handle. Paths must be in /private/var/... form.
int64_t wq_hotdog_token(NSString *path);

// The roots hotd0g can reach: /private/var/mobile, .../Containers,
// .../Media and .../Library. NO for anything else, so callers can skip the
// attempt. Library is in this list but is refused on iOS 15 to 18 (only
// iOS 27 opens some of it), so an attempt there can fail in the daemon.
BOOL wq_hotdog_supports(NSString *path);

// Whether the plain-bookmark route works without a FileProvider carrier.
// It does on iOS 15, 16 and 17; from iOS 18 the forged routes need a carrier.
// Used to avoid asking for a folder where none is needed.
BOOL wq_hotdog_plain_bookmark_available(void);
// The version rule behind it, for the tests (iOS 15-17 -> YES).
static inline BOOL WQHotdogPlainBookmarkAvailableForVersion(NSInteger major)
{
    return major < 18;
}

// Whether the Shortcuts XPC service answered at least once this run. Connects
// lazily on the first call; a failed connect is remembered for a few seconds
// so later calls don't stall. Costs one XPC round trip the first time.
BOOL wq_hotdog_available(void);

// Diagnostic only: whether the signature has com.apple.developer.siri or
// get-task-allow. The connection attempt logs the same flags (siri=, dev=);
// neither turned out to be required (iPadOS 27.0.1).
BOOL wq_hotdog_entitled(void);

// A short, user-facing reason for the last hotd0g failure ("no FileProvider
// carrier", "VoiceShortcuts XPC failed … 4097", ...). Never
// nil; starts as "not probed yet".
NSString *wq_hotdog_status(void);

// The Siri Shortcuts service refused even the connection test (EPERM): it is
// stuck and needs a device restart. Cleared by the next connection that works.
BOOL wq_hotdog_service_refused(void);

// When the Siri Shortcuts service cut the connection off because WQ Files'
// signature names no app iOS knows (another ID than the installed one, or an
// app not registered yet): the reason, for the user. nil otherwise.
NSString *wq_hotdog_identity_problem(void);

// The folder's children as full paths (like wq_enumerate), listed after
// hotd0g granted the folder (nil when hotd0g can't reach it). This is what
// replaces the multi-hour inode scan on iOS 18: the container parents become
// ordinary readable folders once granted.
NSArray<NSString *> * _Nullable wq_hotdog_list_dir(NSString *path);

// Save a real FileProvider bookmark supplied by UIDocumentPicker. A folder
// under "On My iPhone" works without iCloud Drive. Only the bookmark and its
// opaque FileProvider prefix are kept; the selected folder is not read.
// Choosing a new item replaces the previous carrier and makes it immediately
// available, including after an earlier automatic lookup failed.
BOOL wq_hotdog_set_carrier_url(NSURL *url);

// What is known about the carrier, from local checks only (no XPC, no
// FileProvider enumeration):
//   Ready      a bookmark with a FileProvider identifier is in use, saved,
//              in WQ Files' own Documents, or in Mobile Documents / CloudDocs;
//   Unchecked  none validated, but Mobile Documents has entries and the full
//              search (which looks inside them) hasn't run yet;
//   Missing    none validated, and either the full search ran and found
//              none, or there is nothing for it to look at.
// Only Ready means grants can work; "Mobile Documents has entries" alone
// once counted as Ready (review Dec 19) and hid the setup on devices
// without iCloud Drive.
typedef NS_ENUM(NSInteger, WQHotdogCarrierState) {
    WQHotdogCarrierMissing = 0,
    WQHotdogCarrierUnchecked,
    WQHotdogCarrierReady,
};
WQHotdogCarrierState wq_hotdog_carrier_state(void);
// The decision itself, for the tests.
static inline WQHotdogCarrierState WQHotdogCarrierStateFrom(BOOL validated, BOOL fullSearchFailed, BOOL mobileDocumentsHasEntries)
{
    if (validated) return WQHotdogCarrierReady;
    if (fullSearchFailed) return WQHotdogCarrierMissing;
    return mobileDocumentsHasEntries ? WQHotdogCarrierUnchecked : WQHotdogCarrierMissing;
}
// wq_hotdog_carrier_state() == WQHotdogCarrierReady.
BOOL wq_hotdog_has_carrier(void);

// Forget the connection/carrier caches: the next call connects and looks for
// a carrier again. Called when the Access Route changes.
void wq_hotdog_reset(void);

// Whether the Siri Shortcuts service (siriactionsd), which hotd0g goes
// through, answers right now. An app can't list processes on iOS, so "is it
// running" is asked the only way there is: one harmless request (resolving a
// bookmark of WQ Files' own temporary folder) on a connection of its own.
typedef NS_ENUM(NSInteger, WQHotdogServiceState) {
    WQHotdogServiceAnswering,      // replied
    WQHotdogServiceNotRunning,     // the connection was cut off or is invalid (4097, 4099)
    WQHotdogServiceNotAnswering,   // no reply in time: running or not, it is stuck
    WQHotdogServiceRefusing,       // replied with a refusal (EPERM): stuck until the device restarts
    WQHotdogServiceUnknown,        // anything else; see *detail
};
// Blocks for up to a few seconds: never on the main thread. *seconds gets how
// long the answer took, *detail the error text when it is not Answering.
WQHotdogServiceState wq_hotdog_probe_service(NSTimeInterval *_Nullable seconds, NSString *_Nullable *_Nullable detail);

#pragma mark - Lab access (for WQLab)

// The same forged-FileProvider resolve wq_hotdog_token uses internally, with
// no path support check, no failure cache and no plain-bookmark fallback:
// "fp:/<blob>/<provider>/<domain>/<item>" is built, sent to siriactionsd and
// the token consumed. Returns the handle (>= 0) or a negative code like
// wq_hotdog_token (-2 no connection, -4 no carrier/daemon refused, -5 token
// could not be consumed). *outPath gets the resolved path when non-NULL;
// *outError gets why the resolve failed when non-NULL.
int64_t wq_hotdog_lab_resolve_item(NSString *provider, NSString *domain, NSString *item,
                                   NSString *_Nullable *_Nullable outPath,
                                   NSString *_Nullable *_Nullable outError);

// The inode of a path through the same walk wq_hotdog_token uses (lstat
// first, then granting each directory from the data-volume boot root).
// 0 when it can't be found. Blocks on XPC: never on the main thread.
unsigned long long wq_hotdog_lab_inode(NSString *path);

// Whether a path can currently be opened or listed (with or without a grant).
BOOL wq_hotdog_lab_openable(NSString *path);

// Release a handle from wq_hotdog_lab_resolve_item, like wq_grant's release.
void wq_hotdog_lab_release(int64_t handle);

// Whether a FileProvider carrier is available. *outBlob gets the opaque
// provider blob prefix used in forged identifiers (may be NULL).
BOOL wq_hotdog_lab_carrier(NSString *_Nullable *_Nullable outBlob);

// The carrier's FileProvider identifier record (key 0x2070) exactly as it is
// on this device — "fp:/<blob>/<provider>/<domain>/<item>" — or nil when
// there is no carrier. For the lab: it shows what a real identifier looks
// like, which the forged ones imitate.
NSString *_Nullable wq_hotdog_lab_carrier_identifier(void);

// Connect to the Shortcuts XPC service (like wq_hotdog_available, but the
// failure reason goes to *outError instead of the status string).
BOOL wq_hotdog_lab_connect(NSString *_Nullable *_Nullable outError);

// The plain-bookmark route for an arbitrary path: bookmark it locally, let
// the daemon resolve it and consume the token. Returns the handle (>= 0) or
// a negative code (-4 bookmark/resolve failed, -5 token didn't open the
// path), with the reason in *outError when non-NULL.
int64_t wq_hotdog_lab_plain(NSString *path, NSString *_Nullable *_Nullable outError);

// One call to an arbitrary selector of the daemon's real
// VCVoiceShortcutManagerXPCInterface (the protocol the app loads from the
// VoiceShortcuts framework carries all 79 methods, not just the two the app
// uses). The reply-block arity is tried at 2, then 3, then 1 argument — the
// wire signatures are not in any header — and the first arity that gets a
// clean reply wins. *outArity receives the arity that answered, *outError a
// reason when the call could not be made or nothing answered. The returned
// line describes every reply slot by class and content (a sandboxing wrapper
// yields its URL and token size, an NSData of bookmark size is resolved and
// the resolved path reported), or the daemon's error.
NSString *_Nullable wq_hotdog_lab_xpc_call(NSString *selectorName,
                                           NSArray *_Nullable args,
                                           NSInteger *_Nullable outArity,
                                           NSString *_Nullable *_Nullable outError);

NS_ASSUME_NONNULL_END

#endif /* WQHotdog_h */

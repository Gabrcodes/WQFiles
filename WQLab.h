//
//  WQLab.h
//  WQ Files
//
//  The sandbox-escape lab (Settings → Troubleshooting → Run Lab
//  Experiments). It runs the hotd0g primitives past the roots WQ Files uses
//  them for, to find out what else the daemon and the FileProviders will
//  resolve:
//
//    - a provider sweep: known and guessed FileProvider identifiers, each
//      with traversal and fid items;
//    - a traversal-depth sweep: how far "../" climbs out of the Photos tree
//      (Containers, the mobile home, /private/var, further);
//    - a domain sweep: the domain segment of the forged identifier;
//    - fid sampling: which inode ids LocalStorage resolves, and to what,
//      with the misses split into walls (refused) and voids (missing);
//    - an end-to-end Library/Media test: inode discovery, fid resolve and
//      open, the path the app itself takes for those roots;
//    - above the mobile tree: lstat plus fid for /private/var, /usr,
//      /System and /, the paths the traversal stops short of;
 //    - LocalStorage item forms: bare paths and fid-relative traversals;
 //    - the daemon's other XPC methods: the path-bearing selectors of the
 //      79-method VCVoiceShortcutManagerXPCInterface (resolveFilePath:,
 //      createBookmark…, requestSandboxExtension…, the Podcasts database
 //      URL), which may grant what the FileProvider namespace cannot;
 //    - the daemon's own files: its launchd plist, its sandbox profile (the
 //      hard ceiling of what it can grant), its embedded entitlements (the
 //      code signature's XML) and its binary's gate strings; the app's own
 //      entitlements (the client side of the gate); the dyld shared cache
 //      (where the real code lives, not in the stub), plus argument formats
 //      for requestSandboxExtensionForAccessResources:;
 //    - the container manager library, with and without a class filter;
//    - plain-bookmark probes: paths outside /private/var/mobile;
//    - mach-service probes: sandbox_check plus a connection attempt for a
//      list of candidate daemons.
//
//  Everything is read-only: grants are consumed and released again, nothing
//  is written to a target. Every line also goes to the app Log, and the whole
//  report is saved to Application Support/wq-lab-<stamp>.log.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Runs all lab experiments and returns a one-paragraph summary (hit/miss
// counts, the log file path). Blocks on XPC round trips and inode sampling:
// never on the main thread. *outError gets a reason when the run itself
// failed (it normally doesn't; individual misses are report lines).
NSString *wq_lab_run(NSString *_Nullable *_Nullable outError);

NS_ASSUME_NONNULL_END
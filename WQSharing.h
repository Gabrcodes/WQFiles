//
//  WQSharing.h
//  WQ Files temporary exports and share sheets
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

void wq_share(UIViewController *host, NSString *path, UIView *_Nullable source);
void wq_share_folder(UIViewController *host, NSString *dir, NSString *_Nullable zipName, UIView *_Nullable source);
// Save to Files (#143): copies the files and folders `paths` as they are, no
// ZIP, and opens the system's folder chooser for them. Items that refuse
// reading, links and special files are left out, which is said first.
void wq_save_to_files(UIViewController *host, NSArray<NSString *> *paths);
// The Files app hides WQ Files while its Documents folder is empty (#143):
// creates the (empty) Backups folder there when nothing visible is in it.
void wq_show_in_files_app(void);
void wq_share_cancel(UIViewController *host);
// At launch: removes WQShare-* export folders older than an hour that an
// earlier run left behind (a crash or kill skips their normal cleanup).
void wq_share_sweep_stale_exports(void);

NS_ASSUME_NONNULL_END

// Runs real UIKit controllers against an application-owned task with fixture
// results. No sandbox exploit, real app-container scan or destructive action.
#import <UIKit/UIKit.h>
#import "../WQApps.h"
#import "../WQCache.h"
#import "../WQScanTask.h"
#import "../WQUI.h"
#import "../WQAccess.h"
#import "../WQDir.h"
#import "../WQWindows.h"
#import "../WQWebServer.h"
#import "../WQSharing.h"
#import "../WQPlistEditor.h"
#import <objc/message.h>
#include <sys/stat.h>
#import <ImageIO/ImageIO.h>
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

UITabBarController *wq_windows_testing_tabs(BOOL atLaunch);

static void mark(NSString *name)
{
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    [NSFileManager.defaultManager createDirectoryAtPath:documents withIntermediateDirectories:YES attributes:nil error:nil];
    [@"ok" writeToFile:[documents stringByAppendingPathComponent:name] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSLog(@"TEST: %@", name);
}
static void require(BOOL condition, NSString *name)
{
    if (!condition) { mark([@"FAIL-" stringByAppendingString:name]); exit(1); }   // no crash report
    NSLog(@"PASS: %@", name);
}
// Runs next once host presents a controller of this class, or after `tries` half seconds.
static void whenPresented(UIViewController *host, Class type, int tries, dispatch_block_t next)
{
    if ([wq_presentation_host(host).presentedViewController isKindOfClass:type] || tries <= 0) { next(); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ whenPresented(host, type, tries - 1, next); });
}
// A two-second video of one color.
static void writeVideo(NSString *path)
{
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeMPEG4 error:nil];
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:
        @{ AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @320, AVVideoHeightKey: @180 }];
    AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input sourcePixelBufferAttributes:nil];
    [writer addInput:input];
    require([writer startWriting], @"video-fixture-starts");
    [writer startSessionAtSourceTime:kCMTimeZero];
    for (int i = 0; i < 20; i++) {
        while (!input.readyForMoreMediaData) usleep(1000);
        CVPixelBufferRef frame = NULL;
        CVPixelBufferCreate(NULL, 320, 180, kCVPixelFormatType_32BGRA, NULL, &frame);
        CVPixelBufferLockBaseAddress(frame, 0);
        memset(CVPixelBufferGetBaseAddress(frame), 0x80, CVPixelBufferGetDataSize(frame));
        CVPixelBufferUnlockBaseAddress(frame, 0);
        [adaptor appendPixelBuffer:frame withPresentationTime:CMTimeMake(i, 10)];
        CVPixelBufferRelease(frame);
    }
    [input markAsFinished];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    require(writer.status == AVAssetWriterStatusCompleted, @"video-fixture-written");
}
static NSDictionary *result(void)
{
    return @{@"rows": @[@{@"name": @"Fixture", @"containerPath": @"/fixture", @"container": @"/fixture",
                          @"limited": @YES, @"bytes": @123, @"cacheBytes": @123},
                        // A folder added to the Cache Cleaner from Files.
                        @{@"name": @"Fixture", @"bundleID": @"com.example.fixture", @"containerPath": @"/fixture",
                          @"customRelative": @"Library/Fixture", @"customAutoSelect": @YES, @"cacheBytes": @7,
                          @"records": @[@{@"path": @"/fixture/Library/Fixture", @"relativePath": @"Library/Fixture"}]}],
             @"note": @"", @"complete": @YES};
}
// Wi-Fi sharing uploads against the real server: the page's check before
// a file, refusals that reach the browser as their reason (the rest of the
// body is read first), and a normal upload.
typedef struct { NSInteger status; NSString *text; NSError *error; } WebReply;
static WebReply webRequest(WQWebServer *server, NSString *method, NSString *path, NSDictionary *headers, NSData *body)
{
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:path relativeToURL:[NSURL URLWithString:server.address]]];
    request.HTTPMethod = method;
    request.timeoutInterval = 60;
    NSString *login = [[[NSString stringWithFormat:@"%@:%@", server.user, server.password] dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
    [request setValue:[@"Basic " stringByAppendingString:login] forHTTPHeaderField:@"Authorization"];
    [headers enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) { (void)stop; [request setValue:v forHTTPHeaderField:k]; }];
    __block WebReply reply = {0, @"", nil};
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    void (^finish)(NSData *, NSURLResponse *, NSError *) = ^(NSData *data, NSURLResponse *response, NSError *error) {
        reply.status = [(NSHTTPURLResponse *)response statusCode];
        reply.text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"" : @"";
        reply.error = error;
        dispatch_semaphore_signal(done);
    };
    NSURLSession *session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    NSURLSessionTask *task = body ? [session uploadTaskWithRequest:request fromData:body completionHandler:finish]
                                  : [session dataTaskWithRequest:request completionHandler:finish];
    [task resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    [session invalidateAndCancel];
    NSLog(@"web %@ %@ -> %ld %@ %@", method, path, (long)reply.status, reply.text, reply.error.localizedDescription ?: @"");
    return reply;
}
// Like a browser: sends the whole body first and only then reads the answer.
// Returns the status line's code, or -1 when the connection broke (what the
// page reports as "network").
static NSInteger rawPut(WQWebServer *server, NSString *path, NSUInteger length)
{
    NSURL *url = [NSURL URLWithString:server.address];
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    struct sockaddr_in addr = {.sin_len = sizeof addr, .sin_family = AF_INET, .sin_port = htons(url.port.unsignedShortValue)};
    inet_pton(AF_INET, url.host.UTF8String, &addr.sin_addr);
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) != 0) { close(fd); return -2; }
    NSString *login = [[[NSString stringWithFormat:@"%@:%@", server.user, server.password] dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
    NSString *head = [NSString stringWithFormat:@"PUT /%@ HTTP/1.1\r\nHost: %@\r\nAuthorization: Basic %@\r\nX-WQ-Upload: 1\r\nContent-Length: %lu\r\n\r\n",
                      path, url.host, login, (unsigned long)length];
    BOOL broken = send(fd, head.UTF8String, strlen(head.UTF8String), 0) < 0;
    static char zeros[64 * 1024];
    for (NSUInteger sent = 0; !broken && sent < length; ) {
        ssize_t n = send(fd, zeros, MIN(sizeof zeros, length - sent), 0);
        if (n <= 0) broken = YES; else sent += (NSUInteger)n;
    }
    char answer[256] = {0};
    ssize_t got = broken ? -1 : recv(fd, answer, sizeof answer - 1, 0);
    close(fd);
    if (got <= 12) return -1;
    return atoi(answer + 9);   // "HTTP/1.1 404 …"
}
static void runWifiUploadTest(void)
{
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *root = [documents stringByAppendingPathComponent:@"WebUpload"];
    [NSFileManager.defaultManager removeItemAtPath:root error:nil];
    [NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil];
    WQWebServer *server = [[WQWebServer alloc] initWithRoot:root title:@"WebUpload" rootEntries:nil];
    server.allowUploads = YES;
    NSString *error = nil;
    require([server start:&error], [NSString stringWithFormat:@"sharing-starts-%@", error ?: @""]);
    NSDictionary *upload = @{@"X-WQ-Upload": @"1"};
    NSDictionary *(^sized)(NSString *) = ^(NSString *size) { return @{@"X-WQ-Upload": @"1", @"X-WQ-Size": size}; };

    WebReply r = webRequest(server, @"GET", @"upload/small.txt", sized(@"5"), nil);
    require(r.status == 200, @"upload-check-accepts");
    r = webRequest(server, @"GET", @"upload/huge.bin", sized(@"1000000000000000000"), nil);
    require(r.status == 507 && [r.text containsString:@"space"], @"upload-check-reports-space");
    r = webRequest(server, @"GET", @"upload/missing/a.bin", sized(@"5"), nil);
    require(r.status == 404, @"upload-check-reports-missing-folder");
    r = webRequest(server, @"GET", @"upload/small.txt", @{@"X-WQ-Size": @"5"}, nil);
    require(r.status == 403, @"upload-check-needs-page-header");

    // Refused after the browser started sending: it still gets the answer.
    require(rawPut(server, @"upload/missing/big.bin", 48 * 1024 * 1024) == 404, @"refused-upload-answer-reaches-browser");
    server.allowUploads = NO;
    require(rawPut(server, @"upload/big.bin", 48 * 1024 * 1024) == 403, @"uploads-off-answer-reaches-browser");
    server.allowUploads = YES;

    r = webRequest(server, @"PUT", @"upload/small.txt", upload, [@"hello" dataUsingEncoding:NSUTF8StringEncoding]);
    require(r.status == 201, @"upload-succeeds");
    NSString *written = [NSString stringWithContentsOfFile:[root stringByAppendingPathComponent:@"small.txt"] encoding:NSUTF8StringEncoding error:nil];
    require([written isEqualToString:@"hello"], @"upload-written");
    require(server.activeUploads == 0, @"no-upload-left-in-flight");
    r = webRequest(server, @"GET", @"browse/", nil, nil);
    require(r.status == 200 && [r.text containsString:@"data-lost="], @"page-explains-lost-connection");
    r = webRequest(server, @"GET", @"app.js", nil, nil);
    require([r.text containsString:@"X-WQ-Size"] && [r.text containsString:@"c.onerror=lost"], @"page-checks-before-sending");
    [server stop];
    [NSFileManager.defaultManager removeItemAtPath:root error:nil];
    mark(@"wifi-upload-done");
}

@interface TestScene : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@property UITabBarController *tabs;
@property WQScanTask *appsTask, *cleanTask;
@property NSUInteger appsGeneration, cleanGeneration;
@property BOOL waitingForBackground;
@end
@implementation TestScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options
{
    (void)session; (void)options;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
    if ([arguments containsObject:@"windows"] || [arguments containsObject:@"windows-relaunch"]) {
        [self runWindowsTest:[arguments containsObject:@"windows-relaunch"]];
        return;
    }
    if ([arguments containsObject:@"wifi-upload"]) {
        self.window.rootViewController = [UIViewController new];
        [self.window makeKeyAndVisible];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ runWifiUploadTest(); });
        return;
    }
    if ([arguments containsObject:@"disk-usage"]) {
        // Disk Usage (#133): slices by size, small items as Other, a tap goes deeper.
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *dir = [documents stringByAppendingPathComponent:@"Usage"];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm removeItemAtPath:dir error:nil];
        void (^fill)(NSString *, NSUInteger) = ^(NSString *name, NSUInteger kilobytes) {
            NSString *path = [dir stringByAppendingPathComponent:name];
            [fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
            NSMutableData *data = [NSMutableData dataWithLength:kilobytes * 1024];
            memset(data.mutableBytes, 0x5a, data.length);
            [data writeToFile:path atomically:NO];
        };
        fill(@"Videos/deep/a.mov", 8000); fill(@"Videos/b.mov", 2000);
        fill(@"Photos/c.jpg", 5000); fill(@"music.m4a", 3000); fill(@"Caches/d", 1500);
        fill(@"tiny1.txt", 40); fill(@"tiny2.txt", 20); fill(@"Small/e", 12);
        WQDirViewController *folder = [[WQDirViewController alloc] initWithPath:dir title:@"Usage"];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:folder];
        self.window.rootViewController = nav;
        [self.window makeKeyAndVisible];
        void (^later)(double, dispatch_block_t) = ^(double seconds, dispatch_block_t work) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), work);
        };
        NSArray<NSString *> *(^names)(UITableViewController *, NSInteger) = ^(UITableViewController *screen, NSInteger section) {
            return (NSArray<NSString *> *)[[screen valueForKey:section ? @"_rest" : @"_slices"] valueForKey:@"name"];
        };
        later(1.0, ^{
            ((void (*)(id, SEL))objc_msgSend)(folder, NSSelectorFromString(@"showDiskUsage"));
            later(2.0, ^{
                UITableViewController *usage = (UITableViewController *)nav.topViewController;
                require([NSStringFromClass(usage.class) isEqualToString:@"WQUsageViewController"], @"disk-usage-opens");
                require([names(usage, 0) isEqualToArray:(@[@"Videos", @"Photos", @"music.m4a", @"Caches"])], @"slices-by-size");
                require([[usage valueForKey:@"_progress"] floatValue] < 0 && ![[usage.tableView headerViewForSection:0] isKindOfClass:WQProgressHeaderView.class],
                        @"progress-bar-gone-when-finished");
                require([names(usage, 1) isEqualToArray:(@[@"tiny1.txt", @"tiny2.txt", @"Small"])], @"small-items-are-other");
                UITableViewCell *cell = [usage.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
                NSString *value = ((UIListContentConfiguration *)cell.contentConfiguration).secondaryText;
                require([value containsString:@"51"], @"row-shows-share");
                mark(@"disk-usage-shown");
                later(4.0, ^{
                    // Right of the top, inside the ring: the largest slice.
                    UIView *pie = usage.tableView.tableHeaderView;
                    CGFloat ring = MIN(pie.bounds.size.width - 40, pie.bounds.size.height - 24) / 2 * 0.78;
                    CGPoint right = CGPointMake(CGRectGetMidX(pie.bounds) + ring, CGRectGetMidY(pie.bounds));
                    NSUInteger slice = ((NSUInteger (*)(id, SEL, CGPoint))objc_msgSend)(pie, NSSelectorFromString(@"sliceAtPoint:"), right);
                    require(slice == 0, @"tap-hits-largest-slice");
                    CGPoint middle = CGPointMake(CGRectGetMidX(pie.bounds), CGRectGetMidY(pie.bounds));
                    require(((NSUInteger (*)(id, SEL, CGPoint))objc_msgSend)(pie, NSSelectorFromString(@"sliceAtPoint:"), middle) == NSNotFound, @"center-is-no-slice");
                    // The bar as it is shown while folders are measured.
                    [usage setValue:@0.4f forKey:@"_progress"];
                    [usage setValue:@"Measuring Photos 3 of 7…" forKey:@"_status"];
                    [usage.tableView reloadData];
                    [usage.tableView layoutIfNeeded];
                    UIView *bar = [usage.tableView headerViewForSection:0];
                    require([bar isKindOfClass:WQProgressHeaderView.class] && bar.bounds.size.height > 20, @"progress-bar-while-measuring");
                    require(![usage tableView:usage.tableView titleForHeaderInSection:0], @"progress-text-shown-once");
                    mark(@"disk-usage-progress");
                    later(4.0, ^{
                    ((void (^)(NSUInteger))[pie valueForKey:@"tapped"])(slice);
                    later(1.5, ^{
                        UITableViewController *deeper = (UITableViewController *)nav.topViewController;
                        require(deeper != usage && [deeper.title isEqualToString:@"Videos"], @"slice-goes-deeper");
                        require([names(deeper, 0) isEqualToArray:(@[@"deep", @"b.mov"])], @"deeper-folder-measured");
                        // Deleted meanwhile: gone from the chart on the way back.
                        [fm removeItemAtPath:[dir stringByAppendingPathComponent:@"Photos"] error:nil];
                        [nav popViewControllerAnimated:NO];
                        later(1.5, ^{
                            require([names(usage, 0) isEqualToArray:(@[@"Videos", @"music.m4a", @"Caches"])], @"return-shows-current-items");
                            require([[usage valueForKey:@"_progress"] floatValue] < 0, @"progress-bar-gone-after-return");
                            mark(@"disk-usage-done");
                        });
                    });
                    });
                });
            });
        });
        return;
    }
    if ([arguments containsObject:@"merge-folder"]) {
        // Import Folder where the folder exists: asks, and merges (#132).
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *dir = [documents stringByAppendingPathComponent:@"Merge"], *picked = [NSTemporaryDirectory() stringByAppendingPathComponent:@"picked/Saves"];
        NSString *here = [dir stringByAppendingPathComponent:@"Saves"];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm removeItemAtPath:dir error:nil]; [fm removeItemAtPath:picked error:nil];
        for (NSString *path in @[picked, here]) [fm createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
        [@"new" writeToFile:[picked stringByAppendingPathComponent:@"slot1"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [@"old" writeToFile:[here stringByAppendingPathComponent:@"slot1"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [@"mine" writeToFile:[here stringByAppendingPathComponent:@"slot2"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        WQDirViewController *folder = [[WQDirViewController alloc] initWithPath:dir title:@"Merge"];
        self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:folder];
        [self.window makeKeyAndVisible];
        NSString *(^text)(NSString *) = ^(NSString *path) { return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil]; };
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            ((void (*)(id, SEL, NSArray *))objc_msgSend)(folder, NSSelectorFromString(@"importFolders:"), @[[NSURL fileURLWithPath:picked]]);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIAlertController *ask = (UIAlertController *)folder.presentedViewController;
                require([ask isKindOfClass:UIAlertController.class] && ask.actions.count == 3, @"existing-folder-asks");
                require([text([here stringByAppendingPathComponent:@"slot1"]) isEqualToString:@"old"], @"nothing-changes-before-the-answer");
                UIAlertAction *merge = nil;
                for (UIAlertAction *action in ask.actions) if ([action.title isEqualToString:WQLocalized(@"Merge and Replace")]) merge = action;
                require(merge != nil, @"offers-merge");
                mark(@"merge-asked");
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    void (^handler)(UIAlertAction *) = [merge valueForKey:@"handler"];
                    [folder dismissViewControllerAnimated:NO completion:^{ handler(merge); }];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        require([text([here stringByAppendingPathComponent:@"slot1"]) isEqualToString:@"new"], @"merge-replaces");
                        require([text([here stringByAppendingPathComponent:@"slot2"]) isEqualToString:@"mine"], @"merge-keeps-others");
                        require(![fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"Saves 2"]], @"merge-makes-no-second-folder");
                        UIAlertController *note = (UIAlertController *)folder.presentedViewController;
                        require([note isKindOfClass:UIAlertController.class] && [note.message containsString:@"1"], @"merge-reports-replaced-files");
                        mark(@"merge-done");
                    });
                });
            });
        });
        return;
    }
    if ([arguments containsObject:@"move-folder"]) {
        // Move Here where the folder exists: asks, stays pending on Cancel, and merges (#134).
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *dir = [documents stringByAppendingPathComponent:@"MoveTo"], *from = [documents stringByAppendingPathComponent:@"MoveFrom/Saves"];
        NSString *here = [dir stringByAppendingPathComponent:@"Saves"];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm removeItemAtPath:dir error:nil]; [fm removeItemAtPath:from error:nil];
        for (NSString *path in @[from, here]) [fm createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
        [@"new" writeToFile:[from stringByAppendingPathComponent:@"slot1"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [@"added" writeToFile:[from stringByAppendingPathComponent:@"slot3"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [@"old" writeToFile:[here stringByAppendingPathComponent:@"slot1"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [@"mine" writeToFile:[here stringByAppendingPathComponent:@"slot2"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        WQDirViewController *folder = [[WQDirViewController alloc] initWithPath:dir title:@"MoveTo"];
        self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:folder];
        [self.window makeKeyAndVisible];
        NSString *(^text)(NSString *) = ^(NSString *path) { return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil]; };
        void (^later)(double, dispatch_block_t) = ^(double seconds, dispatch_block_t block) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
        };
        void (^moveHere)(void) = ^{ ((void (*)(id, SEL))objc_msgSend)(folder, NSSelectorFromString(@"moveHere")); };
        BOOL (^pending)(void) = ^BOOL { return ((BOOL (*)(id, SEL))objc_msgSend)(folder, NSSelectorFromString(@"canMoveHere")); };
        later(1.0, ^{
            // Picked in its own folder, with Select → Move.
            WQDirViewController *source = [[WQDirViewController alloc] initWithPath:from.stringByDeletingLastPathComponent title:@"MoveFrom"];
            [source loadViewIfNeeded];
            [source setValue:[NSMutableOrderedSet orderedSetWithObject:from] forKey:@"_selectedFiles"];
            ((void (*)(id, SEL))objc_msgSend)(source, NSSelectorFromString(@"moveSelectedFiles"));
            require(pending(), @"move-is-pending");
            moveHere();
            later(1.5, ^{
                UIAlertController *ask = (UIAlertController *)folder.presentedViewController;
                require([ask isKindOfClass:UIAlertController.class] && ask.actions.count == 2, @"move-existing-folder-asks");
                require([text([here stringByAppendingPathComponent:@"slot1"]) isEqualToString:@"old"], @"move-changes-nothing-before-the-answer");
                mark(@"move-asked");
                later(4.0, ^{
                    [folder dismissViewControllerAnimated:NO completion:nil];   // Cancel
                    require(pending(), @"move-stays-pending-after-cancel");
                    later(0.5, moveHere);   // once the alert is gone
                    later(2.0, ^{
                        UIAlertController *again = (UIAlertController *)folder.presentedViewController;
                        UIAlertAction *merge = nil;
                        for (UIAlertAction *action in again.actions) if ([action.title isEqualToString:WQLocalized(@"Merge and Replace")]) merge = action;
                        require(merge != nil, @"move-offers-merge");
                        void (^handler)(UIAlertAction *) = [merge valueForKey:@"handler"];
                        [folder dismissViewControllerAnimated:NO completion:^{ handler(merge); }];
                        later(3.0, ^{
                            require([text([here stringByAppendingPathComponent:@"slot1"]) isEqualToString:@"new"], @"move-replaces");
                            require([text([here stringByAppendingPathComponent:@"slot2"]) isEqualToString:@"mine"], @"move-keeps-others");
                            require([text([here stringByAppendingPathComponent:@"slot3"]) isEqualToString:@"added"], @"move-adds");
                            require(![fm fileExistsAtPath:from] && !pending(), @"move-leaves-no-source");
                            UIAlertController *note = (UIAlertController *)folder.presentedViewController;
                            require([note isKindOfClass:UIAlertController.class] && [note.message containsString:@"1"], @"move-reports-replaced-files");
                            mark(@"move-done");
                        });
                    });
                });
            });
        });
        return;
    }
    if ([arguments containsObject:@"save-files"]) {
        // Save to Files copies folders as they are, says what it leaves out,
        // opens the folder chooser and cleans up; Documents is never empty (#143).
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/SaveFixture"];
        NSString *inner = [dir stringByAppendingPathComponent:@"Album/Inner"], *photo = [inner stringByAppendingPathComponent:@"photo.txt"];
        NSString *secret = [dir stringByAppendingPathComponent:@"Album/secret.txt"], *note = [dir stringByAppendingPathComponent:@"note.txt"];
        chmod(secret.fileSystemRepresentation, 0600);
        [fm removeItemAtPath:dir error:nil];
        [fm createDirectoryAtPath:inner withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:[dir stringByAppendingPathComponent:@"Album/Empty"] withIntermediateDirectories:YES attributes:nil error:nil];
        for (NSString *path in @[photo, secret, note]) [@"content" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSDate *old = [NSDate dateWithTimeIntervalSince1970:1000000000];
        [fm setAttributes:@{ NSFileModificationDate: old } ofItemAtPath:photo error:nil];
        chmod(secret.fileSystemRepresentation, 0);
        [fm createSymbolicLinkAtPath:[dir stringByAppendingPathComponent:@"Album/link"] withDestinationPath:note error:nil];
        for (NSString *name in [fm contentsOfDirectoryAtPath:documents error:nil]) if (![name hasPrefix:@"."]) [fm removeItemAtPath:[documents stringByAppendingPathComponent:name] error:nil];
        wq_show_in_files_app();
        WQDirViewController *folder = [[WQDirViewController alloc] initWithPath:dir title:@"SaveFixture"];
        self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:folder];
        [self.window makeKeyAndVisible];
        void (^later)(double, dispatch_block_t) = ^(double seconds, dispatch_block_t block) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
        };
        NSArray<NSString *> *(^exports)(void) = ^NSArray<NSString *> * {
            NSMutableArray *found = [NSMutableArray new];
            for (NSString *name in [fm contentsOfDirectoryAtPath:NSTemporaryDirectory() error:nil])
                if ([name hasPrefix:@"WQShare-"]) [found addObject:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
            return found;
        };
        for (NSString *stale in exports()) [fm removeItemAtPath:stale error:nil];
        later(1.0, ^{
            require([fm fileExistsAtPath:wq_backup_root()], @"documents-not-empty");
            ((void (*)(id, SEL))objc_msgSend)(folder, NSSelectorFromString(@"enterFileSelection"));
            ((void (*)(id, SEL))objc_msgSend)(folder, NSSelectorFromString(@"selectAllFiles"));
            later(1.0, ^{
                mark(@"save-files-bar");
                later(3.0, ^{
                    ((void (*)(id, SEL))objc_msgSend)(folder, NSSelectorFromString(@"saveSelectedToFiles"));
                    later(2.5, ^{
                        UIAlertController *ask = (UIAlertController *)wq_presentation_host(folder).presentedViewController;
                        require([ask isKindOfClass:UIAlertController.class] && ask.actions.count == 2 && [ask.message containsString:@"2"], @"save-files-says-what-is-left-out");
                        NSString *out = exports().firstObject;
                        NSString *copied = [out stringByAppendingPathComponent:@"Album/Inner/photo.txt"];
                        require([[NSString stringWithContentsOfFile:copied encoding:NSUTF8StringEncoding error:nil] isEqualToString:@"content"], @"save-files-copies-folders");
                        require([[fm attributesOfItemAtPath:copied error:nil].fileModificationDate isEqualToDate:old], @"save-files-keeps-dates");
                        require([fm fileExistsAtPath:[out stringByAppendingPathComponent:@"Album/Empty"]] && [fm fileExistsAtPath:[out stringByAppendingPathComponent:@"note.txt"]], @"save-files-copies-everything");
                        require(![fm fileExistsAtPath:[out stringByAppendingPathComponent:@"Album/secret.txt"]] &&
                                ![fm attributesOfItemAtPath:[out stringByAppendingPathComponent:@"Album/link"] error:nil], @"save-files-leaves-out");
                        void (^handler)(UIAlertAction *) = [ask.actions[1] valueForKey:@"handler"];
                        [folder dismissViewControllerAnimated:NO completion:^{ handler(ask.actions[1]); }];
                        // The system's chooser takes a while the first time it is used.
                        whenPresented(folder, UIDocumentPickerViewController.class, 40, ^{
                            UIDocumentPickerViewController *picker = (UIDocumentPickerViewController *)wq_presentation_host(folder).presentedViewController;
                            require([picker isKindOfClass:UIDocumentPickerViewController.class] && picker.delegate, @"save-files-asks-where");
                            mark(@"save-files-picker");
                            later(4.0, ^{
                                [picker.delegate documentPickerWasCancelled:picker];
                                [folder dismissViewControllerAnimated:NO completion:nil];
                                later(1.0, ^{
                                    require(exports().count == 0, @"save-files-cleans-up");
                                    require([fm fileExistsAtPath:photo] && [fm fileExistsAtPath:note], @"save-files-keeps-the-originals");
                                    mark(@"save-files-done");
                                });
                            });
                        });
                    });
                });
            });
        });
        return;
    }
    if ([arguments containsObject:@"move-bar"]) {
        // A very long name stays clear of Cancel and Move Here (#141).
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *dir = [documents stringByAppendingPathComponent:@"BarTo"];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"WQMoveHintShown"];
        NSString *name = [[@"" stringByPaddingToLength:200 withString:@"A very long file name " startingAtIndex:0] stringByAppendingString:@".mp4"];
        NSString *file = [[documents stringByAppendingPathComponent:@"BarFrom"] stringByAppendingPathComponent:name];
        [NSFileManager.defaultManager createDirectoryAtPath:file.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        require([@"x" writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil], @"move-bar-fixture");
        WQDirViewController *folder = [[WQDirViewController alloc] initWithPath:dir title:@"BarTo"];
        self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:folder];
        [self.window makeKeyAndVisible];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            ((void (*)(id, SEL, NSArray *, NSArray *))objc_msgSend)(folder, NSSelectorFromString(@"startMove:identities:"), @[file], @[wq_item_identity(file)]);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                // Where a label with this text is drawn. Searched in the whole
                // window: iOS 26 draws the items outside the toolbar's view.
                CGRect (^place)(NSString *) = ^CGRect(NSString *text) {
                    NSMutableArray<UIView *> *views = [NSMutableArray arrayWithObject:self.window];
                    while (views.count) {
                        UIView *view = views.firstObject;
                        [views removeObjectAtIndex:0];
                        if ([view isKindOfClass:UILabel.class] && [((UILabel *)view).text isEqualToString:text]) return [view convertRect:view.bounds toView:nil];
                        [views addObjectsFromArray:view.subviews];
                    }
                    return CGRectNull;
                };
                CGRect cancel = place(WQLocalized(@"Cancel")), here = place(WQLocalized(@"Move Here"));
                CGRect moving = place(WQLocalizedFormat(@"Moving “%@”", name));
                NSLog(@"move bar: cancel %@ name %@ here %@", NSStringFromCGRect(cancel), NSStringFromCGRect(moving), NSStringFromCGRect(here));
                mark(@"move-bar-shown");
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    require(!CGRectIsNull(cancel) && !CGRectIsNull(here) && !CGRectIsNull(moving), @"move-bar-has-all-three");
                    require(moving.size.width >= 30, @"move-bar-name-is-shown");
                    require(!CGRectIntersectsRect(cancel, moving) && !CGRectIntersectsRect(here, moving), @"move-bar-name-covers-nothing");
                    require(CGRectContainsRect(self.window.bounds, cancel) && CGRectContainsRect(self.window.bounds, here), @"move-bar-buttons-on-screen");
                    UIView *hit = [self.window hitTest:CGPointMake(CGRectGetMidX(cancel), CGRectGetMidY(cancel)) withEvent:nil];
                    require(hit && ![hit isDescendantOfView:folder.view], @"move-bar-cancel-is-tappable");
                    mark(@"move-bar-done");
                });
            });
        });
        return;
    }
    if ([arguments containsObject:@"folder-actions"]) {
        // The first-time Move note, Rename first in the menu, the Parent Folder
        // button, Delete Permanently and App Data waiting for a pull (#135, #138).
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSFileManager *fm = NSFileManager.defaultManager;
        [defaults removeObjectForKey:@"WQMoveHintShown"];
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *dir = [documents stringByAppendingPathComponent:@"Actions/Inner"], *file = [dir stringByAppendingPathComponent:@"gone.txt"];
        [fm removeItemAtPath:dir error:nil];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [@"x" writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil];
        WQDirViewController *folder = [[WQDirViewController alloc] initWithPath:dir title:@"Inner"];
        folder.offersParent = YES;
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:folder];
        self.window.rootViewController = nav;
        [self.window makeKeyAndVisible];
        void (^later)(double, dispatch_block_t) = ^(double seconds, dispatch_block_t block) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
        };
        UIAlertAction *(^button)(UIViewController *, NSString *) = ^UIAlertAction *(UIViewController *alert, NSString *title) {
            if (![alert isKindOfClass:UIAlertController.class]) return nil;
            for (UIAlertAction *action in ((UIAlertController *)alert).actions) if ([action.title isEqualToString:WQLocalized(title)]) return action;
            return nil;
        };
        void (^press)(UIAlertAction *) = ^(UIAlertAction *action) {
            void (^handler)(UIAlertAction *) = [action valueForKey:@"handler"];
            [folder dismissViewControllerAnimated:NO completion:^{ handler(action); }];
        };
        NSUInteger (^backups)(void) = ^NSUInteger { return [fm contentsOfDirectoryAtPath:wq_backup_root() error:nil].count; };
        void (^move)(void) = ^{
            ((void (*)(id, SEL, NSArray *, NSArray *))objc_msgSend)(folder, NSSelectorFromString(@"startMove:identities:"), @[file], @[wq_item_identity(file)]);
        };
        later(1.0, ^{
            NSIndexPath *first = [NSIndexPath indexPathForRow:0 inSection:0];
            UIContextMenuConfiguration *config = [folder tableView:folder.tableView contextMenuConfigurationForRowAtIndexPath:first point:CGPointZero];
            UIMenu *(^provider)(NSArray *) = [config valueForKey:@"actionProvider"];
            require([provider(@[]).children.firstObject.title isEqualToString:WQLocalized(@"Rename")], @"rename-is-first");
            move();
            later(1.0, ^{
                require([folder.presentedViewController isKindOfClass:UIAlertController.class], @"move-explains-once");
                [folder dismissViewControllerAnimated:NO completion:nil];
                later(0.5, ^{
                    move();
                    later(0.7, ^{
                        require(!folder.presentedViewController, @"move-says-it-only-once");
                        ((void (*)(id, SEL))objc_msgSend)(folder, NSSelectorFromString(@"cancelMove"));
                        NSUInteger before = backups();
                        id item = [[folder valueForKey:@"_items"] firstObject];
                        ((void (*)(id, SEL, id))objc_msgSend)(folder, NSSelectorFromString(@"confirmDelete:"), item);
                        later(1.0, ^{
                            UIAlertAction *permanent = button(folder.presentedViewController, @"Delete Permanently");
                            require(permanent && button(folder.presentedViewController, @"Delete"), @"delete-offers-both");
                            mark(@"delete-asked");
                            later(3.0, ^{
                                press(permanent);
                                later(1.0, ^{
                                    require([fm fileExistsAtPath:file], @"permanent-delete-asks-again");
                                    UIAlertAction *sure = button(folder.presentedViewController, @"Delete Permanently");
                                    require(sure != nil, @"permanent-delete-question");
                                    mark(@"permanent-asked");
                                    later(3.0, ^{
                                        press(sure);
                                        later(1.5, ^{
                                            require(![fm fileExistsAtPath:file] && backups() == before, @"deleted-without-a-backup");
                                            require(folder.navigationItem.rightBarButtonItems.count == 3, @"parent-button");
                                            UIBarButtonItem *up = folder.navigationItem.rightBarButtonItems.lastObject;
                                            ((void (*)(id, SEL))objc_msgSend)(up.target, up.action);
                                            later(1.2, ^{
                                                WQDirViewController *parent = (WQDirViewController *)nav.topViewController;
                                                require(parent != folder && [[parent valueForKey:@"_path"] isEqualToString:dir.stringByDeletingLastPathComponent], @"parent-opens");
                                                mark(@"parent-shown");
                                                wq_set_load_apps_automatically(NO);
                                                WQDirViewController *data = [[WQDirViewController alloc] initWithPath:@"/private/var/mobile/Containers/Data/Application" title:@"App Data"];
                                                later(2.0, ^{
                                                    [nav pushViewController:data animated:NO];
                                                    later(1.0, ^{
                                                        require([[data valueForKey:@"_error"] isEqualToString:WQLocalized(@"Not loaded yet. Pull down to load.")] &&
                                                                ![[data valueForKey:@"_scanInFlight"] boolValue] && [[data valueForKey:@"_scanGeneration"] unsignedIntegerValue] == 0, @"app-data-waits");
                                                        UITableViewCell *hint = [data.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
                                                        require([((UIListContentConfiguration *)hint.contentConfiguration).text isEqualToString:WQLocalized(@"Not loaded yet. Pull down to load.")], @"app-data-waiting-is-no-error");
                                                        mark(@"app-data-waiting");
                                                        later(2.0, ^{
                                                            ((void (*)(id, SEL))objc_msgSend)(data, NSSelectorFromString(@"userRefresh"));
                                                            require([[data valueForKey:@"_scanGeneration"] unsignedIntegerValue] == 1, @"pull-loads-app-data");
                                                            wq_set_load_apps_automatically(YES);
                                                            mark(@"folder-actions-done");
                                                        });
                                                    });
                                                });
                                            });
                                        });
                                    });
                                });
                            });
                        });
                    });
                });
            });
        });
        return;
    }
    if ([arguments containsObject:@"plist-search"]) {
        // Search in the plist editor: nested matches, and opening one (#126).
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"search.plist"];
        NSMutableArray *list = [NSMutableArray new];
        for (int i = 0; i < 60; i++) [list addObject:[NSString stringWithFormat:@"entry %d", i]];
        list[50] = @"the needle";
        [@{ @"Display": @{ @"Modes": list, @"NeedleCount": @3 }, @"Other": @"text", @"needle": @YES } writeToFile:path atomically:YES];
        WQPlistEditorViewController *editor = [[WQPlistEditorViewController alloc] initWithPath:path readOnly:NO];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[UIViewController new]];
        [nav pushViewController:editor animated:NO];
        self.window.rootViewController = nav;
        [self.window makeKeyAndVisible];
        void (^later)(double, dispatch_block_t) = ^(double seconds, dispatch_block_t block) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
        };
        later(1.0, ^{
            UISearchController *search = editor.navigationItem.searchController;
            search.active = YES;
            later(1.0, ^{
                search.searchBar.text = @"NEEDLE";
                later(1.0, ^{
                    UITableViewController *results = (UITableViewController *)search.searchResultsController;
                    require([results.tableView numberOfRowsInSection:0] == 3 && results.view.window, @"plist-search-finds-nested-matches");
                    mark(@"plist-search-shown");
                    later(3.0, ^{
                        [results tableView:results.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
                        later(1.0, ^{
                            UITableViewController *opened = (UITableViewController *)nav.topViewController;
                            require(opened != editor && [opened.title isEqualToString:@"Modes"], @"plist-search-opens-the-container");
                            require([opened.tableView.indexPathsForVisibleRows containsObject:[NSIndexPath indexPathForRow:50 inSection:0]], @"plist-search-scrolls-to-the-match");
                            mark(@"plist-search-opened");
                            later(3.0, ^{
                                [nav popViewControllerAnimated:NO];
                                later(1.0, ^{
                                    require(search.active && [results.tableView numberOfRowsInSection:0] == 3, @"plist-search-is-kept");
                                    [results tableView:results.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:2 inSection:0]];
                                    later(1.5, ^{
                                        require(nav.topViewController == editor && !search.active, @"plist-search-own-level");
                                        mark(@"plist-search-done");
                                    });
                                });
                            });
                        });
                    });
                });
            });
        });
        return;
    }
    if ([arguments containsObject:@"lock-file"]) {
        // Get Info → Locked: asks, then locks and unlocks (#101).
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *file = [documents stringByAppendingPathComponent:@"config.plist"];
        [@"mine" writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil];
        UITableViewController *info = ((id (*)(id, SEL, id, BOOL, id))objc_msgSend)([NSClassFromString(@"WQInfoViewController") alloc],
            NSSelectorFromString(@"initWithPath:editable:identity:"), file, YES, wq_item_identity(file));
        self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:info];
        [self.window makeKeyAndVisible];
        void (^later)(double, dispatch_block_t) = ^(double seconds, dispatch_block_t block) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
        };
        BOOL (^locked)(void) = ^BOOL { struct stat st; return lstat(file.fileSystemRepresentation, &st) == 0 && (st.st_flags & UF_IMMUTABLE); };
        NSUInteger (^row)(void) = ^NSUInteger {
            return [[info valueForKey:@"_rows"] indexOfObjectPassingTest:^BOOL(NSArray *entry, NSUInteger __unused i, BOOL *__unused stop) {
                return [entry[0] isEqual:WQLocalized(@"Locked")];
            }];
        };
        NSString *(^value)(void) = ^NSString * { return row() == NSNotFound ? nil : [info valueForKey:@"_rows"][row()][1]; };
        void (^tap)(void) = ^{ [info tableView:info.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)row() inSection:0]]; };
        void (^confirm)(void) = ^{
            UIAlertAction *action = ((UIAlertController *)info.presentedViewController).actions.lastObject;
            void (^handler)(UIAlertAction *) = [action valueForKey:@"handler"];
            [info dismissViewControllerAnimated:NO completion:^{ handler(action); }];
        };
        later(1.5, ^{
            require([value() isEqualToString:WQLocalized(@"No")], @"lock-row-says-no");
            tap();
            later(1.5, ^{
                require([info.presentedViewController isKindOfClass:UIAlertController.class] && !locked(), @"lock-asks-first");
                mark(@"lock-asked");
                later(4.0, ^{
                    confirm();
                    later(1.5, ^{
                        require(locked() && [value() isEqualToString:WQLocalized(@"Yes")], @"lock-locks");
                        mark(@"lock-locked");
                        later(4.0, ^{
                            tap();
                            later(1.5, ^{
                                confirm();
                                later(1.5, ^{
                                    require(!locked() && [value() isEqualToString:WQLocalized(@"No")], @"unlock-unlocks");
                                    mark(@"lock-done");
                                });
                            });
                        });
                    });
                });
            });
        });
        return;
    }
    if ([arguments containsObject:@"pictures"]) {
        // Tapping a WebP opens it as a picture, not in the hex viewer, and an
        // animated GIF plays (#129).
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *dir = [documents stringByAppendingPathComponent:@"Pictures"];
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        // 1x1 lossless WebP.
        NSData *webp = [[NSData alloc] initWithBase64EncodedString:@"UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA==" options:0];
        [webp writeToFile:[dir stringByAppendingPathComponent:@"a.webp"] atomically:YES];
        NSMutableData *gif = [NSMutableData new];
        CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)gif, (__bridge CFStringRef)UTTypeGIF.identifier, 3, NULL);
        NSArray *colors = @[UIColor.redColor, UIColor.greenColor, UIColor.blueColor];
        for (UIColor *color in colors) {
            UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(120, 120)];
            UIImage *frame = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) { [color setFill]; [ctx fillRect:CGRectMake(0, 0, 120, 120)]; }];
            NSDictionary *props = @{ (id)kCGImagePropertyGIFDictionary: @{ (id)kCGImagePropertyGIFDelayTime: @0.2 } };
            CGImageDestinationAddImage(dest, frame.CGImage, (__bridge CFDictionaryRef)props);
        }
        require(CGImageDestinationFinalize(dest), @"gif-fixture-written");
        CFRelease(dest);
        [gif writeToFile:[dir stringByAppendingPathComponent:@"b.gif"] atomically:YES];
        WQDirViewController *folder = [[WQDirViewController alloc] initWithPath:dir title:@"Pictures"];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:folder];
        self.window.rootViewController = nav;
        [self.window makeKeyAndVisible];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [folder tableView:folder.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                UIViewController *top = nav.topViewController;
                require([NSStringFromClass(top.class) isEqualToString:@"WQFileViewController"], @"webp-opens-in-file-viewer");
                UIImageView *imageView = [top valueForKey:@"_imageView"];
                require(imageView.image != nil && !imageView.hidden, @"webp-shows-as-picture");
                [nav popViewControllerAnimated:NO];
                [folder tableView:folder.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:1 inSection:0]];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    UIViewController *gifView = nav.topViewController;
                    UIImageView *gifImage = [gifView valueForKey:@"_imageView"];
                    require(gifImage.image.images.count == 3, @"gif-plays-all-frames");
                    require(fabs(gifImage.image.duration - 0.6) < 0.05, @"gif-keeps-its-length");
                    mark(@"pictures-shown");
                });
            });
        });
        return;
    }
    if ([arguments containsObject:@"viewer"]) {
        // Pictures zoom and open in full screen, videos too, and both close in
        // one step (#140).
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *dir = [documents stringByAppendingPathComponent:@"Viewer"];
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
        format.scale = 1;
        UIImage *photo = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(1200, 800) format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            for (int x = 0; x < 12; x++) for (int y = 0; y < 8; y++) {
                [[UIColor colorWithHue:x / 12.0 saturation:0.4 + y / 14.0 brightness:0.9 alpha:1] setFill];
                [ctx fillRect:CGRectMake(x * 100, y * 100, 96, 96)];
            }
        }];
        [UIImagePNGRepresentation(photo) writeToFile:[dir stringByAppendingPathComponent:@"1.png"] atomically:YES];
        // Starts like a JPEG, but isn't one that can be shown.
        NSMutableData *broken = [NSMutableData dataWithBytes:"\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01" length:13];
        [broken increaseLengthBy:64];
        [broken writeToFile:[dir stringByAppendingPathComponent:@"2.jpg"] atomically:YES];
        writeVideo([dir stringByAppendingPathComponent:@"3.mp4"]);
        [NSFileManager.defaultManager copyItemAtPath:[dir stringByAppendingPathComponent:@"3.mp4"]
                                              toPath:[dir stringByAppendingPathComponent:@"4.m4a"] error:nil];
        UITabBarController *tabs = wq_windows_testing_tabs(NO);
        self.window.rootViewController = tabs;
        [self.window makeKeyAndVisible];
        UINavigationController *nav = (UINavigationController *)tabs.selectedViewController;
        WQDirViewController *folder = [[WQDirViewController alloc] initWithPath:dir title:@"Viewer"];
        [nav pushViewController:folder animated:NO];
        void (^later)(double, dispatch_block_t) = ^(double seconds, dispatch_block_t work) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), work);
        };
        void (^open)(NSInteger) = ^(NSInteger row) {
            [folder tableView:folder.tableView didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:0]];
        };
        void (^tell)(id, NSString *) = ^(id target, NSString *name) {
            ((void (*)(id, SEL, id))objc_msgSend)(target, NSSelectorFromString(name), nil);
        };
        later(2.0, ^{
            open(0);
            later(2.0, ^{
                UIViewController *viewer = nav.topViewController;
                require([NSStringFromClass(viewer.class) isEqualToString:@"WQFileViewController"], @"picture-opens");
                UIScrollView *picture = [viewer valueForKey:@"_pictureView"];
                UIImageView *image = [viewer valueForKey:@"_imageView"];
                UIButton *close = [viewer valueForKey:@"_closeButton"];
                require(nav.navigationBarHidden && !close.hidden && !picture.hidden, @"picture-opens-in-full-screen");
                require(self.window.windowScene.statusBarManager.statusBarHidden, @"picture-hides-the-status-bar");
                require(CGSizeEqualToSize(picture.bounds.size, self.window.bounds.size), @"picture-uses-the-whole-screen");
                CGRect shown = [image convertRect:image.bounds toView:self.window];
                require(fabs(CGRectGetWidth(shown) - CGRectGetWidth(self.window.bounds)) < 1 && fabs(CGRectGetMidY(shown) - CGRectGetMidY(self.window.bounds)) < 1,
                        @"picture-fits-and-is-centered");
                require(picture.maximumZoomScale >= 4, @"picture-can-be-zoomed");
                mark(@"viewer-picture");
                later(1.5, ^{
                    ((void (*)(id, SEL, CGPoint))objc_msgSend)(picture, NSSelectorFromString(@"toggleZoomAt:"), CGPointMake(10, 10));
                    later(1.0, ^{
                        require(picture.zoomScale >= 2.5 && picture.contentOffset.x < 1, @"double-tap-zooms-in-there");
                        mark(@"viewer-zoomed");
                        later(1.5, ^{
                            tell(viewer, @"pictureTapped:");
                            later(1.0, ^{
                                require(!nav.navigationBarHidden && close.hidden && !self.window.windowScene.statusBarManager.statusBarHidden, @"tap-shows-the-bars");
                                require([viewer.navigationItem.prompt hasPrefix:@"1.png · "] && CGRectGetHeight(nav.navigationBar.bounds) < 110, @"bars-show-the-name-and-stay-small");
                                require(picture.zoomScale >= 2.5, @"bars-keep-the-zoom");
                                ((void (*)(id, SEL, CGPoint))objc_msgSend)(picture, NSSelectorFromString(@"toggleZoomAt:"), CGPointZero);
                                mark(@"viewer-bars");
                                later(1.5, ^{
                                    require(fabs(picture.zoomScale - 1) < 0.01, @"double-tap-zooms-out");
                                    tell(viewer, @"pictureTapped:");
                                    later(0.5, ^{
                                        require(nav.navigationBarHidden, @"tap-hides-the-bars");
                                        [close sendActionsForControlEvents:UIControlEventTouchUpInside];
                                        later(1.5, ^{
                                            require(nav.topViewController == folder && !nav.navigationBarHidden, @"close-returns-with-the-bar");
                                            open(1);
                                            later(2.0, ^{
                                                UIViewController *text = nav.topViewController;
                                                require(text != folder && !nav.navigationBarHidden && ![[text valueForKey:@"_textView"] isHidden]
                                                        && [[[text valueForKey:@"_textView"] text] length], @"broken-picture-shows-its-bytes-with-bars");
                                                [nav popViewControllerAnimated:NO];
                                                later(1.0, ^{
                                                    open(2);
                                                    later(2.5, ^{
                                                        AVPlayerViewController *player = (AVPlayerViewController *)tabs.presentedViewController;
                                                        require([player isKindOfClass:AVPlayerViewController.class] && nav.topViewController == folder, @"video-opens-in-full-screen");
                                                        require(player.player.currentItem.status == AVPlayerItemStatusReadyToPlay && player.player.error == nil, @"video-plays");
                                                        mark(@"viewer-video");
                                                        later(1.5, ^{
                                                            [player dismissViewControllerAnimated:YES completion:nil];
                                                            later(1.5, ^{
                                                                require(!tabs.presentedViewController && nav.topViewController == folder && !nav.navigationBarHidden, @"video-closes-in-one-step");
                                                                // With the search field active, the video goes over the search.
                                                                UISearchController *search = folder.navigationItem.searchController;
                                                                search.active = YES;
                                                                later(1.5, ^{
                                                                    require(search.active, @"search-is-active");
                                                                    open(2);
                                                                    later(2.5, ^{
                                                                        require([tabs.presentedViewController isKindOfClass:AVPlayerViewController.class] && nav.topViewController == folder, @"video-opens-over-the-search");
                                                                        [tabs.presentedViewController dismissViewControllerAnimated:YES completion:nil];
                                                                        later(1.5, ^{
                                                                            require(search.active && !tabs.presentedViewController, @"search-is-still-there");
                                                                            search.active = NO;
                                                                            later(1.5, ^{
                                                                                open(3);
                                                                                later(2.0, ^{
                                                                                    require([nav.topViewController isKindOfClass:AVPlayerViewController.class] && !nav.navigationBarHidden, @"sound-keeps-its-name");
                                                                                    mark(@"viewer-done");
                                                                                });
                                                                            });
                                                                        });
                                                                    });
                                                                });
                                                            });
                                                        });
                                                    });
                                                });
                                            });
                                        });
                                    });
                                });
                            });
                        });
                    });
                });
            });
        });
        return;
    }
    if ([arguments containsObject:@"apps-list"]) {
        // The Apps list under the theme: clear rows and no line above the
        // first app, for a look.
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"WQClassicDesign"];
        WQScanTask *task = [WQScanTask taskNamed:@"apps"];
        NSUInteger generation = [task beginFresh:YES cancel:^{}];
        NSMutableArray *rows = [NSMutableArray new];
        NSArray *names = @[@"CapCut", @"Spotify", @"Instagram", @"Facebook", @"TikTok", @"InShot", @"WhatsApp", @"Google Maps"];
        for (NSUInteger i = 0; i < names.count; i++)
            [rows addObject:@{@"container": [NSString stringWithFormat:@"/fixture/%lu", (unsigned long)i],
                              @"bundleID": [NSString stringWithFormat:@"com.example.app%lu", (unsigned long)i], @"name": names[i],
                              @"bytes": @((names.count - i) * 900000000ULL), @"sizeKnown": @YES, @"hasAccess": @YES, @"hasIdentity": @YES}];
        [task finish:@{@"rows": rows, @"note": @"", @"complete": @YES} generation:generation];
        WQAppsViewController *apps = [WQAppsViewController new];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:apps];
        nav.navigationBar.prefersLargeTitles = YES;
        self.window.rootViewController = nav;
        [self.window makeKeyAndVisible];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UITableViewCell *first = [apps.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
            require(first != nil && [first.backgroundColor isEqual:UIColor.clearColor], @"apps-rows-clear-under-theme");
            BOOL edgeShown = NO;
            for (UIView *view in first.subviews)
                if (view != first.contentView && !view.hidden && view.frame.size.height <= 1.0 && view.frame.origin.y < 0.5
                    && view.frame.size.width > first.bounds.size.width / 2) edgeShown = YES;
            require(!edgeShown, @"apps-no-line-above-first-row");
            // A running scan changes the header, not the rows, and an icon
            // that arrives must not fade them (the text went lighter and darker).
            NSUInteger running = [task beginFresh:YES cancel:^{}];
            [task progress:@"Measuring 1/9…" fraction:0.1f generation:running];
            [apps.tableView layoutIfNeeded];
            NSArray<UITableViewCell *> *before = apps.tableView.visibleCells;
            [task progress:@"Measuring 2/9…" fraction:0.2f generation:running];
            [apps.tableView layoutIfNeeded];
            NSArray<UITableViewCell *> *after = apps.tableView.visibleCells;
            BOOL sameRows = before.count > 0 && before.count == after.count;
            for (NSUInteger i = 0; sameRows && i < before.count; i++) sameRows = before[i] == after[i];
            require(sameRows, @"apps-scan-progress-keeps-rows");
            NSMutableArray<UIView *> *views = [NSMutableArray arrayWithObject:[apps.tableView headerViewForSection:0]];
            BOOL progressShown = NO;
            while (views.count) {
                UIView *view = views.lastObject;
                [views removeLastObject];
                [views addObjectsFromArray:view.subviews];
                if ([view isKindOfClass:UILabel.class] && [((UILabel *)view).text isEqualToString:@"Measuring 2/9…"]) progressShown = YES;
            }
            require(progressShown, @"apps-scan-progress-updates-header");
            UIListContentConfiguration *stale = [UIListContentConfiguration cellConfiguration];
            stale.text = @"stale";
            after.firstObject.contentConfiguration = stale;
            [NSNotificationCenter.defaultCenter postNotificationName:WQStoreIconsChangedNotification object:nil];
            [apps.tableView layoutIfNeeded];
            UIListContentConfiguration *fresh = (UIListContentConfiguration *)after.firstObject.contentConfiguration;
            require([fresh.text isEqualToString:names[0]], @"apps-icons-redraw-rows");
            BOOL fades = NO;
            [views addObject:apps.tableView];
            while (views.count) {
                UIView *view = views.lastObject;
                [views removeLastObject];
                [views addObjectsFromArray:view.subviews];
                if ([view isKindOfClass:UITableViewCell.class] && view.layer.animationKeys.count) fades = YES;
            }
            NSArray<UITableViewCell *> *redrawn = apps.tableView.visibleCells;
            BOOL inPlace = redrawn.count == after.count;
            for (NSUInteger i = 0; inPlace && i < after.count; i++) inPlace = redrawn[i] == after[i];
            require(!fades && inPlace, @"apps-icons-do-not-fade-rows");
            [task finish:@{@"rows": rows, @"note": @"", @"complete": @YES} generation:running];
            mark(@"apps-list-shown");
        });
        return;
    }
    if ([arguments containsObject:@"compact-list"]) {
        // Compact List and swipe right to rename (issue #127).
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *dir = [documents stringByAppendingPathComponent:@"Compact"];
        [NSFileManager.defaultManager removeItemAtPath:dir error:nil];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [NSFileManager.defaultManager createDirectoryAtPath:[dir stringByAppendingPathComponent:@"a folder"] withIntermediateDirectories:YES attributes:nil error:nil];
        [@"x" writeToFile:[dir stringByAppendingPathComponent:@"b-a-very-long-file-name-that-does-not-fit-on-one-line-of-an-iphone-screen.backup.txt"]
               atomically:YES encoding:NSUTF8StringEncoding error:nil];
        for (int i = 0; i < 30; i++)
            [[NSString stringWithFormat:@"%d", i] writeToFile:[dir stringByAppendingPathComponent:[NSString stringWithFormat:@"file-%02d.txt", i]]
                                                    atomically:YES encoding:NSUTF8StringEncoding error:nil];
        [NSUserDefaults.standardUserDefaults setInteger:0 forKey:@"WQFolderView"];
        WQDirViewController *folder = [[WQDirViewController alloc] initWithPath:dir title:@"Compact"];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:folder];
        self.window.rootViewController = nav;
        [self.window makeKeyAndVisible];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UITableView *table = folder.tableView;
            NSIndexPath *first = [NSIndexPath indexPathForRow:0 inSection:0];
            CGFloat listHeight = [table rectForRowAtIndexPath:first].size.height;
            UISwipeActionsConfiguration *swipe = [folder tableView:table leadingSwipeActionsConfigurationForRowAtIndexPath:first];
            require(swipe.actions.count == 1 && [swipe.actions.firstObject.title isEqualToString:WQLocalized(@"Rename")], @"swipe-right-offers-rename");
            require(!swipe.performsFirstActionWithFullSwipe, @"full-swipe-does-not-rename");
            [NSUserDefaults.standardUserDefaults setInteger:2 forKey:@"WQFolderView"];
            [NSNotificationCenter.defaultCenter postNotificationName:@"WQFolderViewChanged" object:nil];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [table layoutIfNeeded];
                CGFloat compactHeight = [table rectForRowAtIndexPath:first].size.height;
                UITableViewCell *cell = [table cellForRowAtIndexPath:first];
                UIListContentConfiguration *cfg = (UIListContentConfiguration *)cell.contentConfiguration;
                NSLog(@"rows: list %.1f, compact %.1f, font %.1f, margins %.1f, cell %.1f, pref %ld", listHeight, compactHeight,
                      cfg.textProperties.font.pointSize, cfg.directionalLayoutMargins.top, cell.bounds.size.height,
                      (long)[NSUserDefaults.standardUserDefaults integerForKey:@"WQFolderView"]);
                require(compactHeight > 0 && compactHeight < listHeight * 0.6, @"compact-rows-are-much-shorter");
                require(!cfg.secondaryText.length && cell.accessoryView, @"compact-row-is-one-line");
                CGFloat longHeight = [table rectForRowAtIndexPath:[NSIndexPath indexPathForRow:1 inSection:0]].size.height;
                require(fabs(longHeight - compactHeight) < 1, @"long-name-stays-on-one-line");
                require([[table cellForRowAtIndexPath:[NSIndexPath indexPathForRow:3 inSection:0]].accessibilityValue length] > 0, @"file-shows-size");
                mark(@"compact-list-shown");
            });
        });
        return;
    }
    if ([arguments containsObject:@"text-find"]) {
        // Search in the text viewer (issue #126): the toolbar button opens
        // iOS's find bar on the file's text.
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        [NSFileManager.defaultManager createDirectoryAtPath:documents withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *file = [documents stringByAppendingPathComponent:@"game.cfg"];
        NSMutableString *text = [NSMutableString new];
        for (int i = 0; i < 2000; i++) [text appendFormat:@"setting_%d = %d\n", i, i * 3];
        [text appendString:@"max_fps = 120\n"];
        [text writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil];
        UIViewController *viewer = ((id (*)(id, SEL, id))objc_msgSend)([NSClassFromString(@"WQFileViewController") alloc], @selector(initWithPath:), file);
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:viewer];
        self.window.rootViewController = nav;
        [self.window makeKeyAndVisible];
        if (@available(iOS 16.0, *)) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UITextView *textView = [viewer valueForKey:@"_textView"];
            require([textView.text containsString:@"max_fps = 120"], @"text-viewer-loaded");
            require(textView.findInteractionEnabled, @"text-viewer-find-enabled");
            UIBarButtonItem *button = nil;
            for (UIBarButtonItem *item in viewer.navigationItem.rightBarButtonItems)
                if ([item.accessibilityLabel isEqualToString:WQLocalized(@"Find")]) button = item;
            require(button != nil, @"text-viewer-find-button");
            ((void (*)(id, SEL, id))objc_msgSend)(viewer, button.action, button);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                require(textView.findInteraction.isFindNavigatorVisible, @"text-viewer-find-bar-shown");
                textView.findInteraction.searchText = @"max_fps";
                mark(@"text-find-shown");
            });
        });
        return;
    }
    if ([arguments containsObject:@"bottom-bar"]) {
        // A start screen that lost its bottom bar gets it back (#128); a folder keeps it hidden.
        UITabBarController *tabs = wq_windows_testing_tabs(NO);
        self.window.rootViewController = tabs;
        [self.window makeKeyAndVisible];
        NSString *(^problem)(void) = ^{ return ((NSString *(*)(id, SEL))objc_msgSend)(tabs, NSSelectorFromString(@"wq_barProblem")); };
        NSUInteger (^logged)(void) = ^{ return [wq_log_text() componentsSeparatedByString:@"bottom bar: missing"].count - 1; };
        NSArray<dispatch_block_t> *ways = @[
            ^{ tabs.tabBar.hidden = YES; },
            ^{ tabs.tabBar.alpha = 0; },
            ^{ tabs.tabBar.frame = CGRectOffset(tabs.tabBar.frame, 0, 400); },
            ^{ if (@available(iOS 18.0, *)) [tabs setTabBarHidden:YES animated:NO]; else tabs.tabBar.hidden = YES; },
        ];
        __block void (^next)(NSUInteger) = nil;
        void (^later)(double, dispatch_block_t) = ^(double seconds, dispatch_block_t work) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), work);
        };
        next = ^(NSUInteger i) {
            if (i == ways.count) {
                UINavigationController *nav = (UINavigationController *)tabs.selectedViewController;
                NSUInteger before = logged();
                [nav pushViewController:[[WQDirViewController alloc] initWithPath:NSHomeDirectory() title:@"Folder"] animated:YES];
                later(2.5, ^{
                    require(problem() != nil && logged() == before, @"folder-keeps-bar-hidden");
                    [nav popViewControllerAnimated:YES];
                    later(2.5, ^{
                        require(problem() == nil && logged() == before, @"bar-back-without-repair");
                        mark(@"bottom-bar-passed");
                        next = nil;
                    });
                });
                return;
            }
            NSUInteger before = logged();
            ways[i]();
            require(problem() != nil, [NSString stringWithFormat:@"bar-gone-%lu", (unsigned long)i]);
            tabs.selectedIndex = (i + 1) % 4;
            if (!problem()) ways[i]();   // the switch itself may bring it back
            // The tab's own "shown" can come late and starts the check's wait
            // again, so this waits for the bar, up to 6 s.
            __block NSUInteger looks = 0;
            [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
                if (problem() && ++looks < 24) return;
                [timer invalidate];
                require(problem() == nil, [NSString stringWithFormat:@"bar-restored-%lu", (unsigned long)i]);
                require(logged() == before + 1, [NSString stringWithFormat:@"repair-logged-%lu", (unsigned long)i]);
                next(i + 1);
            }];
        };
        later(2.0, ^{
            require(problem() == nil && logged() == 0, @"bar-shown-at-start");
            next(0);
        });
        return;
    }
    if ([arguments containsObject:@"names"]) {
        // Names for backups (#139) and Favorites (#136), through the real prompts.
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *app = [wq_app_backup_root() stringByAppendingPathComponent:@"com.example.named"];
        NSString *stamp = @"2026-12-01 10.00.00", *backup = [app stringByAppendingPathComponent:stamp];
        [fm removeItemAtPath:app error:nil];
        [fm createDirectoryAtPath:[backup stringByAppendingPathComponent:@"Documents"] withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *manifestPath = [backup stringByAppendingPathComponent:@".wqbackup.plist"];
        NSDictionary *manifest = @{ @"Complete": @YES, @"Format": @1, @"BundleID": @"com.example.named", @"Sequence": @1,
                                    @"Created": [NSDate dateWithTimeIntervalSinceReferenceDate:1000], @"Parts": @[@"Documents"], @"Reason": @"" };
        [manifest writeToFile:manifestPath atomically:YES];
        [NSUserDefaults.standardUserDefaults setObject:@[@{ @"path": backup, @"title": @"A very long folder name", @"readOnly": @NO }] forKey:@"WQFavorites"];
        WQDirViewController *folder = [[WQDirViewController alloc] initWithPath:app title:@"Backups"];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:folder];
        self.window.rootViewController = nav;
        [self.window makeKeyAndVisible];
        void (^later)(double, dispatch_block_t) = ^(double seconds, dispatch_block_t work) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), work);
        };
        UIListContentConfiguration *(^row)(UITableViewController *) = ^(UITableViewController *screen) {
            return (UIListContentConfiguration *)[screen.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]].contentConfiguration;
        };
        // Types into the prompt in front and taps Rename.
        void (^answer)(UIViewController *, NSString *) = ^(UIViewController *host, NSString *text) {
            UIAlertController *prompt = (UIAlertController *)host.presentedViewController;
            require([prompt isKindOfClass:UIAlertController.class] && prompt.textFields.count == 1, @"asks-for-a-name");
            prompt.textFields.firstObject.text = text;
            void (^handler)(UIAlertAction *) = [prompt.actions.lastObject valueForKey:@"handler"];
            [host dismissViewControllerAnimated:NO completion:^{ handler(prompt.actions.lastObject); }];
        };
        later(1.5, ^{
            require([row(folder).text isEqualToString:stamp], @"unnamed-backup-shows-date");
            require(wq_app_backup_can_be_named(backup) && !wq_app_backup_can_be_named(app), @"only-backups-get-names");
            wq_prompt_backup_name(folder, backup, ^{ ((void (*)(id, SEL))objc_msgSend)(folder, NSSelectorFromString(@"reload")); });
            later(1.0, ^{
                answer(folder, @" Work account ");
                later(1.5, ^{
                    require([row(folder).text isEqualToString:@"Work account"] && [row(folder).secondaryText containsString:stamp], @"backup-shows-name-and-date");
                    NSMutableDictionary *saved = [[NSDictionary dictionaryWithContentsOfFile:manifestPath] mutableCopy];
                    require([saved[@"Name"] isEqual:@"Work account"], @"name-in-manifest");
                    [saved removeObjectForKey:@"Name"];
                    require([saved isEqualToDictionary:manifest] && [fm fileExistsAtPath:backup], @"rest-of-backup-unchanged");
                    mark(@"backup-named");
                    later(3.0, ^{
                        wq_prompt_backup_name(folder, backup, ^{ ((void (*)(id, SEL))objc_msgSend)(folder, NSSelectorFromString(@"reload")); });
                        later(1.0, ^{
                            answer(folder, @"");
                            later(1.5, ^{
                                require([row(folder).text isEqualToString:stamp], @"empty-name-shows-date-again");
                                UITableViewController *favorites = [NSClassFromString(@"WQFavoritesViewController") new];
                                [nav pushViewController:favorites animated:NO];
                                later(1.0, ^{
                                    require([row(favorites).text isEqualToString:@"A very long folder name"], @"favorite-shows-folder-name");
                                    UIContextMenuConfiguration *menu = [favorites tableView:favorites.tableView
                                        contextMenuConfigurationForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0] point:CGPointZero];
                                    UIMenu *(^provider)(NSArray *) = [menu valueForKey:@"actionProvider"];
                                    UIAction *rename = (UIAction *)provider(@[]).children.firstObject;
                                    require([rename.title isEqualToString:WQLocalized(@"Rename")], @"favorite-menu-has-rename");
                                    ((void (^)(UIAction *))[rename valueForKey:@"handler"])(rename);
                                    later(1.0, ^{
                                        answer(favorites, @"Saves");
                                        later(1.0, ^{
                                            require([row(favorites).text isEqualToString:@"Saves"] && [row(favorites).secondaryText isEqualToString:backup], @"favorite-shows-its-name");
                                            NSDictionary *entry = [NSUserDefaults.standardUserDefaults arrayForKey:@"WQFavorites"].firstObject;
                                            require([entry[@"title"] isEqual:@"A very long folder name"], @"original-title-kept");
                                            mark(@"favorite-named");
                                        });
                                    });
                                });
                            });
                        });
                    });
                });
            });
        });
        return;
    }
    if ([arguments containsObject:@"minimal-home"]) {
        // For the screenshot: Home in Minimal with Favorites as rows (issue #123).
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSMutableArray *favorites = [NSMutableArray new];
        for (NSString *name in @[@"AirDrop", @"Downloads", @"Projects"]) {
            NSString *dir = [documents stringByAppendingPathComponent:name];
            [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            [favorites addObject:@{ @"path": dir, @"title": name, @"readOnly": @NO }];
        }
        [NSUserDefaults.standardUserDefaults setObject:favorites forKey:@"WQFavorites"];
        [NSUserDefaults.standardUserDefaults setInteger:2 forKey:@"WQHomeLayout"];
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"WQFavoritesOnTop"];
        [NSUserDefaults.standardUserDefaults removeObjectForKey:WQWindowsDefaultsKey];
        self.tabs = wq_windows_testing_tabs(NO);
        self.window.rootViewController = self.tabs;
        [self.window makeKeyAndVisible];
        after(1.5, ^{
            [NSUserDefaults.standardUserDefaults removeObjectForKey:@"WQHomeLayout"];
            [NSUserDefaults.standardUserDefaults removeObjectForKey:@"WQFavorites"];
            [NSUserDefaults.standardUserDefaults removeObjectForKey:@"WQFavoritesOnTop"];
            mark(@"minimal-home-shown");
        });
        return;
    }
    (void)wq_scan_queue();
    wq_cache_custom_target_add(@"com.example.fixture", @"Fixture", @"/fixture", @"Library/Fixture", NO, YES);
    // The app's own entry point installs this; the fixture has its own main.
    wq_scan_lifecycle_install(NULL);
    self.appsTask = [WQScanTask taskNamed:@"apps"];
    self.cleanTask = [WQScanTask taskNamed:@"clean"];
    BOOL recovery = [NSProcessInfo.processInfo.arguments containsObject:@"recover"];
    if (recovery) {
        require(self.cleanTask.interrupted, @"interrupted-job-found-after-termination");
        require(self.cleanTask.result != nil, @"previous-result-survived-termination");
        NSString *identifier = self.cleanTask.identifier;
        self.cleanGeneration = [self.cleanTask beginFresh:NO cancel:^{}];
        require([identifier isEqual:self.cleanTask.identifier], @"same-job-resumed");
    } else {
        self.appsGeneration = [self.appsTask beginFresh:YES cancel:^{}];
        self.cleanGeneration = [self.cleanTask beginFresh:YES cancel:^{}];
    }
    self.tabs = [UITabBarController new];
    self.tabs.viewControllers = @[[[UINavigationController alloc] initWithRootViewController:[UIViewController new]],
        [[UINavigationController alloc] initWithRootViewController:[[WQAppsViewController alloc] initRestoringBundleID:@"com.example.fixture"]],
        [[UINavigationController alloc] initWithRootViewController:[WQCacheCleanerViewController new]],
        [[UINavigationController alloc] initWithRootViewController:[UIViewController new]]];
    self.window.rootViewController = self.tabs;
    [self.window makeKeyAndVisible];
    __weak TestScene *weakSelf = self;
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *__unused note) {
        TestScene *self = weakSelf;
        if (!self.waitingForBackground) return;
        require(self.cleanTask.paused && self.cleanTask.running, @"background-pauses-without-cancelling");
        mark(@"background-paused");
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *__unused note) {
        TestScene *self = weakSelf;
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (!self.waitingForBackground || ![NSFileManager.defaultManager fileExistsAtPath:[documents stringByAppendingPathComponent:@"background-paused"]]) return;
        require(!self.cleanTask.paused && self.cleanTask.running, @"foreground-keeps-same-job");
        self.waitingForBackground = NO;
        [self.cleanTask finish:result() generation:self.cleanGeneration];
        [self.cleanTask beginFresh:YES cancel:^{}];
        mark(@"ready-to-terminate");
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (recovery) {
            [self.cleanTask finish:result() generation:self.cleanGeneration];
            self.tabs.selectedIndex = 2;
            WQCacheCleanerViewController *clean = (id)((UINavigationController *)self.tabs.selectedViewController).topViewController;
            [clean loadViewIfNeeded];
            require([[clean valueForKey:@"items"] count] == 2, @"recovered-result-displayed");
            mark(@"recovery-passed");
        } else [self checkIOYield];
    });
}
- (void)checkIOYield
{
    NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:@"yield-fixture"];
    [NSFileManager.defaultManager removeItemAtPath:base error:nil];
    // Sizes count space on disk (#110): the expectation is what the files
    // take, as the filesystem reports it, not their 20 bytes of content.
    unsigned long long expected = 0;
    for (int i = 0; i < 20; i++) {
        NSString *dir = [base stringByAppendingPathComponent:[NSString stringWithFormat:@"%d", i]];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *file = [dir stringByAppendingPathComponent:@"file"];
        [@"x" writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil];
        struct stat st;
        if (lstat(file.fileSystemRepresentation, &st) == 0) expected += (unsigned long long)st.st_blocks * 512;
    }
    dispatch_async(wq_scan_queue(), ^{
        __block NSUInteger steps = 0;
        __block BOOL foregroundRan = NO, yielded = NO;
        unsigned long long bytes = 0;
        WQMeasureResult measured = wq_measure_tree_resumable(base, @"ui-fixture", NSUUID.UUID.UUIDString, nil, &bytes, ^(void (^work)(void)) {
            wq_scan_read(^{
                steps++;
                if (steps > 2 && foregroundRan) yielded = YES;
                work();
            });
            if (steps == 2) dispatch_async(wq_io(), ^{ foregroundRan = YES; });
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            if (bytes != expected) NSLog(@"measured %llu bytes, expected %llu", bytes, expected);
            require(measured == WQMeasureResultKnown && bytes == expected, @"real-resumable-measurement-finishes");
            require(yielded, @"foreground-io-runs-between-scan-directories");
            [self switchTab:0];
        });
    });
}
- (void)switchTab:(NSUInteger)step
{
    if (step < 12) {
        self.tabs.selectedIndex = step % 4;
        require(self.appsTask.running && self.cleanTask.running, @"tab-switch-keeps-tasks-running");
        require(self.appsTask.generation == self.appsGeneration && self.cleanTask.generation == self.cleanGeneration, @"tab-switch-does-not-restart");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self switchTab:step + 1]; });
        return;
    }
    WQAppsViewController *apps = (id)((UINavigationController *)self.tabs.viewControllers[1]).topViewController;
    // During a transition a covered controller can still be in the window.
    // Keep that state until the asynchronous backup refresh has also completed.
    [self.window addSubview:apps.view];
    require(apps.view.window != nil && self.tabs.selectedIndex != 1, @"covered-apps-still-attached-to-window");
    [self.appsTask finish:result() generation:self.appsGeneration];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        require(![[apps valueForKey:@"refreshingBackups"] boolValue], @"backup-refresh-completed-before-visibility-check");
        require([[apps valueForKey:@"restoreBundleID"] isEqual:@"com.example.fixture"], @"covered-apps-retains-pending-restore");
        [apps.view removeFromSuperview];
        [self checkRebuiltScreen];
    });
}
- (void)checkRebuiltScreen
{
    [self.cleanTask finish:result() generation:self.cleanGeneration];
    // Rebuild a screen: it must render saved results without starting a worker.
    WQCacheCleanerViewController *replacement = [WQCacheCleanerViewController new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:replacement];
    self.tabs.viewControllers = @[nav];
    self.tabs.selectedIndex = 0;
    [replacement loadViewIfNeeded];
    require(!self.cleanTask.running && self.cleanTask.generation == self.cleanGeneration, @"rebuilt-screen-does-not-rescan");
    require([[replacement valueForKey:@"items"] count] == 2, @"rebuilt-screen-renders-results");
    require(replacement.navigationItem.prompt.length > 0, @"result-timestamp-visible");
    // A clean scan's empty note doesn't blank the selection summary.
    require([replacement valueForKey:@"status"] == nil, @"empty-note-keeps-summary");
    // Select Automatically off takes back the automatic selection, on this
    // screen and on a second Cleaner (review of build 142).
    WQCacheCleanerViewController *second = [WQCacheCleanerViewController new];
    [second loadViewIfNeeded];
    [second viewWillAppear:NO];
    id custom = nil;
    for (id it in [replacement valueForKey:@"items"]) if ([it valueForKey:@"customRelative"]) custom = it;
    [custom setValue:@YES forKey:@"selected"];
    require(custom && [[custom valueForKey:@"customAutoSelect"] boolValue], @"custom-target-auto-selected");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [replacement performSelector:NSSelectorFromString(@"toggleAutoSelect:") withObject:custom];
    NSArray *selected = [replacement performSelector:NSSelectorFromString(@"selectedItems")];
#pragma clang diagnostic pop
    require(![[custom valueForKey:@"selected"] boolValue] && ![[custom valueForKey:@"customAutoSelect"] boolValue]
            && ![selected containsObject:custom], @"auto-select-off-unselects");
    id other = nil;
    for (id it in [second valueForKey:@"items"]) if ([it valueForKey:@"customRelative"]) other = it;
    require(!other || ![[other valueForKey:@"customAutoSelect"] boolValue], @"auto-select-off-reaches-other-cleaner");
    // Removed from Files: the row goes at once, and a restored result
    // doesn't bring it back (review de650ed).
    wq_cache_custom_target_remove(@"com.example.fixture", @"Library/Fixture");
    require([[replacement valueForKey:@"items"] count] == 1, @"removed-custom-target-leaves-screen");
    WQCacheCleanerViewController *fresh = [WQCacheCleanerViewController new];
    [fresh loadViewIfNeeded];
    [fresh viewWillAppear:NO];
    require([[fresh valueForKey:@"items"] count] == 1, @"removed-custom-target-not-restored");
    wq_cache_custom_target_add(@"com.example.fixture", @"Fixture", @"/fixture", @"Library/Fixture", NO, YES);
    require([[replacement valueForKey:@"items"] count] == 1, @"re-added-target-waits-for-a-scan");
    self.cleanGeneration = [self.cleanTask beginFresh:YES cancel:^{}];
    NSString *identifier = self.cleanTask.identifier;
    [self.cleanTask pause];
    require(self.cleanTask.userPaused && !self.cleanTask.running, @"explicit-pause-keeps-job");
    require([replacement.navigationItem.rightBarButtonItems.firstObject.title isEqual:@"Resume Scan"], @"resume-control-visible");
    self.cleanGeneration = [self.cleanTask beginFresh:NO cancel:^{}];
    require([identifier isEqual:self.cleanTask.identifier], @"explicit-resume-keeps-checkpoints");
    self.waitingForBackground = YES;
    mark(@"ready-for-background");
}

// Windows (#121): the real tabs and Home screens, folders in the app's own
// Documents. First launch: open, stack, switch and close windows through the
// Windows button and switcher. Relaunch: the window in front comes back,
// cut where a folder is gone.
static void after(double seconds, dispatch_block_t block)
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}
static WQWindowList *savedWindows(void)
{
    return [[WQWindowList alloc] initWithSaved:[NSUserDefaults.standardUserDefaults objectForKey:WQWindowsDefaultsKey]];
}
static NSArray<NSString *> *folderTitles(UITabBarController *tabs)
{
    NSMutableArray *titles = [NSMutableArray new];
    for (UIViewController *vc in ((UINavigationController *)tabs.viewControllers.firstObject).viewControllers)
        if ([vc isKindOfClass:WQDirViewController.class]) [titles addObject:vc.title ?: @""];
    return titles;
}
static UIBarButtonItem *windowsButtonOn(UIViewController *top)
{
    for (UIBarButtonItem *item in [top.navigationItem.leftBarButtonItems ?: @[] arrayByAddingObjectsFromArray:top.navigationItem.rightBarButtonItems ?: @[]])
        if ([item.accessibilityLabel isEqualToString:@"Windows"]) return item;
    return nil;
}
static UIBarButtonItem *windowsButton(UITabBarController *tabs)
{
    return windowsButtonOn(((UINavigationController *)tabs.selectedViewController).topViewController);
}
// A tap on a tab: selected, and the window told.
static void selectTab(UITabBarController *tabs, NSUInteger index)
{
    tabs.selectedIndex = index;
    [tabs.delegate tabBarController:tabs didSelectViewController:tabs.selectedViewController];
}
static UICollectionViewController *openSwitcher(UITabBarController *tabs)
{
    UIBarButtonItem *button = windowsButton(tabs);
    require(button != nil, @"windows-button-shown");
    [UIApplication.sharedApplication sendAction:button.action to:button.target from:button forEvent:nil];
    return nil;
}
static UICollectionViewController *shownSwitcher(UITabBarController *tabs)
{
    UINavigationController *sheet = (UINavigationController *)tabs.presentedViewController;
    require([sheet isKindOfClass:UINavigationController.class] && [sheet.topViewController isKindOfClass:UICollectionViewController.class], @"switcher-presented");
    UICollectionViewController *switcher = (UICollectionViewController *)sheet.topViewController;
    [switcher.collectionView layoutIfNeeded];
    return switcher;
}

- (void)runWindowsTest:(BOOL)relaunch
{
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *a = [documents stringByAppendingPathComponent:@"WindowA"], *inner = [a stringByAppendingPathComponent:@"Inner"];
    NSString *b = [documents stringByAppendingPathComponent:@"WindowB"];
    if (!relaunch) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:WQWindowsDefaultsKey];
        // Upgraded from a build before windows: only the last folder is saved.
        [NSUserDefaults.standardUserDefaults setObject:@{ @"path": b, @"title": @"Legacy", @"readOnly": @NO } forKey:@"WQLastFolder"];
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"WQRestoreWindows"];   // Settings → Restore Windows
        for (NSString *dir in @[inner, b]) [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    self.tabs = wq_windows_testing_tabs(relaunch);
    self.window.rootViewController = self.tabs;
    [self.window makeKeyAndVisible];
    UITabBarController *tabs = self.tabs;
    if (relaunch) {
        after(0.8, ^{
            require(folderTitles(tabs).count == 0 && [[savedWindows().currentWindow.folders valueForKey:@"path"] isEqual:(@[a, inner])],
                    @"launch-keeps-saved-folders-until-reopen");
            // Gone since: the window comes back up to its parent.
            [NSFileManager.defaultManager removeItemAtPath:inner error:nil];
            UIViewController *home = ((UINavigationController *)tabs.viewControllers.firstObject).viewControllers.firstObject;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [home performSelector:NSSelectorFromString(@"reopenLastFolder")];
#pragma clang diagnostic pop
            after(1.5, ^{
                require([folderTitles(tabs) isEqual:(@[@"WindowA"])], @"relaunch-restores-window-up-to-missing-folder");
                WQWindowList *saved = savedWindows();
                require(saved.windows.count == 2 && saved.current == 1 && [[saved.currentWindow.folders valueForKey:@"path"] isEqual:(@[a])],
                        @"relaunch-keeps-windows");
                openSwitcher(tabs);
                after(1.0, ^{
                    // Home was last shown before the relaunch: its card still has its picture, in the card's shape.
                    UICollectionViewController *switcher = shownSwitcher(tabs);
                    UIImageView *preview = [[switcher.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]] valueForKey:@"preview"];
                    require(preview.image && preview.contentMode == UIViewContentModeScaleAspectFill, @"card-picture-survives-relaunch");
                    require(fabs(preview.bounds.size.height - preview.bounds.size.width * 1.3) < 1.5 && preview.bounds.size.width > 50, @"card-shape");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                    [switcher performSelector:NSSelectorFromString(@"newWindow")];
#pragma clang diagnostic pop
                    after(1.2, ^{
                        // + copies the window in front.
                        WQWindowList *copied = savedWindows();
                        require(copied.windows.count == 3 && copied.current == 2 && [[copied.currentWindow.folders valueForKey:@"path"] isEqual:(@[a])]
                                && [folderTitles(tabs) isEqual:(@[@"WindowA"])], @"new-window-copies-front");
                        openSwitcher(tabs);
                        after(1.0, ^{
                            UICollectionViewController *again = shownSwitcher(tabs);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                            [again performSelector:NSSelectorFromString(@"closeOthers")];
#pragma clang diagnostic pop
                            require(savedWindows().windows.count == 1, @"close-others");
                            [again.collectionView layoutIfNeeded];   // the cards after the reload
                            UICollectionViewCell *cell = [again.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
                            [(UIButton *)[cell valueForKey:@"closeButton"] sendActionsForControlEvents:UIControlEventTouchUpInside];
                            after(1.2, ^{
                                // The last one closed: a new window at Home, and the switcher is gone.
                                require(!tabs.presentedViewController, @"closing-last-window-closes-switcher");
                                require(savedWindows().windows.count == 1 && savedWindows().currentWindow.folders.count == 0, @"closing-last-window-leaves-new-one");
                                require(folderTitles(tabs).count == 0, @"closing-last-window-shows-home");
                                // Tools → Apps: this window's Apps tab, kept with the window.
                                UINavigationController *window = tabs.viewControllers.firstObject;
                                ((void (*)(id, SEL, NSInteger))objc_msgSend)(window.viewControllers.firstObject, NSSelectorFromString(@"openTab:"), 1);
                                after(1.0, ^{
                                    UINavigationController *apps = (UINavigationController *)tabs.selectedViewController;
                                    require(tabs.selectedIndex == 1 && tabs.viewControllers.firstObject == window
                                            && [NSStringFromClass(apps.topViewController.class) isEqualToString:@"WQAppsViewController"]
                                            && windowsButtonOn(apps.topViewController) != nil, @"tools-apps-opens-window-apps-tab");
                                    require(savedWindows().currentWindow.tab == 1 && savedWindows().currentWindow.folders.count == 0, @"apps-tab-saved-with-window");
                                    // + copies it, on its Apps tab.
                                    openSwitcher(tabs);
                                    after(1.0, ^{
                                        UICollectionViewController *switcher = shownSwitcher(tabs);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                                        [switcher performSelector:NSSelectorFromString(@"newWindow")];
#pragma clang diagnostic pop
                                        after(1.2, ^{
                                            UINavigationController *copy = tabs.viewControllers.firstObject;
                                            require(copy != window && savedWindows().windows.count == 2 && tabs.selectedIndex == 1
                                                    && tabs.selectedViewController != apps && savedWindows().currentWindow.tab == 1, @"new-window-copies-apps");
                                            // The Clean tab is this window's: its card shows it, and + copies it
                                            // with the folder opened there; the window it came from keeps its own.
                                            selectTab(tabs, 2);
                                            UINavigationController *cleanNav = (UINavigationController *)tabs.selectedViewController;
                                            [cleanNav pushViewController:[[WQDirViewController alloc] initWithPath:b title:@"WhatsApp"] animated:NO];
                                            after(0.8, ^{
                                                openSwitcher(tabs);
                                                after(1.0, ^{
                                                    UICollectionViewController *fromClean = shownSwitcher(tabs);
                                                    UICollectionViewCell *card = [fromClean.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:1 inSection:0]];
                                                    require([[[card valueForKey:@"titleLabel"] text] isEqualToString:@"WhatsApp"], @"card-shows-clean-tab");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                                                    [fromClean performSelector:NSSelectorFromString(@"newWindow")];
#pragma clang diagnostic pop
                                                    after(1.2, ^{
                                                        UINavigationController *cleanCopy = (UINavigationController *)tabs.selectedViewController;
                                                        WQWindowList *saved = savedWindows();
                                                        require(tabs.selectedIndex == 2 && cleanCopy != cleanNav && saved.windows.count == 3
                                                                && [cleanCopy.topViewController.title isEqualToString:@"WhatsApp"]
                                                                && saved.currentWindow.tab == 2 && [[saved.currentWindow foldersForTab:2] valueForKey:@"path"] != nil
                                                                && [[[saved.currentWindow foldersForTab:2] valueForKey:@"path"] isEqual:(@[b])], @"new-window-copies-clean-tab");
                                                        // Back to the cleaner in the copy: the source still shows WhatsApp.
                                                        [cleanCopy popToRootViewControllerAnimated:NO];
                                                        after(0.8, ^{
                                                            WQWindowList *now = savedWindows();
                                                            WQWindowRecord *source = now.windows[now.current - 1];
                                                            require([now.currentWindow foldersForTab:2].count == 0 && [[now.currentWindow.frontEntry objectForKey:@"screen"] isEqualToString:@"clean"]
                                                                    && [[[source foldersForTab:2] valueForKey:@"path"] isEqual:(@[b])] && cleanNav.viewControllers.count == 2,
                                                                    @"copy-and-source-apart");
                                                            // A built-in place is saved by its key (review of build 142, A2).
                                                            wq_open_in_new_window(tabs.selectedViewController, wq_app_backup_root(), WQLocalized(@"App Backups"), NO);
                                                            require([savedWindows().currentWindow.folders.firstObject[@"titleKey"] isEqualToString:@"App Backups"],
                                                                    @"built-in place saved by its key");
                                                            // Issue #123 and Minimal's Favorites: rows like Containers, and
                                                            // a move in the list's Edit mode changes the saved order and Home.
                                                            NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
                                                            [defaults setObject:@[@{ @"path": a, @"title": @"FavA", @"readOnly": @NO },
                                                                                  @{ @"path": b, @"title": @"FavB", @"readOnly": @NO }] forKey:@"WQFavorites"];
                                                            [defaults setInteger:2 forKey:@"WQHomeLayout"];   // Minimal
                                                            selectTab(tabs, 0);
                                                            UINavigationController *homeNav = (UINavigationController *)tabs.selectedViewController;
                                                            [homeNav popToRootViewControllerAnimated:NO];
                                                            UIViewController *home = homeNav.viewControllers.firstObject;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                                                            [home performSelector:NSSelectorFromString(@"refreshHomeLayout")];
                                                            [home performSelector:NSSelectorFromString(@"rebuildFavorites")];
#pragma clang diagnostic pop
                                                            NSArray *(^rowTitles)(void) = ^NSArray * {
                                                                UIStackView *list = [home valueForKey:@"_favoritesList"];
                                                                NSMutableArray *titles = [NSMutableArray new];
                                                                for (UIView *row in list.arrangedSubviews)
                                                                    if ([row.accessibilityIdentifier isEqualToString:@"favorite-row"])
                                                                        [titles addObject:((UILabel *)[row valueForKey:@"titleLabel"]).text ?: @""];
                                                                return titles;
                                                            };
                                                            UIView *rail = [home valueForKey:@"_favoritesRail"];
                                                            require([rowTitles() isEqual:(@[@"FavA", @"FavB"])] && rail.hidden, @"minimal-favorites-are-rows");
                                                            UITableViewController *list = [NSClassFromString(@"WQFavoritesViewController") new];
                                                            [list setValue:@YES forKey:@"startsEditing"];
                                                            [homeNav pushViewController:list animated:NO];
                                                            after(0.6, ^{
                                                                require(list.isEditing, @"edit-order-opens-editing");
                                                                [list.tableView.dataSource tableView:list.tableView
                                                                                  moveRowAtIndexPath:[NSIndexPath indexPathForRow:1 inSection:0]
                                                                                         toIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
                                                                require([[[defaults arrayForKey:@"WQFavorites"] valueForKey:@"title"] isEqual:(@[@"FavB", @"FavA"])],
                                                                        @"favorites-order-saved");
                                                                [homeNav popToRootViewControllerAnimated:NO];
                                                                after(0.6, ^{
                                                                    require([rowTitles() isEqual:(@[@"FavB", @"FavA"])], @"home-follows-favorites-order");
                                                                    [defaults removeObjectForKey:@"WQHomeLayout"];
                                                                    [defaults removeObjectForKey:@"WQFavorites"];
                                                                    mark(@"windows-passed");
                                                                });
                                                            });
                                                        });
                                                    });
                                                });
                                            });
                                        });
                                    });
                                });
                            });
                        });
                    });
                });
            });
        });
        return;
    }
    after(0.8, ^{
        UINavigationController *first = tabs.viewControllers.firstObject;
        require(savedWindows().windows.count == 1 && windowsButton(tabs) != nil, @"windows-start-with-one");
        require([folderTitles(tabs) isEqual:(@[@"Legacy"])] && [[savedWindows().currentWindow.folders valueForKey:@"path"] isEqual:(@[b])],
                @"upgrade-keeps-last-folder");
        wq_open_in_new_window(first.topViewController, a, @"WindowA", NO);
        UINavigationController *windowA = tabs.viewControllers.firstObject;
        WQWindowList *saved = savedWindows();
        require(windowA != first && [folderTitles(tabs) isEqual:(@[@"WindowA"])] && saved.windows.count == 2 && saved.current == 1,
                @"open-in-new-window");
        [windowA pushViewController:[[WQDirViewController alloc] initWithPath:inner title:@"Inner"] animated:NO];
        after(0.8, ^{
            require([[savedWindows().currentWindow.folders valueForKey:@"path"] isEqual:(@[a, inner])], @"window-stack-saved");
            wq_open_in_new_window(windowA.topViewController, b, @"WindowB", NO);
            require(savedWindows().windows.count == 3 && savedWindows().current == 2, @"third-window-after-current");
            after(0.8, ^{
                openSwitcher(tabs);
                after(1.0, ^{
                    require([shownSwitcher(tabs).collectionView numberOfItemsInSection:0] == 3, @"switcher-lists-windows");
                    mark(@"switcher-shown");   // the runner takes a screenshot
                });
                after(3.5, ^{
                    UICollectionViewController *switcher = shownSwitcher(tabs);
                    UICollectionViewCell *cell = [switcher.collectionView cellForItemAtIndexPath:[NSIndexPath indexPathForItem:2 inSection:0]];
                    UIButton *close = [cell valueForKey:@"closeButton"];
                    [close sendActionsForControlEvents:UIControlEventTouchUpInside];
                    require(savedWindows().windows.count == 2 && [switcher.collectionView numberOfItemsInSection:0] == 2, @"close-window");
                    require(tabs.viewControllers.firstObject == windowA && [folderTitles(tabs) isEqual:(@[@"WindowA", @"Inner"])],
                            @"closing-front-window-brings-previous");
                    [switcher.collectionView.delegate collectionView:switcher.collectionView didSelectItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
                    after(1.2, ^{
                        require(!tabs.presentedViewController && tabs.viewControllers.firstObject == first && savedWindows().current == 0,
                                @"switch-to-kept-window");
                        openSwitcher(tabs);
                        after(1.0, ^{
                            UICollectionViewController *again = shownSwitcher(tabs);
                            [again.collectionView.delegate collectionView:again.collectionView didSelectItemAtIndexPath:[NSIndexPath indexPathForItem:1 inSection:0]];
                            after(1.2, ^{
                                require(tabs.viewControllers.firstObject == windowA && savedWindows().current == 1, @"switch-back-keeps-stack");
                                // Each window has its own tabs: Windows is on the Apps tab too, on its start screen and above it.
                                selectTab(tabs, 1);
                                UINavigationController *appsNav = (UINavigationController *)tabs.selectedViewController;
                                after(0.8, ^{
                                    require(windowsButtonOn(appsNav.topViewController) != nil, @"windows-button-on-apps-tab");
                                    [appsNav pushViewController:[[WQDirViewController alloc] initWithPath:b title:@"AppFolder"] animated:NO];
                                    after(0.8, ^{
                                        UIBarButtonItem *button = windowsButtonOn(appsNav.topViewController);
                                        require(button != nil, @"windows-button-in-apps-folder");
                                        [UIApplication.sharedApplication sendAction:button.action to:button.target from:button forEvent:nil];
                                        after(1.0, ^{
                                            UICollectionViewController *fromApps = shownSwitcher(tabs);
                                            [fromApps.collectionView.delegate collectionView:fromApps.collectionView didSelectItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
                                            after(1.2, ^{
                                                require(tabs.selectedIndex == 0 && tabs.viewControllers.firstObject == first && savedWindows().current == 0
                                                        && ![tabs.viewControllers containsObject:appsNav], @"switcher-from-apps-tab-goes-to-window");
                                                require(savedWindows().windows[1].tab == 1 && [[[savedWindows().windows[1] foldersForTab:1] valueForKey:@"path"] isEqual:(@[b])],
                                                        @"window-keeps-its-apps-tab");
                                                // Back to WindowA for the relaunch.
                                                openSwitcher(tabs);
                                                after(1.0, ^{
                                                    UICollectionViewController *back = shownSwitcher(tabs);
                                                    [back.collectionView.delegate collectionView:back.collectionView didSelectItemAtIndexPath:[NSIndexPath indexPathForItem:1 inSection:0]];
                                                    after(1.2, ^{
                                                        require(tabs.viewControllers.firstObject == windowA && savedWindows().current == 1
                                                                && tabs.selectedViewController == appsNav && [appsNav.topViewController.title isEqualToString:@"AppFolder"],
                                                                @"back-to-window-a-on-its-apps-tab");
                                                        [appsNav popToRootViewControllerAnimated:NO];
                                                        selectTab(tabs, 0);
                                                        after(0.8, ^{
                                                            require(savedWindows().currentWindow.tab == 0 && [savedWindows().currentWindow foldersForTab:1].count == 0, @"window-a-back-home");
                                                            mark(@"windows-ready");
                                                        });
                                                    });
                                                });
                                            });
                                        });
                                    });
                                });
                            });
                        });
                    });
                });
            });
        });
    });
}
@end
@interface TestApp : UIResponder <UIApplicationDelegate>
@end
@implementation TestApp
- (UISceneConfiguration *)application:(UIApplication *)app configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options
{
    (void)app; (void)options;
    UISceneConfiguration *configuration = [[UISceneConfiguration alloc] initWithName:@"Tests" sessionRole:session.role];
    configuration.delegateClass = TestScene.class;
    return configuration;
}
@end
int main(int argc, char *argv[])
{
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(TestApp.class)); }
}

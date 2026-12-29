#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdarg.h>
#import <string.h>
#import "SS16Preferences.h"
#import "SS16ParallaxView.h"


// Diagnostics are disabled in release builds: no log files are created on the device.
static void SS16TweakLog(NSString *format, ...) {
    (void)format;
}

static UIView *SS16FindWallpaperView(UIView *root) {
    if (!root) return nil;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    UIView *best = nil;
    CGFloat bestArea = 0.0;
    while (queue.count > 0) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        NSString *clsName = NSStringFromClass([view class]);
        // Never treat a UIWindow itself as the wallpaper view: hiding a whole
        // window would also hide the home screen wallpaper after unlock.
        if ([view isKindOfClass:[UIWindow class]]) {
            for (UIView *subview in view.subviews) [queue addObject:subview];
            continue;
        }
        // Match the system wallpaper view without touching clock / widget containers.
        if ([clsName containsString:@"Wallpaper"] &&
            ![clsName containsString:@"ViewController"] &&
            view.subviews.count <= 12 &&
            view.frame.size.width > 0 && view.frame.size.height > 0) {
            CGFloat area = view.frame.size.width * view.frame.size.height;
            if (area > bestArea) {
                bestArea = area;
                best = view;
            }
        }
        for (UIView *subview in view.subviews) {
            [queue addObject:subview];
        }
    }
    return best;
}

// Lock screen and Home screen each get their own parallax overlay so the
// unlock crossfade never tears down the Home screen wallpaper.
static SS16ParallaxView *gSS16LockView = nil;
static UIView *gSS16HiddenLockWallpaper = nil;
static UIView *gSS16LockHostView = nil;
static SS16ParallaxView *gSS16HomeView = nil;
static UIView *gSS16HiddenHomeWallpaper = nil;
static UIView *gSS16HomeHostView = nil;
static NSString *gSS16LastSignature = nil;
// Set the moment an unlock transition is detected. Prevents any UIApplication
// lifecycle notification from re-installing the opaque overlay while the
// CoverSheet window is still technically visible during its dismissal.
static BOOL gSS16UnlockInProgress = NO;
static BOOL gSS16LockSettled = NO;
static NSTimer *gSS16UnlockFadeTimer = nil;
static CFAbsoluteTime gSS16UnlockFadeStart = 0;
static CFAbsoluteTime gSS16BootTime = 0;
static BOOL SS16IsLocked(void);

// True only after the CoverSheet has been fully visible while the device is
// locked. Lock-in animations also fade windows in/out, so they must never be
// mistaken for an unlock dismissal.
static BOOL SS16CoverSheetDismissed(void) {
    BOOL anyGone = NO;
    BOOL anyVisible = NO;
    for (UIWindow *win in [UIApplication sharedApplication].windows) {
        if (![[NSStringFromClass([win class]) lowercaseString] containsString:@"coversheet"]) continue;
        if (win.hidden || win.alpha < 0.5 || win.layer.opacity < 0.5) anyGone = YES;
        else anyVisible = YES;
    }
    return anyGone && !anyVisible;
}

static BOOL SS16HomeWindowVisible(void) {
    for (UIWindow *win in [UIApplication sharedApplication].windows) {
        if ([NSStringFromClass([win class]) isEqualToString:@"SBHomeScreenWindow"] && !win.hidden) {
            return YES;
        }
    }
    return NO;
}

static void SS16UpdateLockSettled(void) {
    BOOL locked = SS16IsLocked();
    BOOL coverFullyVisible = NO;
    BOOL homeVisible = SS16HomeWindowVisible();
    for (UIWindow *win in [UIApplication sharedApplication].windows) {
        NSString *cls = NSStringFromClass([win class]);
        if ([cls containsString:@"CoverSheet"] && !win.hidden &&
            win.alpha > 0.98 && win.layer.opacity > 0.98) coverFullyVisible = YES;
    }
    gSS16LockSettled = locked && coverFullyVisible && !homeVisible;
}

static void SS16Cleanup(void);
static void SS16CleanupLock(void);
static void SS16SyncHomeOverlay(NSArray<UIWindow *> *windows);
static void SS16ScanAndInstall(void);
static void SS16MarkUnlock(NSString *reason);
static void SS16BeginUnlock(NSString *reason);
static void SS16CancelUnlockFade(void);

// Query SpringBoard's authoritative lock state. During the unlock transition
// the CoverSheet window is still present and unhidden, so scanning windows
// alone cannot tell that the lock screen is on its way out.
static BOOL SS16IsLocked(void) {
    static BOOL logged = NO;
    // During the first 2 seconds of SpringBoard startup SBLockScreenManager may
    // exist but not be fully initialized; querying it then can trap in the
    // Objective-C runtime. Assume locked until the boot settles.
    if (gSS16BootTime > 0 && CFAbsoluteTimeGetCurrent() - gSS16BootTime < 2.0) {
        return YES;
    }
    Class mgrCls = objc_getClass("SBLockScreenManager");
    if (!mgrCls) {
        if (!logged) { logged = YES; SS16TweakLog(@"isLocked: SBLockScreenManager missing"); }
        return YES;
    }
    Method sharedMethod = class_getClassMethod(mgrCls, @selector(sharedInstance));
    if (!sharedMethod) {
        if (!logged) { logged = YES; SS16TweakLog(@"isLocked: sharedInstance method missing"); }
        return YES;
    }
    id mgr = ((id (*)(id, SEL))objc_msgSend)(mgrCls, @selector(sharedInstance));
    if (!mgr) {
        if (!logged) { logged = YES; SS16TweakLog(@"isLocked: sharedInstance nil"); }
        return YES;
    }
    BOOL locked = YES;
    Method lockMethod = class_getInstanceMethod([mgr class], @selector(isLocked));
    if (lockMethod) {
        locked = ((BOOL (*)(id, SEL))objc_msgSend)(mgr, @selector(isLocked));
    } else if (!logged) {
        SS16TweakLog(@"isLocked: selector missing on %@", NSStringFromClass([mgr class]));
    }
    if (!logged) {
        logged = YES;
        SS16TweakLog(@"isLocked: mgr=%@ locked=%d", NSStringFromClass([mgr class]), locked);
    }
    return locked;
}

static UIView *SS16HomeScreenHost(NSArray<UIWindow *> *windows) {
    for (UIWindow *win in windows) {
        if (!win.hidden && [NSStringFromClass([win class]) isEqualToString:@"SBHomeScreenWindow"]) {
            return win;
        }
    }
    for (UIWindow *win in windows) {
        NSString *cls = NSStringFromClass([win class]);
        if (win.hidden || ![cls containsString:@"HomeScreen"]) continue;
        if ([cls containsString:@"ControlCenter"] || [cls containsString:@"Notification"]) continue;
        return win;
    }
    return nil;
}

static void SS16RemoveOverlay(SS16ParallaxView * __strong *viewRef,
                              UIView * __strong *hostRef,
                              UIView * __strong *hiddenRef) {
    if (viewRef && *viewRef) {
        [*viewRef stopMotion];
        [*viewRef removeFromSuperview];
        *viewRef = nil;
    }
    if (hiddenRef && *hiddenRef) {
        (*hiddenRef).hidden = NO;
        *hiddenRef = nil;
    }
    if (hostRef) *hostRef = nil;
}

static void SS16InstallOverlay(UIView *host,
                               BOOL visible,
                               BOOL homeMode,
                               SS16ParallaxView * __strong *viewRef,
                               UIView * __strong *hostRef,
                               UIView * __strong *hiddenRef) {
    if (!host) return;
    SS16SceneTarget expectedScene = homeMode ? SS16SceneTargetHome : SS16SceneTargetLock;
    if (*viewRef && ((*viewRef).superview != host || (*viewRef).sceneTarget != expectedScene)) {
        SS16RemoveOverlay(viewRef, hostRef, hiddenRef);
    }
    if (*viewRef) {
        (*viewRef).hidden = !visible;
        *hostRef = host;
        if (visible) [*viewRef startMotion];
        else [*viewRef stopMotion];
        return;
    }
    // Insert at the system wallpaper view's index so the overlay sits below
    // icons, widgets and the dock, and hide only that inner wallpaper UIView
    // (never a UIWindow).
    UIView *wallpaperView = SS16FindWallpaperView(host);
    NSUInteger insertIndex = wallpaperView && wallpaperView.superview == host
        ? [host.subviews indexOfObject:wallpaperView] : 0;
    if (wallpaperView && wallpaperView.superview == host &&
        ![wallpaperView isKindOfClass:[UIWindow class]]) {
        wallpaperView.hidden = YES;
        *hiddenRef = wallpaperView;
    }
    *hostRef = host;

    SS16ParallaxView *parallax = [[SS16ParallaxView alloc] initWithFrame:host.bounds];
    parallax.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    parallax.homeScreenMode = homeMode;
    // Never intercept touches: home icons, widgets and lock gestures stay live.
    parallax.userInteractionEnabled = NO;
    parallax.hidden = !visible;
    [host insertSubview:parallax atIndex:MIN(insertIndex, host.subviews.count)];
    *viewRef = parallax;
    if (visible) [parallax startMotion];
    SS16TweakLog(@"installed overlay host=%@ wallpaper=%@ index=%lu visible=%d",
                 NSStringFromClass([host class]),
                 wallpaperView ? NSStringFromClass([wallpaperView class]) : @"(nil)",
                 (unsigned long)insertIndex, visible);
    [parallax ss16_dumpState];
}

static void SS16SyncHomeOverlay(NSArray<UIWindow *> *windows) {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    if (!prefs.enabled || ![prefs hasValidLayersForScene:SS16SceneTargetHome]) {
        SS16RemoveOverlay(&gSS16HomeView, &gSS16HomeHostView, &gSS16HiddenHomeWallpaper);
        return;
    }
    UIView *host = SS16HomeScreenHost(windows);
    BOOL unlocked = !SS16IsLocked() || SS16HomeWindowVisible();
    SS16InstallOverlay(host, unlocked, YES, &gSS16HomeView, &gSS16HomeHostView, &gSS16HiddenHomeWallpaper);
}

static void SS16SyncLockOverlay(UIViewController *controller, NSArray<UIWindow *> *windows) {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    if (!prefs.enabled || ![prefs hasValidLayersForScene:SS16SceneTargetLock]) {
        SS16CleanupLock();
        return;
    }
    UIView *host = nil;
    for (UIWindow *win in windows) {
        NSString *cls = NSStringFromClass([win class]);
        if (!win.hidden && ([cls containsString:@"CoverSheet"] || [cls containsString:@"LockScreen"])) {
            host = win;
            break;
        }
    }
    if (!host) host = controller.isViewLoaded ? controller.view : nil;
    if (!host) {
        for (UIWindow *win in windows) {
            if (win.isKeyWindow) { host = win; break; }
        }
    }
    if (!host) return;
    SS16InstallOverlay(host, YES, NO, &gSS16LockView, &gSS16LockHostView, &gSS16HiddenLockWallpaper);
}

static void SS16Start(UIViewController *controller) {
    SS16ScanAndInstall();
    if (gSS16LockView && SS16Preferences.sharedInstance.enabled) {
        [gSS16LockView startMotion];
    }
    SS16SyncHomeOverlay([UIApplication sharedApplication].windows);
}

static void SS16Layout(UIViewController *controller) {
    if (gSS16LockView && gSS16LockHostView) {
        gSS16LockView.frame = gSS16LockHostView.bounds;
    }
    if (gSS16HomeView && gSS16HomeHostView) {
        gSS16HomeView.frame = gSS16HomeHostView.bounds;
    }
}

static void SS16CleanupLock(void) {
    if (gSS16LockView) SS16TweakLog(@"cleanup: lock overlay removed");
    SS16RemoveOverlay(&gSS16LockView, &gSS16LockHostView, &gSS16HiddenLockWallpaper);
}

static void SS16Cleanup(void) {
    SS16CleanupLock();
    if (gSS16HomeView) SS16TweakLog(@"cleanup: home overlay removed");
    SS16RemoveOverlay(&gSS16HomeView, &gSS16HomeHostView, &gSS16HiddenHomeWallpaper);
}

static void SS16MarkUnlock(NSString *reason) {
    if (gSS16UnlockFadeTimer) {
        [gSS16UnlockFadeTimer invalidate];
        gSS16UnlockFadeTimer = nil;
    }
    // On iOS 16.2 SBLockScreenManager.isLocked stays YES for most of the
    // unlock animation. The Home window becoming visible is the reliable
    // signal that we are NOT still on the lock screen.
    if (SS16IsLocked() && !SS16HomeWindowVisible()) {
        // Fade finished while still locked (lock-in animation false positive):
        // restore the overlay instead of leaving the system wallpaper exposed.
        gSS16UnlockInProgress = NO;
        gSS16LockSettled = NO;
        if (gSS16LockView) {
            gSS16LockView.alpha = 1.0;
            [gSS16LockView startMotion];
        }
        SS16TweakLog(@"fade aborted (%@): still locked, overlay restored", reason);
        SS16ScanAndInstall();
        return;
    }
    gSS16LockSettled = NO;
    if (!gSS16UnlockInProgress) {
        gSS16UnlockInProgress = YES;
        SS16TweakLog(@"unlock detected (%@) -> lock overlay removed, re-install blocked", reason);
    }
    SS16CleanupLock();
    SS16SyncHomeOverlay([UIApplication sharedApplication].windows);
    gSS16LastSignature = nil;
}

// On unlock, crossfade our overlay out over ~0.38s instead of removing it
// instantly. Removing it on the first frame of the swipe exposed the static
// system wallpaper mid-gesture ("jump to original wallpaper"). Keeping it
// opaque until dismissal finished caused the opposite ~1s linger. A short
// smoothstep fade hands off cleanly to the Home screen in both cases.
static void SS16BeginUnlock(NSString *reason) {
    // Only fade on a genuine unlock. During lock-in, gSS16LockSettled is NO
    // (the Home window is still visible / CoverSheet is still fading in), so
    // the very same window changes cannot remove our overlay. Once a stable
    // locked presentation has been established, CoverSheet dismissal hooks
    // or the Home window becoming visible are authoritative unlock signals
    // even while SBLockScreenManager.isLocked is still YES.
    BOOL homeVisible = SS16HomeWindowVisible();
    BOOL locked = SS16IsLocked();
    BOOL realDismissal = gSS16LockSettled && (homeVisible || SS16CoverSheetDismissed());
    if (locked && !realDismissal) {
        if (gSS16UnlockFadeTimer && !homeVisible) {
            SS16CancelUnlockFade();
            gSS16UnlockInProgress = NO;
            SS16TweakLog(@"still locked -> unlock fade aborted, overlay restored");
            if (gSS16LockView && SS16Preferences.sharedInstance.enabled) {
                [gSS16LockView startMotion];
            }
        }
        return;
    }
    gSS16LockSettled = NO;
    if (!gSS16UnlockInProgress) {
        gSS16UnlockInProgress = YES;
        SS16TweakLog(@"unlock begin (%@) -> fade lock overlay with CoverSheet", reason);
    }
    if (!gSS16LockView) {
        SS16CleanupLock();
        SS16SyncHomeOverlay([UIApplication sharedApplication].windows);
        return;
    }
    [gSS16LockView stopMotion];
    if (!gSS16UnlockFadeTimer) {
        gSS16UnlockFadeStart = CFAbsoluteTimeGetCurrent();
        gSS16UnlockFadeTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 60.0
                                                                repeats:YES
                                                                  block:^(NSTimer *timer) {
            if (!gSS16LockView) {
                [timer invalidate];
                gSS16UnlockFadeTimer = nil;
                return;
            }
            double elapsed = CFAbsoluteTimeGetCurrent() - gSS16UnlockFadeStart;
            double p = MIN(1.0, MAX(0.0, elapsed / 0.18));
            double eased = p * p * (3.0 - 2.0 * p);
            gSS16LockView.alpha = (CGFloat)(1.0 - eased);
            if (p >= 1.0) {
                [timer invalidate];
                gSS16UnlockFadeTimer = nil;
                SS16MarkUnlock(@"fade complete");
            }
        }];
    }
}

static void SS16CancelUnlockFade(void) {
    if (gSS16UnlockFadeTimer) {
        [gSS16UnlockFadeTimer invalidate];
        gSS16UnlockFadeTimer = nil;
        gSS16LockView.alpha = 1.0;
        SS16TweakLog(@"unlock fade cancelled (still locked)");
    }
}

// Walk the responder chain of a view to find its owning view controller.
static UIViewController *SS16ControllerForView(UIView *view) {
    UIResponder *r = view.nextResponder;
    while (r) {
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
        r = r.nextResponder;
    }
    return nil;
}

static void SS16CollectControllersFromView(UIView *view, NSMutableArray<UIViewController *> *out) {
    if (!view) return;
    UIViewController *vc = SS16ControllerForView(view);
    if (vc && ![out containsObject:vc]) [out addObject:vc];
    for (UIView *sub in view.subviews) {
        SS16CollectControllersFromView(sub, out);
    }
}

static void SS16CollectControllersFromController(UIViewController *vc, NSMutableArray<UIViewController *> *out) {
    if (!vc || [out containsObject:vc]) return;
    [out addObject:vc];
    SS16CollectControllersFromController(vc.presentedViewController, out);
    for (UIViewController *child in vc.childViewControllers) {
        SS16CollectControllersFromController(child, out);
    }
    if (vc.isViewLoaded) {
        SS16CollectControllersFromView(vc.view, out);
    }
}

// Fallback installer: on iOS 16.2 the lock screen controller can be created
// without hitting the class-level viewDidLoad/viewWillAppear hooks. Scan the
// live SpringBoard window hierarchy for lock screen / wallpaper views so the
// parallax view is installed reliably, including right after "应用到锁屏".
static void SS16ScanAndInstall(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SS16ScanAndInstall();
        });
        return;
    }
    // Fallback: if a stable lock screen was established and the Home window
    // has appeared, the device is unlocking even if the CoverSheet dismissal
    // hooks were not called (isLocked can still report YES on iOS 16.2).
    if (!gSS16UnlockInProgress && gSS16LockSettled && SS16HomeWindowVisible()) {
        SS16BeginUnlock(@"home visible");
        return;
    }
    SS16UpdateLockSettled();
    NSArray<UIWindow *> *windows = [UIApplication sharedApplication].windows;
    // Home wallpaper is independent of the lock-screen unlock fade latch.
    SS16SyncHomeOverlay(windows);
    if (gSS16UnlockInProgress) return;
    NSMutableArray<UIViewController *> *controllers = [NSMutableArray array];
    NSMutableArray<NSString *> *windowSummary = [NSMutableArray array];
    NSMutableArray<NSString *> *classNames = [NSMutableArray array];
    UIViewController *lockController = nil;
    Class lockCls = objc_getClass("SBLockScreenViewControllerBase");
    BOOL lockScreenSignal = NO;
    BOOL homeWindowVisible = NO;

    for (UIWindow *win in windows) {
        UIViewController *root = win.rootViewController;
        NSString *winCls = NSStringFromClass([win class]);
        [windowSummary addObject:[NSString stringWithFormat:@"%@/%@ hidden=%d key=%d",
                                  winCls, root ? NSStringFromClass([root class]) : @"(nil)",
                                  win.hidden, win.isKeyWindow]];
        if (!win.hidden && [winCls containsString:@"HomeScreen"]) homeWindowVisible = YES;
        if (!win.hidden && ([winCls containsString:@"CoverSheet"] || [winCls containsString:@"LockScreen"])) {
            lockScreenSignal = YES;
        }
        SS16CollectControllersFromController(root, controllers);
        if (win.isKeyWindow) {
            SS16CollectControllersFromView(win, controllers);
        }
    }
    for (UIViewController *vc in controllers) {
        NSString *cls = NSStringFromClass([vc class]);
        if (![classNames containsObject:cls]) [classNames addObject:cls];
        if (lockCls && [vc isKindOfClass:lockCls]) {
            lockController = vc;
            lockScreenSignal = YES;
        }
    }

    NSString *signature = [windowSummary componentsJoinedByString:@" | "];
    if (![signature isEqualToString:gSS16LastSignature]) {
        gSS16LastSignature = [signature copy];
        SS16TweakLog(@"windows: %@", signature);
        SS16TweakLog(@"controllers: %@", [classNames componentsJoinedByString:@", "]);
        SS16TweakLog(@"lockSignal=%d lockController=%@", lockScreenSignal,
                     lockController ? NSStringFromClass([lockController class]) : @"(nil)");
    }
    if (lockScreenSignal) {
        SS16SyncLockOverlay(lockController, windows);
    } else {
        SS16CleanupLock();
    }
    SS16SyncHomeOverlay(windows);
    (void)homeWindowVisible;
}

static void SS16PrefsCallback(CFNotificationCenterRef center,
                              void *observer,
                              CFStringRef name,
                              const void *object,
                              CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [SS16Preferences.sharedInstance reload];
        [[NSNotificationCenter defaultCenter] postNotificationName:SS16PrefsChangedNotification object:nil];
        // A committed draft may replace the image files of an existing overlay.
        [gSS16LockView reloadLayers];
        [gSS16HomeView reloadLayers];
        SS16ScanAndInstall();
    });
}

// Sent by the App's "restore wallpaper" button and by package removal scripts.
// Immediately drop the injected parallax view and unhide any system wallpaper
// view so the original lock screen wallpaper is visible again.
static void SS16RestoreCallback(CFNotificationCenterRef center,
                                void *observer,
                                CFStringRef name,
                                const void *object,
                                CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        SS16CancelUnlockFade();
        SS16Cleanup();
        gSS16LastSignature = nil;
        [SS16Preferences.sharedInstance reload];
        SS16TweakLog(@"restore requested: injected view removed, wallpaper restored");
    });
}

// SpringBoard broadcasts lockstate on both lock and unlock. When unlocked,
// drop the opaque overlay and unhide the system wallpaper immediately.
static void SS16LockStateCallback(CFNotificationCenterRef center,
                                  void *observer,
                                  CFStringRef name,
                                  const void *object,
                                  CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL locked = SS16IsLocked();
        BOOL homeVisible = SS16HomeWindowVisible();
        SS16TweakLog(@"lockstate=%d home=%d unlockBlocked=%d", locked, homeVisible, gSS16UnlockInProgress);
        if (!locked || homeVisible || gSS16UnlockInProgress) {
            SS16BeginUnlock(@"lockstate");
        } else {
            // Still locked: any earlier unlock signal was a lock-in animation
            // false positive or a cancelled swipe. Restore the overlay and
            // clear the latch so the plugin never disappears after locking.
            SS16CancelUnlockFade();
            gSS16UnlockInProgress = NO;
            if (gSS16LockView && SS16Preferences.sharedInstance.enabled) {
                [gSS16LockView startMotion];
            }
            SS16TweakLog(@"still locked -> overlay restored, re-install unblocked");
            SS16ScanAndInstall();
        }
    });
}

static void SS16LockCompleteCallback(CFNotificationCenterRef center,
                                     void *observer,
                                     CFStringRef name,
                                     const void *object,
                                     CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        // lockcomplete also fires around unlock; only release the latch when
        // the device is genuinely locked again and the Home window is gone.
        BOOL locked = SS16IsLocked();
        BOOL homeVisible = SS16HomeWindowVisible();
        if (locked && !homeVisible) {
            SS16CancelUnlockFade();
            gSS16UnlockInProgress = NO;
            SS16TweakLog(@"lockcomplete (locked) -> re-install unblocked");
        } else {
            SS16TweakLog(@"lockcomplete (unlocking) -> latch kept");
            if (!locked || homeVisible) SS16BeginUnlock(@"lockcomplete");
        }
        SS16ScanAndInstall();
    });
}

// Pure Objective-C runtime hooking (no CydiaSubstrate.framework dependency).
// Dopamine / ElleKit rootless provides libellekit.dylib but not the legacy
// CydiaSubstrate.framework bundle that Logos %hook links against.
static IMP origViewDidLoad = NULL;
static IMP origViewWillAppear = NULL;
static IMP origViewWillDisappear = NULL;
static IMP origCoverWillDisappear = NULL;
static IMP origCSCoverWillDisappear = NULL;
static IMP origViewDidLayoutSubviews = NULL;
static IMP origDealloc = NULL;

static void SS16HookViewDidLoad(id self, SEL _cmd) {
    if (origViewDidLoad) ((void (*)(id, SEL))origViewDidLoad)(self, _cmd);
    SS16ScanAndInstall();
}

static void SS16HookViewWillAppear(id self, SEL _cmd, BOOL animated) {
    SS16Start((UIViewController *)self);
    if (origViewWillAppear) ((void (*)(id, SEL, BOOL))origViewWillAppear)(self, _cmd, animated);
}

static void SS16HookViewWillDisappear(id self, SEL _cmd, BOOL animated) {
    // Crossfade the overlay out with the CoverSheet instead of removing it
    // abruptly on the first frame of the swipe.
    SS16BeginUnlock(@"viewWillDisappear");
    if (origViewWillDisappear) ((void (*)(id, SEL, BOOL))origViewWillDisappear)(self, _cmd, animated);
}

static void SS16HookCoverWillDisappear(id self, SEL _cmd, BOOL animated) {
    SS16BeginUnlock(@"coverWillDisappear");
    if (origCoverWillDisappear) ((void (*)(id, SEL, BOOL))origCoverWillDisappear)(self, _cmd, animated);
}

static void SS16HookCSCoverWillDisappear(id self, SEL _cmd, BOOL animated) {
    SS16BeginUnlock(@"csCoverWillDisappear");
    if (origCSCoverWillDisappear) ((void (*)(id, SEL, BOOL))origCSCoverWillDisappear)(self, _cmd, animated);
}

static void SS16HookViewDidLayoutSubviews(id self, SEL _cmd) {
    if (origViewDidLayoutSubviews) ((void (*)(id, SEL))origViewDidLayoutSubviews)(self, _cmd);
    SS16Layout((UIViewController *)self);
}

static void SS16HookDealloc(id self, SEL _cmd) {
    SS16CleanupLock();
    if (origDealloc) ((void (*)(id, SEL))origDealloc)(self, _cmd);
}

static void SS16ReplaceMethod(Class cls, SEL sel, IMP replacement, IMP *original) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) {
        SS16TweakLog(@"method missing: %@", NSStringFromSelector(sel));
        return;
    }
    *original = method_getImplementation(method);
    class_replaceMethod(cls, sel, replacement, method_getTypeEncoding(method));
    SS16TweakLog(@"hooked %@", NSStringFromSelector(sel));
}

static void SS16InstallHooks(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class cls = objc_getClass("SBLockScreenViewControllerBase");
    if (!cls) {
        SS16TweakLog(@"SBLockScreenViewControllerBase not registered yet");
        return;
    }
    installed = YES;
    SS16ReplaceMethod(cls, @selector(viewDidLoad), (IMP)SS16HookViewDidLoad, &origViewDidLoad);
    SS16ReplaceMethod(cls, @selector(viewWillAppear:), (IMP)SS16HookViewWillAppear, &origViewWillAppear);
    SS16ReplaceMethod(cls, @selector(viewWillDisappear:), (IMP)SS16HookViewWillDisappear, &origViewWillDisappear);
    SS16ReplaceMethod(cls, @selector(viewDidLayoutSubviews), (IMP)SS16HookViewDidLayoutSubviews, &origViewDidLayoutSubviews);
    SS16ReplaceMethod(cls, sel_registerName("dealloc"), (IMP)SS16HookDealloc, &origDealloc);
    // On iOS 16.2 there is no SBLockScreenViewControllerBase instance; the
    // CoverSheet is owned by these controllers. Hook their dismissal so the
    // overlay disappears at the beginning of the unlock animation.
    Class coverCls = objc_getClass("SBCoverSheetPrimarySlidingViewController");
    if (coverCls) {
        SS16ReplaceMethod(coverCls, @selector(viewWillDisappear:), (IMP)SS16HookCoverWillDisappear, &origCoverWillDisappear);
    } else {
        SS16TweakLog(@"SBCoverSheetPrimarySlidingViewController not registered yet");
    }
    Class csCoverCls = objc_getClass("CSCoverSheetViewController");
    if (csCoverCls) {
        SS16ReplaceMethod(csCoverCls, @selector(viewWillDisappear:), (IMP)SS16HookCSCoverWillDisappear, &origCSCoverWillDisappear);
    }
    [SS16Preferences.sharedInstance reload];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    SS16PrefsCallback,
                                    CFSTR("com.spatialscene16.prefschanged"),
                                    NULL,
                                    CFNotificationSuspensionBehaviorCoalesce);
    SS16TweakLog(@"hooks installed");
}

static void SS16DumpCandidateClasses(void) {
    SS16TweakLog(@"dump classes enter");
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *list = (Class *)calloc((size_t)count, sizeof(Class));
    if (!list) return;
    objc_getClassList(list, count);
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (int i = 0; i < count; i++) {
        const char *name = class_getName(list[i]);
        if (name && strstr(name, "LockScreen") && strstr(name, "ViewController")) {
            [names addObject:[NSString stringWithUTF8String:name]];
        }
    }
    free(list);
    SS16TweakLog(@"lockscreen VC classes: %@", [names componentsJoinedByString:@", "]);
}

static void SS16RetryHooks(int attempt) {
    if (objc_getClass("SBLockScreenViewControllerBase")) {
        SS16InstallHooks();
        return;
    }
    if (attempt >= 12) {
        SS16TweakLog(@"gave up waiting for SBLockScreenViewControllerBase");
        SS16DumpCandidateClasses();
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        SS16RetryHooks(attempt + 1);
    });
}

__attribute__((constructor)) static void SS16Constructor(void) {
    gSS16BootTime = CFAbsoluteTimeGetCurrent();
    SS16TweakLog(@"tweak loaded");
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    SS16RestoreCallback,
                                    (__bridge CFStringRef)SS16RestoreDarwinNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    SS16LockStateCallback,
                                    CFSTR("com.apple.springboard.lockstate"),
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    SS16LockCompleteCallback,
                                    CFSTR("com.apple.springboard.lockcomplete"),
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    [[NSNotificationCenter defaultCenter] addObserverForName:@"SS16HostFadingOutNotification"
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        SS16BeginUnlock(@"host fading out");
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        SS16InstallHooks();
        SS16DumpCandidateClasses();
        SS16ScanAndInstall();
    }];
    for (NSString *noteName in @[UIApplicationDidBecomeActiveNotification,
                                 UIApplicationWillResignActiveNotification,
                                 UIApplicationDidEnterBackgroundNotification,
                                 UIApplicationWillEnterForegroundNotification]) {
        [[NSNotificationCenter defaultCenter] addObserverForName:noteName
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            SS16ScanAndInstall();
        }];
    }
    for (NSString *noteName in @[@"SBLockScreenDidFinishUnlockingNotification",
                                 @"SBLockScreenDidUnlockNotification",
                                 @"SBUserDidUnlockNotification",
                                 @"SBCoverSheetPresentationDidChangeNotification"]) {
        [[NSNotificationCenter defaultCenter] addObserverForName:noteName
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            BOOL explicitUnlock = ![noteName isEqualToString:@"SBCoverSheetPresentationDidChangeNotification"];
            if (explicitUnlock || !SS16IsLocked()) {
                SS16MarkUnlock([NSString stringWithFormat:@"notification %@", noteName]);
            } else {
                SS16ScanAndInstall();
            }
        }];
    }
    SS16RetryHooks(0);
}

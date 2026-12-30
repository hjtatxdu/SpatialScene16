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
// Our replacement system wallpaper. Two opaque image views carry the active
// background image so the system's own posters are never exposed:
//  - gSS16WallBackdropView sits on top of the system wallpaper window
//    (_SBWallpaperSecureWindow) and the system poster subviews inside that
//    window are hidden while it is active. This replaces the system wallpaper
//    itself for both the lock screen and the Home screen.
//  - gSS16HomeBackdropView sits at the bottom of SBHomeScreenWindow (behind
//    the icons and the Home parallax overlay) as a safety net for frames
//    where the wallpaper window is temporarily hidden during app transitions.
// Restoring ("还原系统壁纸") removes both and unhides the system poster views.
static UIImageView *gSS16WallBackdropView = nil;
static UIView *gSS16WallBackdropHost = nil;
static NSString *gSS16WallBackdropPath = nil;
static UIImageView *gSS16HomeBackdropView = nil;
static UIView *gSS16HomeBackdropHost = nil;
static NSString *gSS16HomeBackdropPath = nil;
static NSMutableArray<UIView *> *gSS16SuppressedWallpaperViews = nil;
static NSString *gSS16LastSignature = nil;
// Set the moment an unlock transition is detected. Prevents any UIApplication
// lifecycle notification from re-installing the opaque overlay while the
// CoverSheet window is still technically visible during its dismissal.
static BOOL gSS16UnlockInProgress = NO;
static BOOL gSS16LockSettled = NO;
static NSTimer *gSS16UnlockTimer = nil;
static CFAbsoluteTime gSS16UnlockStart = 0;
static CFAbsoluteTime gSS16UnlockFadeStart = 0;
static BOOL gSS16UnlockFadeDone = NO;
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

// YES only once every CoverSheet window is hidden, detached or almost fully
// transparent. Used to defer restoring the system wallpaper until the unlock
// swipe animation has actually finished on screen.
static BOOL SS16CoverSheetCompletelyGone(void) {
    for (UIWindow *win in [UIApplication sharedApplication].windows) {
        NSString *cls = [[NSStringFromClass([win class]) lowercaseString] copy];
        if (![cls containsString:@"coversheet"]) continue;
        CGFloat alpha = win.alpha * win.layer.opacity;
        if (!win.hidden && alpha > 0.02) return NO;
    }
    return YES;
}

static void SS16UpdateLockSettled(void) {
    if (gSS16UnlockInProgress) {
        gSS16LockSettled = NO;
        return;
    }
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
static void SS16SyncBackdrop(NSArray<UIWindow *> *windows);
static void SS16ScanAndInstall(void);
static void SS16MarkUnlock(NSString *reason);
static void SS16BeginUnlock(NSString *reason);
static void SS16CancelUnlockFade(void);
static void SS16EnsureUnlockMonitor(void);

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
        if (visible) {
            // A previous unlock fade may have left alpha at 0.
            (*viewRef).alpha = 1.0;
        }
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

static void SS16RemoveBackdropView(UIImageView * __strong *viewRef,
                                   UIView * __strong *hostRef,
                                   NSString * __strong *pathRef) {
    if (viewRef && *viewRef) {
        [*viewRef removeFromSuperview];
        *viewRef = nil;
    }
    if (hostRef) *hostRef = nil;
    if (pathRef) *pathRef = nil;
}

// Unhide the original system poster views inside the wallpaper window so the
// original system wallpaper is fully restored.
static void SS16RestoreSuppressedWallpaper(void) {
    for (UIView *view in gSS16SuppressedWallpaperViews) {
        if (view.superview) view.hidden = NO;
    }
    gSS16SuppressedWallpaperViews = nil;
}

static void SS16RemoveBackdrop(void) {
    SS16RemoveBackdropView(&gSS16WallBackdropView, &gSS16WallBackdropHost, &gSS16WallBackdropPath);
    SS16RemoveBackdropView(&gSS16HomeBackdropView, &gSS16HomeBackdropHost, &gSS16HomeBackdropPath);
    SS16RestoreSuppressedWallpaper();
}

// Hide every pre-existing subview of the system wallpaper window (the remote
// poster views rendered by PosterBoard) so only our replacement background is
// visible. Re-applied on every sync because SpringBoard may re-add poster
// views when switching between lock and Home posters.
static void SS16SuppressSystemWallpaper(UIView *wallpaperHost) {
    if (!wallpaperHost) return;
    if (!gSS16SuppressedWallpaperViews) gSS16SuppressedWallpaperViews = [NSMutableArray array];
    for (UIView *sub in wallpaperHost.subviews) {
        if (sub == gSS16WallBackdropView) continue;
        if ([gSS16SuppressedWallpaperViews containsObject:sub]) {
            if (!sub.hidden) sub.hidden = YES;
            continue;
        }
        sub.hidden = YES;
        [gSS16SuppressedWallpaperViews addObject:sub];
        SS16TweakLog(@"suppressed system wallpaper subview %@", NSStringFromClass([sub class]));
    }
}

static void SS16SyncBackdropView(UIView *host,
                                 UIImageView * __strong *viewRef,
                                 UIView * __strong *hostRef,
                                 NSString * __strong *pathRef,
                                 NSString *path,
                                 BOOL atBottom) {
    if (!host || path.length == 0) {
        SS16RemoveBackdropView(viewRef, hostRef, pathRef);
        return;
    }
    UIImage *image = [UIImage imageWithContentsOfFile:path];
    if (!image) {
        SS16RemoveBackdropView(viewRef, hostRef, pathRef);
        return;
    }
    if (*viewRef && *hostRef == host && (*viewRef).superview == host) {
        if (![*pathRef isEqualToString:path]) {
            (*viewRef).image = image;
            *pathRef = [path copy];
        }
        (*viewRef).frame = host.bounds;
        if (atBottom) [host sendSubviewToBack:*viewRef];
        else [host bringSubviewToFront:*viewRef];
        return;
    }
    SS16RemoveBackdropView(viewRef, hostRef, pathRef);
    UIImageView *iv = [[UIImageView alloc] initWithFrame:host.bounds];
    iv.image = image;
    iv.contentMode = UIViewContentModeScaleAspectFill;
    iv.clipsToBounds = YES;
    iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    iv.userInteractionEnabled = NO;
    if (atBottom) [host insertSubview:iv atIndex:0];
    else [host addSubview:iv];
    *viewRef = iv;
    *hostRef = host;
    *pathRef = [path copy];
    SS16TweakLog(@"backdrop installed host=%@ atBottom=%d bounds=%@",
                 NSStringFromClass([host class]), atBottom, NSStringFromCGRect(host.bounds));
}

// Replace the system wallpaper with the configured background image. The
// system poster views inside _SBWallpaperSecureWindow are hidden and covered
// by our own opaque background, which shows:
//   locked   -> lock scene background (lock/layer_far.jpg)
//   unlocked -> home scene background when the Home scene has layers,
//               otherwise the lock scene background
// Because the replacement lives inside the system wallpaper window itself,
// all SpringBoard wallpaper transitions (unlock swipe, app open/close, app
// switcher) move/scale our background together with the wallpaper, so the
// original system wallpaper is never exposed.
static void SS16SyncBackdrop(NSArray<UIWindow *> *windows) {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    BOOL lockOK = prefs.enabled && [prefs hasValidLayersForScene:SS16SceneTargetLock];
    BOOL homeOK = prefs.enabled && [prefs hasValidLayersForScene:SS16SceneTargetHome];
    if (!lockOK && !homeOK) {
        SS16RemoveBackdrop();
        return;
    }
    NSString *lockPath = lockOK ? [prefs layerPathForIndex:0 scene:SS16SceneTargetLock] : nil;
    NSString *homePath = homeOK ? [prefs layerPathForIndex:0 scene:SS16SceneTargetHome] : nil;
    UIWindow *wallpaperWindow = nil;
    UIView *homeWindow = nil;
    for (UIWindow *win in windows) {
        NSString *cls = NSStringFromClass([win class]);
        if ([cls isEqualToString:@"_SBWallpaperSecureWindow"]) wallpaperWindow = win;
        else if ([cls isEqualToString:@"SBHomeScreenWindow"]) homeWindow = win;
    }
    if (!homeWindow) homeWindow = SS16HomeScreenHost(windows);

    BOOL homeShowing = SS16HomeWindowVisible();
    // Lock background while the lock screen / CoverSheet is up; once the
    // unlock animation has finished (or when only Home layers exist) prefer
    // the Home scene background, falling back to the lock background.
    BOOL showHomeBg = homeShowing && (SS16CoverSheetCompletelyGone() || lockPath.length == 0);
    NSString *activePath = showHomeBg
        ? (homePath ?: lockPath)
        : (lockPath ?: (homeShowing ? homePath : nil));

    // 1. Replace the system wallpaper inside the system wallpaper window.
    if (wallpaperWindow && activePath.length > 0) {
        SS16SuppressSystemWallpaper(wallpaperWindow);
        SS16SyncBackdropView(wallpaperWindow, &gSS16WallBackdropView, &gSS16WallBackdropHost,
                             &gSS16WallBackdropPath, activePath, NO);
    } else {
        SS16RemoveBackdropView(&gSS16WallBackdropView, &gSS16WallBackdropHost, &gSS16WallBackdropPath);
        if (wallpaperWindow) SS16RestoreSuppressedWallpaper();
    }

    // 2. Safety net at the bottom of the Home screen window (behind icons and
    //    behind the Home parallax overlay) for moments when the wallpaper
    //    window itself is hidden or transitioning.
    if (homeWindow) {
        SS16SyncBackdropView(homeWindow, &gSS16HomeBackdropView, &gSS16HomeBackdropHost,
                             &gSS16HomeBackdropPath, activePath, YES);
    }
}

static void SS16SyncHomeOverlay(NSArray<UIWindow *> *windows) {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    if (!prefs.enabled || ![prefs hasValidLayersForScene:SS16SceneTargetHome]) {
        SS16RemoveOverlay(&gSS16HomeView, &gSS16HomeHostView, &gSS16HiddenHomeWallpaper);
        return;
    }
    // The Home screen window is hidden while locked and while an app is in the
    // foreground, but it is still the view that will show the Home layers.
    // Mount/update the overlay even then so applying from inside the App takes
    // effect the moment the user returns to the Home screen.
    UIView *host = nil;
    for (UIWindow *win in windows) {
        if ([NSStringFromClass([win class]) isEqualToString:@"SBHomeScreenWindow"]) {
            host = win;
            break;
        }
    }
    if (!host) host = SS16HomeScreenHost(windows);
    if (!host) return;
    BOOL unlocked = SS16HomeWindowVisible() || !SS16IsLocked();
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
    SS16RemoveBackdrop();
}

// Actually remove the lock overlay and hand over to the Home screen layers.
// The backdrop in the Home window already shows the lock background image,
// so removing the overlay can never expose the system's original wallpaper.
static void SS16FinishUnlockCleanup(NSString *reason) {
    if (gSS16UnlockTimer) {
        [gSS16UnlockTimer invalidate];
        gSS16UnlockTimer = nil;
    }
    gSS16LockSettled = NO;
    gSS16UnlockInProgress = YES;
    gSS16UnlockFadeStart = 0;
    gSS16UnlockFadeDone = NO;
    SS16TweakLog(@"unlock committed (%@) -> overlay removed", reason);
    SS16CleanupLock();
    SS16SyncHomeOverlay([UIApplication sharedApplication].windows);
    SS16SyncBackdrop([UIApplication sharedApplication].windows);
    gSS16LastSignature = nil;
    // The CoverSheet takes a few more frames to fully leave the screen after
    // the fade; drop the backdrop from the wallpaper window once it has so the
    // system Home wallpaper is visible again (underneath the Home overlay).
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSArray<UIWindow *> *wins = [UIApplication sharedApplication].windows;
        SS16SyncHomeOverlay(wins);
        SS16SyncBackdrop(wins);
    });
}

static void SS16MarkUnlock(NSString *reason) {
    if (SS16IsLocked() && !SS16HomeWindowVisible()) {
        // Unlock finished while still locked (lock-in false positive): restore
        // the overlay instead of leaving the lock scene torn down.
        if (gSS16UnlockTimer) {
            [gSS16UnlockTimer invalidate];
            gSS16UnlockTimer = nil;
        }
        gSS16UnlockInProgress = NO;
        gSS16LockSettled = NO;
        if (gSS16LockView) {
            gSS16LockView.alpha = 1.0;
            gSS16LockView.hidden = NO;
            [gSS16LockView startMotion];
        }
        SS16TweakLog(@"unlock aborted (%@): still locked, overlay restored", reason);
        SS16ScanAndInstall();
        return;
    }
    if (!SS16CoverSheetCompletelyGone()) {
        // Keep the lock scene opaque here. The monitor below fades it out
        // smoothly in sync with the Home screen appearing; snapping alpha to 0
        // from a notification arrives mid-swipe and reads as a blink.
        if (gSS16LockView) [gSS16LockView stopMotion];
        gSS16LockSettled = NO;
        gSS16UnlockInProgress = YES;
        NSArray<UIWindow *> *wins = [UIApplication sharedApplication].windows;
        SS16SyncHomeOverlay(wins);
        SS16SyncBackdrop(wins);
        SS16EnsureUnlockMonitor();
        return;
    }
    SS16FinishUnlockCleanup(reason);
}

// Watch an unlock transition frame by frame. The lock overlay stays fully
// opaque while the swipe starts, then cross-fades out (ease-out, ~0.26s) once
// the Home screen is actually taking over. The Home scene's own overlay is
// made visible underneath first, so the hand-over goes lock scene -> home
// scene directly (or -> lock background backdrop when no Home scene is set).
// The teardown + unhiding of the system lock wallpaper still waits until the
// CoverSheet is off screen. If the swipe bounces back, the overlay returns.
static void SS16EnsureUnlockMonitor(void) {
    if (gSS16UnlockTimer) return;
    gSS16UnlockStart = CFAbsoluteTimeGetCurrent();
    gSS16UnlockFadeStart = 0;
    gSS16UnlockFadeDone = NO;
    gSS16UnlockTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 60.0
                                                       repeats:YES
                                                         block:^(NSTimer *timer) {
        if (!gSS16LockView) {
            [timer invalidate];
            gSS16UnlockTimer = nil;
            return;
        }
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        double t = now - gSS16UnlockStart;
        BOOL homeVisible = SS16HomeWindowVisible();
        BOOL locked = SS16IsLocked();
        BOOL sheetGone = SS16CoverSheetCompletelyGone();
        BOOL unlocked = homeVisible || !locked;
        if (!unlocked) {
            // Home screen went away again before the fade committed (the swipe
            // bounced back): restore the lock scene opacity right away.
            if (gSS16UnlockFadeStart > 0) {
                gSS16UnlockFadeStart = 0;
                gSS16LockView.alpha = 1.0;
            }
            // Swipe released early / bounced back: bring the overlay fully back.
            if (t > 0.8 && locked && !homeVisible && !sheetGone && !SS16CoverSheetDismissed()) {
                [timer invalidate];
                gSS16UnlockTimer = nil;
                gSS16UnlockInProgress = NO;
                gSS16LockSettled = NO;
                gSS16UnlockFadeDone = NO;
                gSS16UnlockFadeStart = 0;
                gSS16LockView.alpha = 1.0;
                gSS16LockView.hidden = NO;
                [gSS16LockView startMotion];
                SS16TweakLog(@"unlock transition cancelled (still locked)");
                SS16ScanAndInstall();
                return;
            }
            if (t > 1.8) {
                [timer invalidate];
                gSS16UnlockTimer = nil;
                gSS16UnlockInProgress = NO;
                return;
            }
            return;
        }
        // Device is unlocking. On the first unlocked frame make sure the
        // replacement content behind the lock overlay is already mounted:
        // the Home scene overlay (with the Home layers) sits above the lock
        // background backdrop in the Home window.
        if (gSS16UnlockFadeStart <= 0) {
            NSArray<UIWindow *> *wins = [UIApplication sharedApplication].windows;
            SS16SyncHomeOverlay(wins);
            SS16SyncBackdrop(wins);
            gSS16UnlockFadeStart = now;
        }
        // Smooth ease-out cross-fade of the lock scene (0.26s) instead of an
        // abrupt disappearance.
        const double kFadeDuration = 0.26;
        double ft = now - gSS16UnlockFadeStart;
        if (ft < kFadeDuration) {
            double p = ft / kFadeDuration;
            double eased = 1.0 - (1.0 - p) * (1.0 - p);
            gSS16LockView.alpha = (CGFloat)(1.0 - eased);
            return;
        }
        gSS16LockView.alpha = 0.0;
        SS16FinishUnlockCleanup(@"cross-fade done");
    }];
}

// Only on a genuine unlock. During lock-in, gSS16LockSettled is NO (the
// Home window is still visible / CoverSheet still fading in), so the same
// window changes can never remove our overlay.
static void SS16BeginUnlock(NSString *reason) {
    BOOL homeVisible = SS16HomeWindowVisible();
    BOOL locked = SS16IsLocked();
    BOOL explicitUnlock = !locked;
    BOOL settledDismissal = gSS16LockSettled && (homeVisible || SS16CoverSheetDismissed());
    if (!explicitUnlock && !settledDismissal) {
        return;
    }
    gSS16LockSettled = NO;
    if (!gSS16LockView) {
        SS16FinishUnlockCleanup(reason);
        return;
    }
    if (!gSS16UnlockInProgress) {
        gSS16UnlockInProgress = YES;
        gSS16UnlockFadeDone = NO;
        SS16TweakLog(@"unlock begin (%@) -> fade out lock scene", reason);
    }
    [gSS16LockView stopMotion];
    // Make sure the replacement content is already mounted in the Home window
    // before the lock overlay fades away: the Home scene overlay (when set)
    // sits above the lock background backdrop.
    NSArray<UIWindow *> *wins = [UIApplication sharedApplication].windows;
    SS16SyncHomeOverlay(wins);
    SS16SyncBackdrop(wins);
    SS16EnsureUnlockMonitor();
}

static void SS16CancelUnlockFade(void) {
    if (gSS16UnlockTimer) {
        [gSS16UnlockTimer invalidate];
        gSS16UnlockTimer = nil;
        if (gSS16LockView) gSS16LockView.alpha = 1.0;
        SS16TweakLog(@"unlock transition cancelled");
    }
    gSS16UnlockInProgress = NO;
    gSS16UnlockFadeStart = 0;
    gSS16UnlockFadeDone = NO;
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
    // Home wallpaper replacement + overlay are independent of the lock-screen
    // unlock fade latch.
    SS16SyncBackdrop(windows);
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
    SS16SyncBackdrop(windows);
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
        // A committed draft may replace the image files of an existing overlay,
        // and per-scene strength / smoothing / alignment / dead zone /
        // foreground position may have changed: re-apply on both overlays.
        [gSS16LockView refreshFromPreferences];
        [gSS16HomeView refreshFromPreferences];
        // Drop cached backdrop images so a committed draft is picked up.
        gSS16WallBackdropPath = nil;
        gSS16HomeBackdropPath = nil;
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
            // Still locked. If an unlock monitor is running (swipe in
            // progress), let it decide whether the swipe completes or bounces
            // back; cancelling here would restore the wallpaper mid-swipe.
            if (gSS16UnlockTimer) return;
            // Any earlier unlock signal was a lock-in animation false positive
            // or a cancelled swipe. Restore the overlay and clear the latch so
            // the plugin never disappears after locking.
            SS16CancelUnlockFade();
            gSS16UnlockInProgress = NO;
            if (gSS16LockView) {
                gSS16LockView.alpha = 1.0;
                gSS16LockView.hidden = NO;
                if (SS16Preferences.sharedInstance.enabled) {
                    [gSS16LockView startMotion];
                }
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
            // Do not cancel an in-flight unlock transition: lockcomplete also
            // fires around unlock on iOS 16.2. Let the monitor finish or
            // cancel on its own.
            if (gSS16UnlockTimer) {
                SS16TweakLog(@"lockcomplete during unlock transition -> monitor keeps running");
                return;
            }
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
static IMP origHomeWillAppear = NULL;
static IMP origHomeDidAppear = NULL;

static void SS16HookHomeWillAppear(id self, SEL _cmd, BOOL animated) {
    if (origHomeWillAppear) ((void (*)(id, SEL, BOOL))origHomeWillAppear)(self, _cmd, animated);
    // Returning to the Home screen from an app: make sure the Home scene
    // overlay exists even if no lock/unlock cycle happened since applying.
    SS16ScanAndInstall();
}

static void SS16HookHomeDidAppear(id self, SEL _cmd, BOOL animated) {
    if (origHomeDidAppear) ((void (*)(id, SEL, BOOL))origHomeDidAppear)(self, _cmd, animated);
    SS16ScanAndInstall();
}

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
    // While the CoverSheet is still on screen during an unlock swipe, tearing
    // the overlay down here would unhide the system wallpaper mid-animation.
    if (!gSS16UnlockInProgress || SS16CoverSheetCompletelyGone()) {
        SS16CleanupLock();
    }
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
    Class homeCls = objc_getClass("SBHomeScreenViewController");
    if (homeCls) {
        SS16ReplaceMethod(homeCls, @selector(viewWillAppear:), (IMP)SS16HookHomeWillAppear, &origHomeWillAppear);
        SS16ReplaceMethod(homeCls, @selector(viewDidAppear:), (IMP)SS16HookHomeDidAppear, &origHomeDidAppear);
    } else {
        SS16TweakLog(@"SBHomeScreenViewController not registered yet");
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

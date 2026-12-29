#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

extern NSString *const SS16PrefsPath;
extern NSString *const SS16AssetsDir;
extern NSString *const SS16PrefsChangedDarwinNotification;
extern NSString *const SS16PrefsChangedNotification;
extern NSString *const SS16RestoreDarwinNotification;
extern NSString *const SS16WallpaperBackupDir;

@interface SS16Preferences : NSObject

+ (instancetype)sharedInstance;
- (void)reload;
- (void)save;

@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL applyToLockScreen;   // show parallax on the lock screen
@property (nonatomic, assign) BOOL applyToHomeScreen;   // show parallax on the home screen
@property (nonatomic, assign) CGFloat parallaxStrength; // max foreground shift in points, 0..40
@property (nonatomic, assign) CGFloat tiltAngle;        // max 3D rotation in degrees, 0..6
@property (nonatomic, assign) CGFloat backgroundBlur;   // blur radius for far layer, 0..30
@property (nonatomic, assign) CGFloat deadZone;         // radians ignored around level, 0..0.15
@property (nonatomic, assign) CGFloat smoothing;        // low-pass factor, 0.05..1.0
@property (nonatomic, assign) CGFloat alignTiltDeg;     // sensor tilt (deg from horizontal) where near/far coincide
@property (nonatomic, assign) BOOL pauseWhenScreenOff;
@property (nonatomic, assign) NSInteger layerMode;      // 0 = none, 1 = 2-layer, 2 = 3-layer

- (NSString *)layerPathForIndex:(NSInteger)index; // 0 = far, 1 = mid, 2 = near
- (BOOL)hasValidLayers;

/// Capture the original SpringBoard lock wallpaper bitmaps once, before the
/// tweak is ever applied, so uninstalling can restore them byte-for-byte.
+ (BOOL)backupSystemWallpaperIfNeeded;
/// Restore the captured lock wallpaper bitmaps. Returns NO if no backup exists.
+ (BOOL)restoreSystemWallpaper;
/// Delete generated layers / imported base / prefs and notify SpringBoard to
/// drop the injected parallax view immediately.
+ (void)clearGeneratedAssets;
/// Ask the running tweak to remove its injected view and restore the wallpaper.
+ (void)requestTweakRestore;

@end

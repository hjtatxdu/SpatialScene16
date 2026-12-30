#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, SS16SceneTarget) {
    SS16SceneTargetLock = 0,
    SS16SceneTargetHome = 1
};

extern NSString *const SS16AssetsDir;
extern NSString *const SS16PrefsPath;
extern NSString *const SS16PrefsChangedDarwinNotification;
extern NSString *const SS16PrefsChangedNotification;
extern NSString *const SS16RestoreDarwinNotification;
extern NSString *const SS16WallpaperBackupDir;

@interface SS16Preferences : NSObject

+ (instancetype)sharedInstance;
- (void)reload;
/// Persist settings and notify SpringBoard to apply them immediately.
- (void)save;
/// Persist settings without touching the live wallpaper (used for UI state).
- (void)saveWithoutApplying;

@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL applyToLockScreen;   // show parallax on the lock screen
@property (nonatomic, assign) BOOL applyToHomeScreen;   // show parallax on the home screen
/// Legacy global accessors (mapped to activeEditScene). New code should use
/// the per-scene accessors below so Lock and Home never interfere.
@property (nonatomic, assign) CGFloat parallaxStrength; // max foreground shift in points, 0..60
@property (nonatomic, assign) CGFloat tiltAngle;        // max 3D rotation in degrees, 0..6
@property (nonatomic, assign) CGFloat backgroundBlur;   // blur radius for far layer, 0..30
@property (nonatomic, assign) CGFloat deadZone;         // radians ignored around level, 0..0.15
@property (nonatomic, assign) CGFloat smoothing;        // low-pass factor, 0.05..1.0
@property (nonatomic, assign) CGFloat alignTiltDeg;     // sensor tilt (deg from horizontal) where near/far coincide
@property (nonatomic, assign) BOOL pauseWhenScreenOff;
@property (nonatomic, assign) NSInteger layerMode;      // legacy accessor for lock scene
@property (nonatomic, assign) SS16SceneTarget activeEditScene;

+ (NSString *)sceneDisplayName:(SS16SceneTarget)scene;

/// Per-scene effect parameters. Lock screen and Home screen keep separate
/// values so adjusting one never changes the other.
- (CGFloat)parallaxStrengthForScene:(SS16SceneTarget)scene;
- (void)setParallaxStrength:(CGFloat)value forScene:(SS16SceneTarget)scene;
- (CGFloat)smoothingForScene:(SS16SceneTarget)scene;
- (void)setSmoothing:(CGFloat)value forScene:(SS16SceneTarget)scene;
- (CGFloat)alignTiltDegForScene:(SS16SceneTarget)scene;
- (void)setAlignTiltDeg:(CGFloat)value forScene:(SS16SceneTarget)scene;
- (CGFloat)deadZoneForScene:(SS16SceneTarget)scene;
- (void)setDeadZone:(CGFloat)value forScene:(SS16SceneTarget)scene;
/// Foreground position offset in reference points (measured on a 430pt-wide
/// screen; renderers scale it to their own view width). (0,0) = native alignment.
- (CGPoint)foregroundOffsetForScene:(SS16SceneTarget)scene;
- (void)setForegroundOffset:(CGPoint)offset forScene:(SS16SceneTarget)scene;
/// Foreground / background size multipliers per scene (1.0 = default fit).
/// Foreground range 0.5..2.0, background range 0.7..1.8.
- (CGFloat)foregroundScaleForScene:(SS16SceneTarget)scene;
- (void)setForegroundScale:(CGFloat)value forScene:(SS16SceneTarget)scene;
- (CGFloat)backgroundScaleForScene:(SS16SceneTarget)scene;
- (void)setBackgroundScale:(CGFloat)value forScene:(SS16SceneTarget)scene;

/// Lock and Home screens keep completely separate layer sets, each with a
/// staged draft directory. Generated images go to the draft first; only
/// "立即应用" commits them into the active directory.
- (NSString *)assetsDirForScene:(SS16SceneTarget)scene draft:(BOOL)draft;
- (NSString *)layerPathForIndex:(NSInteger)index scene:(SS16SceneTarget)scene draft:(BOOL)draft;
- (NSString *)layerPathForIndex:(NSInteger)index scene:(SS16SceneTarget)scene;
- (NSString *)layerPathForIndex:(NSInteger)index; // legacy, lock applied layer
- (BOOL)hasValidLayersForScene:(SS16SceneTarget)scene;
- (BOOL)hasForegroundForScene:(SS16SceneTarget)scene;     // near layer present (NO = background-only)
- (BOOL)hasDraftForegroundForScene:(SS16SceneTarget)scene;
- (BOOL)hasDraftLayersForScene:(SS16SceneTarget)scene;
- (BOOL)hasAnyDraftLayers;
- (BOOL)hasValidLayers; // legacy, lock applied layer
- (NSInteger)layerModeForScene:(SS16SceneTarget)scene;
- (void)setLayerMode:(NSInteger)mode forScene:(SS16SceneTarget)scene;

/// Copy staged drafts of a scene into its active directory and enable it.
- (void)commitDraftForScene:(SS16SceneTarget)scene;
/// Commit all staged drafts (used by the App's "立即应用" button).
- (void)commitAllDrafts;
/// Throw away staged drafts without touching the active wallpaper.
- (void)discardDrafts;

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

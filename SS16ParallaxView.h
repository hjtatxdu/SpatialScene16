#import <UIKit/UIKit.h>
#import "SS16Preferences.h"

NS_ASSUME_NONNULL_BEGIN

/// CoreMotion-driven 2.5D / 3D parallax renderer for the lock screen / Home wallpaper.
@interface SS16ParallaxView : UIView

/// YES for the in-app preview (always visible regardless of the lock screen switch).
@property (nonatomic, assign) BOOL previewMode;

/// YES for the Home screen instance: it is allowed to animate while unlocked
/// and does not trigger the lock-screen unlock transition.
@property (nonatomic, assign) BOOL homeScreenMode;

/// Which independent layer set to render (lock screen vs Home screen).
/// Setting homeScreenMode updates this automatically unless set explicitly.
@property (nonatomic, assign) SS16SceneTarget sceneTarget;

/// YES for in-app previews: read staged drafts when present, falling back to
/// the applied layers of the same scene. Live SpringBoard overlays always use NO.
@property (nonatomic, assign) BOOL useDraftLayers;

- (void)reloadLayers;
/// Reload layers from disk and re-apply the scene's parameters immediately
/// (used after preferences / drafts changed).
- (void)refreshFromPreferences;
/// Parameters (strength, smoothing, alignment, dead zone, foreground offset)
/// changed without touching the layer images: re-apply on the next tick.
- (void)refreshParameters;
- (void)startMotion;
- (void)stopMotion;
- (void)ss16_dumpState;

@end

NS_ASSUME_NONNULL_END

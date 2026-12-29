#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// CoreMotion-driven 2.5D / 3D parallax renderer for the lock screen wallpaper.
@interface SS16ParallaxView : UIView

/// YES for the in-app preview (always visible regardless of the lock screen switch).
@property (nonatomic, assign) BOOL previewMode;

- (void)reloadLayers;
- (void)startMotion;
- (void)stopMotion;
- (void)ss16_dumpState;

@end

NS_ASSUME_NONNULL_END

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "SS16Preferences.h"

NS_ASSUME_NONNULL_BEGIN

/// Generates the layered images consumed by SS16ParallaxView and writes them to SS16AssetsDir.
@interface SS16DepthProcessor : NSObject

/// 2-layer mode using iOS 16 on-device Vision person segmentation (person / pet subjects).
+ (void)generateLayersFromImage:(UIImage *)image
                     completion:(void (^)(BOOL success, NSString * _Nullable message))completion;

/// 2-layer mode using a user-supplied transparent foreground cutout PNG.
+ (void)generateLayersFromImage:(UIImage *)image
                 foregroundPNG:(UIImage *)foreground
                     completion:(void (^)(BOOL success, NSString * _Nullable message))completion;

/// 3-layer mode using a grayscale depth map (white = near, black = far).
+ (void)generateLayersFromImage:(UIImage *)image
                     depthImage:(UIImage *)depthImage
                     completion:(void (^)(BOOL success, NSString * _Nullable message))completion;

/// Manual 2-layer mode: the user picks a transparent foreground PNG and a
/// background photo separately. No automatic segmentation or Vision needed.
/// Writes to the staged draft directory for the given scene; the live wallpaper
/// is untouched until the user taps "立即应用".
+ (void)generateLayersFromBackground:(UIImage *)background
                          foreground:(UIImage *)foreground
                               scene:(SS16SceneTarget)scene
                               draft:(BOOL)draft
                          completion:(void (^)(BOOL success, NSString * _Nullable message))completion;

/// Legacy convenience wrapper: writes a draft for the currently edited scene.
+ (void)generateLayersFromBackground:(UIImage *)background
                          foreground:(UIImage *)foreground
                          completion:(void (^)(BOOL success, NSString * _Nullable message))completion;

/// Background-only wallpaper: no foreground cutout is required. The far layer
/// carries the full background; mid/near layers are removed.
+ (void)generateBackgroundOnly:(UIImage *)background
                         scene:(SS16SceneTarget)scene
                         draft:(BOOL)draft
                    completion:(void (^)(BOOL success, NSString * _Nullable message))completion;

@end

NS_ASSUME_NONNULL_END

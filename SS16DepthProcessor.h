#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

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
+ (void)generateLayersFromBackground:(UIImage *)background
                          foreground:(UIImage *)foreground
                          completion:(void (^)(BOOL success, NSString * _Nullable message))completion;

@end

NS_ASSUME_NONNULL_END

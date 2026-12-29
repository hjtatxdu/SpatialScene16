#import "SS16DepthProcessor.h"
#import "SS16Preferences.h"
#import <Vision/Vision.h>
#import <CoreVideo/CoreVideo.h>
#import <Accelerate/Accelerate.h>

static void SS16FreeMaskData(void *info, const void *data, size_t size) {
    free((void *)data);
}

// Diagnostics are disabled in release builds: no log files are created on the device.
static void SS16LogDiagnostic(NSString *text) {
    (void)text;
}

@interface SS16DepthProcessor ()
+ (BOOL)ss16_imageHasContent:(UIImage *)image;
+ (BOOL)ss16_alphaMaskHasForeground:(nullable CGImageRef)mask;
+ (void)ss16_dilateMask:(uint8_t *)mask width:(size_t)w height:(size_t)h radius:(size_t)radius;
+ (void)ss16_inpaintHoleInRGBA:(uint8_t *)rgba mask:(uint8_t *)mask width:(size_t)w height:(size_t)h;
+ (void)ss16_softenAlphaOnly:(uint8_t *)rgba width:(size_t)w height:(size_t)h;
+ (void)ss16_removeWhiteMatte:(uint8_t *)rgba width:(size_t)w height:(size_t)h;
+ (void)ss16_writeTwoLayerBase:(UIImage *)base
                     alphaMask:(CGImageRef)alphaMask
                          size:(CGSize)size
                         scene:(SS16SceneTarget)scene
                         draft:(BOOL)draft;
@end

@implementation SS16DepthProcessor

#pragma mark - Public

+ (void)generateLayersFromBackground:(UIImage *)background
                          foreground:(UIImage *)foreground
                          completion:(void (^)(BOOL, NSString * _Nullable))completion {
    [self generateLayersFromBackground:background
                            foreground:foreground
                                 scene:[SS16Preferences sharedInstance].activeEditScene
                                 draft:YES
                            completion:completion];
}

+ (void)generateLayersFromBackground:(UIImage *)background
                          foreground:(UIImage *)foreground
                               scene:(SS16SceneTarget)scene
                               draft:(BOOL)draft
                          completion:(void (^)(BOOL, NSString * _Nullable))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGSize size = [self ss16_outputSize];
        if (!background || !foreground || background.size.width <= 0 || background.size.height <= 0
            || foreground.size.width <= 0 || foreground.size.height <= 0) {
            [self ss16_finish:completion success:NO message:@"背景或前景图片无法解码，请换一张图片重试"];
            return;
        }
        // One shared pixels-per-point scale for both layers so the cutout and
        // its background stay pixel-aligned in the neutral position.
        CGFloat scale = MAX(size.width / background.size.width, size.height / background.size.height);
        CGRect(^centeredRect)(CGSize) = ^CGRect(CGSize imgSize) {
            CGFloat w = imgSize.width * scale;
            CGFloat h = imgSize.height * scale;
            return CGRectMake((size.width - w) / 2.0, (size.height - h) / 2.0, w, h);
        };
        CGRect baseRect = centeredRect(background.size);
        CGRect fgRect = centeredRect(foreground.size);
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
        format.scale = 1.0;
        format.opaque = NO;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
        UIImage *base = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [background drawInRect:baseRect];
        }];
        UIImage *fg = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [foreground drawInRect:fgRect];
        }];
        if (!base || !fg || ![self ss16_imageHasContent:base]) {
            [self ss16_finish:completion success:NO message:@"背景或前景图片无法解码，请换一张图片重试"];
            return;
        }
        size_t w = (size_t)round(size.width);
        size_t h = (size_t)round(size.height);
        uint8_t *basePx = [self ss16_rgbaBytesFromImage:base size:size];
        uint8_t *fgPx = [self ss16_rgbaBytesFromImage:fg size:size];
        if (!basePx || !fgPx) {
            free(basePx); free(fgPx);
            [self ss16_finish:completion success:NO message:@"读取图片像素失败，请换一张图片重试"];
            return;
        }
        SS16Preferences *prefs = SS16Preferences.sharedInstance;
        BOOL autoCut = NO;
        // Inspect the ORIGINAL foreground, not the full-canvas render (an
        // aspect-ratio letterbox would otherwise look like fake transparency).
        // A PNG that already carries a transparent background is used verbatim:
        // keep its alpha channel untouched, no auto cutout, no white-matte
        // removal and no alpha blur that could eat white clothing or edges.
        BOOL sourceHasAlpha = [self ss16_imageHasTransparency:foreground];
        if (!sourceHasAlpha) {
            CGImageRef autoMask = [self ss16_cpuForegroundMaskFromImage:fg size:size];
            if (autoMask && [self ss16_alphaMaskHasForeground:autoMask]) {
                uint8_t *maskPx = [self ss16_rgbaBytesFromImage:[UIImage imageWithCGImage:autoMask] size:size];
                if (maskPx) {
                    for (size_t i = 0; i < w * h; i++) {
                        // Never turn transparent canvas / letterbox margins
                        // into opaque pixels: that produced black patches
                        // where the elliptical prior overlapped empty space.
                        uint8_t srcA = fgPx[i * 4 + 3];
                        uint8_t a = (uint8_t)(maskPx[i * 4 + 3] * srcA / 255);
                        fgPx[i * 4 + 0] = (uint8_t)(fgPx[i * 4 + 0] * a / 255);
                        fgPx[i * 4 + 1] = (uint8_t)(fgPx[i * 4 + 1] * a / 255);
                        fgPx[i * 4 + 2] = (uint8_t)(fgPx[i * 4 + 2] * a / 255);
                        fgPx[i * 4 + 3] = a;
                    }
                    free(maskPx);
                    autoCut = YES;
                }
                CGImageRelease(autoMask);
            } else {
                if (autoMask) CGImageRelease(autoMask);
            }
            // Remove near-white studio/paper backdrops that touch the canvas
            // border (and any 1px white matte halo around the cutout) only for
            // opaque sources where the CPU foreground fallback was involved.
            [self ss16_removeWhiteMatte:fgPx width:w height:h];
            // Soften ONLY the silhouette alpha. Never fade rectangular canvas
            // edges: a full-width horizontal alpha gradient became a visible
            // moving line.
            [self ss16_softenAlphaOnly:fgPx width:w height:h];
        }

        // Only auto-cut opaque foregrounds need the far layer patched: their
        // silhouette may also be present in the background photo, so removing
        // it prevents a ghost double image on tilt. A foreground PNG that
        // already carries transparency is composited verbatim — touching the
        // far layer would destroy the aligned background artwork (e.g. a red
        // star drawn on both layers) and violates "no edge analysis".
        if (autoCut) {
            uint8_t *hole = malloc(w * h);
            if (hole) {
                for (size_t i = 0; i < w * h; i++) hole[i] = (fgPx[i * 4 + 3] > 24) ? 255 : 0;
                [self ss16_dilateMask:hole width:w height:h radius:15];
                [self ss16_inpaintHoleInRGBA:basePx mask:hole width:w height:h];
                free(hole);
            }
        }
        for (size_t i = 0; i < w * h; i++) basePx[i * 4 + 3] = 255;

        CGImageRef farCG = [self ss16_makeRGBAImage:basePx width:w height:h];
        CGImageRef nearCG = [self ss16_makeRGBAImage:fgPx width:w height:h];
        UIImage *far = farCG ? [UIImage imageWithCGImage:farCG] : nil;
        UIImage *softFG = nearCG ? [UIImage imageWithCGImage:nearCG] : nil;
        if (farCG) CGImageRelease(farCG);
        if (nearCG) CGImageRelease(nearCG);
        BOOL ok = far && softFG
               && [self ss16_saveImage:far path:[prefs layerPathForIndex:0 scene:scene draft:draft] JPEG:YES]
               && [self ss16_saveImage:nil path:[prefs layerPathForIndex:1 scene:scene draft:draft] JPEG:NO]
               && [self ss16_saveImage:softFG path:[prefs layerPathForIndex:2 scene:scene draft:draft] JPEG:NO];
        if (ok && !draft) {
            [prefs setLayerMode:1 forScene:scene];
            [prefs saveWithoutApplying];
        }
        NSString *sceneName = [SS16Preferences sceneDisplayName:scene];
        NSString *msg = !ok ? @"写入分层壁纸失败"
            : (draft ? [NSString stringWithFormat:@"已合成%@分层草稿，预览已更新；点「立即应用」后生效", sceneName]
                     : [NSString stringWithFormat:@"已合成并应用到%@：倾斜手机查看视差", sceneName]);
        [self ss16_finish:completion success:ok message:msg];
    });
}

+ (void)generateBackgroundOnly:(UIImage *)background
                         scene:(SS16SceneTarget)scene
                         draft:(BOOL)draft
                    completion:(void (^)(BOOL, NSString * _Nullable))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGSize size = [self ss16_outputSize];
        if (!background || background.size.width <= 0 || background.size.height <= 0) {
            [self ss16_finish:completion success:NO message:@"背景图片无法解码，请换一张图片重试"];
            return;
        }
        CGFloat scale = MAX(size.width / background.size.width, size.height / background.size.height);
        CGRect rect = CGRectMake((size.width - background.size.width * scale) / 2.0,
                                 (size.height - background.size.height * scale) / 2.0,
                                 background.size.width * scale,
                                 background.size.height * scale);
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
        format.scale = 1.0;
        format.opaque = YES;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
        UIImage *far = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [background drawInRect:rect];
        }];
        SS16Preferences *prefs = SS16Preferences.sharedInstance;
        BOOL ok = far != nil
               && [self ss16_saveImage:far path:[prefs layerPathForIndex:0 scene:scene draft:draft] JPEG:YES]
               && [self ss16_saveImage:nil path:[prefs layerPathForIndex:1 scene:scene draft:draft] JPEG:NO]
               && [self ss16_saveImage:nil path:[prefs layerPathForIndex:2 scene:scene draft:draft] JPEG:NO];
        if (ok && !draft) {
            [prefs setLayerMode:1 forScene:scene];
            [prefs saveWithoutApplying];
        }
        NSString *sceneName = [SS16Preferences sceneDisplayName:scene];
        NSString *msg = !ok ? @"写入背景壁纸失败"
            : (draft ? [NSString stringWithFormat:@"已生成%@纯背景草稿，点「立即应用」后生效", sceneName]
                     : [NSString stringWithFormat:@"已应用%@纯背景壁纸", sceneName]);
        [self ss16_finish:completion success:ok message:msg];
    });
}

+ (void)generateLayersFromImage:(UIImage *)image
                     completion:(void (^)(BOOL, NSString * _Nullable))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGSize size = [self ss16_outputSize];
        UIImage *base = [self ss16_aspectFill:image toSize:size];
        CGImageRef baseCG = base.CGImage;
        if (!baseCG) {
            [self ss16_finish:completion success:NO message:@"无法读取图片像素"];
            return;
        }
        if (![self ss16_imageHasContent:base]) {
            SS16LogDiagnostic(@"2A ABORT: base image decoded blank (corrupted source)");
            [self ss16_finish:completion success:NO message:@"底图解码后为空白（图片可能已损坏），请换一张照片重试"];
            return;
        }

        // On jailbroken iOS 16 the Espresso / Neural Engine backend can fail for
        // one model or compute stage while another still works. Try every combination.
        NSArray<NSNumber *> *qualities = @[
            @(VNGeneratePersonSegmentationRequestQualityLevelFast),
            @(VNGeneratePersonSegmentationRequestQualityLevelBalanced),
            @(VNGeneratePersonSegmentationRequestQualityLevelAccurate)
        ];
        NSArray<NSNumber *> *cpuModes = @[@YES, @NO];
        VNPixelBufferObservation *observation = nil;
        NSString *lastError = nil;
        NSMutableArray<NSString *> *attempts = [NSMutableArray array];
        for (NSNumber *quality in qualities) {
            for (NSNumber *cpuOnly in cpuModes) {
                VNGeneratePersonSegmentationRequest *request = [[VNGeneratePersonSegmentationRequest alloc] init];
                request.qualityLevel = quality.integerValue;
                request.usesCPUOnly = cpuOnly.boolValue;
                VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:baseCG options:@{}];
                NSError *error = nil;
                BOOL ok = [handler performRequests:@[request] error:&error];
                VNPixelBufferObservation *obs = request.results.firstObject;
                NSString *tag = [NSString stringWithFormat:@"quality=%@ cpuOnly=%@", quality, cpuOnly];
                if (ok && obs && obs.pixelBuffer && [self ss16_pixelBufferHasForeground:obs.pixelBuffer]) {
                    observation = obs;
                    SS16LogDiagnostic([NSString stringWithFormat:@"2A OK (%@)", tag]);
                    break;
                }
                NSString *detail = error.localizedDescription;
                if (detail.length == 0) {
                    detail = (obs && obs.pixelBuffer) ? @"蒙版全黑（无人物）" : @"未返回人物蒙版";
                }
                lastError = detail;
                [attempts addObject:[NSString stringWithFormat:@"%@: %@", tag, detail]];
                SS16LogDiagnostic([NSString stringWithFormat:@"2A FAIL (%@): %@", tag, detail]);
            }
            if (observation) break;
        }
        CGImageRef alphaMask = NULL;
        BOOL usedCPUFallback = NO;
        if (observation) {
            alphaMask = [self ss16_alphaFromPixelBuffer:observation.pixelBuffer size:size];
            if (![self ss16_alphaMaskHasForeground:alphaMask]) {
                CGImageRelease(alphaMask);
                alphaMask = NULL;
                SS16LogDiagnostic(@"2A VISION MASK EMPTY -> CPU FALLBACK");
            }
        } else {
            SS16LogDiagnostic([NSString stringWithFormat:@"2A ALL FAILED: %@", [attempts componentsJoinedByString:@" | "]]);
        }
        if (!alphaMask) {
            alphaMask = [self ss16_cpuForegroundMaskFromImage:base size:size];
            if (alphaMask && [self ss16_alphaMaskHasForeground:alphaMask]) {
                usedCPUFallback = YES;
                SS16LogDiagnostic(@"2A CPU FALLBACK OK");
            } else {
                CGImageRelease(alphaMask);
                NSString *msg = [NSString stringWithFormat:@"自动分割失败（%lu 种组合均失败）：%@。可改用「2B 导入透明前景 PNG」或「2C 导入灰度深度图」",
                                 (unsigned long)attempts.count, lastError ?: @"未知原因"];
                [self ss16_finish:completion success:NO message:msg];
                return;
            }
        }

        SS16SceneTarget scene = [SS16Preferences sharedInstance].activeEditScene;
        [self ss16_writeTwoLayerBase:base alphaMask:alphaMask size:size scene:scene draft:YES];
        CGImageRelease(alphaMask);
        NSString *okMsg = usedCPUFallback
            ? @"已生成 2 层空间视差壁纸（CPU 前景分割，人物前景 + 模糊背景）"
            : @"已生成 2 层空间视差壁纸（人物前景 + 模糊背景）";
        [self ss16_finish:completion success:YES message:okMsg];
    });
}

+ (void)generateLayersFromImage:(UIImage *)image
                 foregroundPNG:(UIImage *)foreground
                     completion:(void (^)(BOOL, NSString * _Nullable))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGSize size = [self ss16_outputSize];
        UIImage *base = [self ss16_aspectFill:image toSize:size];
        UIImage *scaledFG = [self ss16_aspectFill:foreground toSize:size];
        CGImageRef alphaMask = [self ss16_alphaChannelOfImage:scaledFG size:size];
        if (!alphaMask) {
            [self ss16_finish:completion success:NO message:@"前景 PNG 没有有效透明通道"];
            return;
        }
        SS16SceneTarget scene = [SS16Preferences sharedInstance].activeEditScene;
        [self ss16_writeTwoLayerBase:base alphaMask:alphaMask size:size scene:scene draft:YES];
        CGImageRelease(alphaMask);
        [self ss16_finish:completion success:YES message:@"已生成 2 层空间视差壁纸（自定义前景 + 模糊背景）"];
    });
}

+ (void)generateLayersFromImage:(UIImage *)image
                     depthImage:(UIImage *)depthImage
                     completion:(void (^)(BOOL, NSString * _Nullable))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGSize size = [self ss16_outputSize];
        UIImage *base = [self ss16_aspectFill:image toSize:size];
        UIImage *gray = [self ss16_aspectFill:depthImage toSize:size];
        CGImageRef grayCG = [self ss16_grayImage:gray size:size];
        if (!grayCG) {
            [self ss16_finish:completion success:NO message:@"无法读取深度图"];
            return;
        }

        // 3 planes: far = full blurred base, mid = depth >= 0.34, near = depth >= 0.67
        UIImage *far = [self ss16_blurredBase:base blur:SS16Preferences.sharedInstance.backgroundBlur size:size];
        CGImageRef midAlpha = [self ss16_alphaMaskFromGrayCGImage:grayCG lower:0.34 upper:2.0 size:size];
        CGImageRef nearAlpha = [self ss16_alphaMaskFromGrayCGImage:grayCG lower:0.67 upper:2.0 size:size];
        UIImage *mid = [self ss16_applyAlphaMask:midAlpha toImage:base size:size];
        UIImage *near = [self ss16_applyAlphaMask:nearAlpha toImage:base size:size];
        CGImageRelease(grayCG);
        CGImageRelease(midAlpha);
        CGImageRelease(nearAlpha);

        SS16Preferences *prefs = SS16Preferences.sharedInstance;
        SS16SceneTarget scene = prefs.activeEditScene;
        BOOL ok = [self ss16_saveImage:far path:[prefs layerPathForIndex:0 scene:scene draft:YES] JPEG:YES]
               && [self ss16_saveImage:mid path:[prefs layerPathForIndex:1 scene:scene draft:YES] JPEG:NO]
               && [self ss16_saveImage:near path:[prefs layerPathForIndex:2 scene:scene draft:YES] JPEG:NO];
        if (ok) {
            [prefs setLayerMode:2 forScene:scene];
            [prefs saveWithoutApplying];
        }
        [self ss16_finish:completion success:ok message:ok ? @"已生成 3 层深度草稿，点「立即应用」后生效" : @"写入分层壁纸失败"];
    });
}

#pragma mark - Two-layer output

+ (void)ss16_writeTwoLayerBase:(UIImage *)base
                     alphaMask:(CGImageRef)alphaMask
                          size:(CGSize)size
                         scene:(SS16SceneTarget)scene
                         draft:(BOOL)draft {
    // Pure CoreGraphics / vImage compositing. Creating CIContext on a background
    // queue crashes CoreImage's EAGL context setup (SIGSEGV at 0x0) on iOS 16.2.
    UIImage *far = [self ss16_blurredBase:base blur:SS16Preferences.sharedInstance.backgroundBlur size:size];
    UIImage *near = [self ss16_applyAlphaMask:alphaMask toImage:base size:size];

    // Keep the foreground sharp on the far layer while blurring the background:
    // equivalent to blending blurred + base*mask.
    UIImage *farFilled = far;
    if (near) {
        UIGraphicsBeginImageContextWithOptions(size, NO, 1.0);
        [far drawInRect:CGRectMake(0, 0, size.width, size.height)];
        [near drawInRect:CGRectMake(0, 0, size.width, size.height)];
        UIImage *composed = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        if (composed) farFilled = composed;
    }

    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    [self ss16_saveImage:farFilled path:[prefs layerPathForIndex:0 scene:scene draft:draft] JPEG:YES];
    [self ss16_saveImage:nil path:[prefs layerPathForIndex:1 scene:scene draft:draft] JPEG:NO];
    [self ss16_saveImage:near path:[prefs layerPathForIndex:2 scene:scene draft:draft] JPEG:NO];
    if (!draft) {
        [prefs setLayerMode:1 forScene:scene];
        [prefs saveWithoutApplying];
    }
}

#pragma mark - Vision mask utilities

+ (BOOL)ss16_pixelBufferHasForeground:(CVPixelBufferRef)pixelBuffer {
    if (!pixelBuffer) return NO;
    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    void *base = CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t w = CVPixelBufferGetWidth(pixelBuffer);
    size_t h = CVPixelBufferGetHeight(pixelBuffer);
    size_t bpr = CVPixelBufferGetBytesPerRow(pixelBuffer);
    OSType fmt = CVPixelBufferGetPixelFormatType(pixelBuffer);
    BOOL found = NO;
    if (base && w > 0 && h > 0) {
        if (fmt == kCVPixelFormatType_OneComponent8) {
            uint8_t *row = (uint8_t *)base;
            for (size_t y = 0; y < h && !found; y++) {
                uint8_t *p = row + y * bpr;
                for (size_t x = 0; x < w; x++) {
                    if (p[x] > 40) { found = YES; break; }
                }
            }
        } else {
            found = YES;
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    return found;
}

+ (CGImageRef)ss16_alphaFromPixelBuffer:(CVPixelBufferRef)pixelBuffer size:(CGSize)size {
    if (!pixelBuffer) return NULL;
    size_t dw = (size_t)size.width;
    size_t dh = (size_t)size.height;
    if (dw == 0 || dh == 0) return NULL;

    CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    void *base = CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t sw = CVPixelBufferGetWidth(pixelBuffer);
    size_t sh = CVPixelBufferGetHeight(pixelBuffer);
    size_t bpr = CVPixelBufferGetBytesPerRow(pixelBuffer);
    OSType fmt = CVPixelBufferGetPixelFormatType(pixelBuffer);

    uint8_t *dst = calloc(dw * dh * 4, 1);
    if (!dst) {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        return NULL;
    }
    if (base && sw > 0 && sh > 0) {
        for (size_t y = 0; y < dh; y++) {
            size_t sy = MIN(sh - 1, (size_t)((y + 0.5) * sh / dh));
            for (size_t x = 0; x < dw; x++) {
                size_t sx = MIN(sw - 1, (size_t)((x + 0.5) * sw / dw));
                uint8_t a = 0;
                if (fmt == kCVPixelFormatType_OneComponent8) {
                    a = ((uint8_t *)base)[sy * bpr + sx];
                } else if (bpr >= (sx + 1) * 4) {
                    uint8_t *p = (uint8_t *)base + sy * bpr + sx * 4;
                    a = p[3];
                }
                size_t idx = (y * dw + x) * 4;
                dst[idx + 0] = 255;
                dst[idx + 1] = 255;
                dst[idx + 2] = 255;
                dst[idx + 3] = a;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    return [self ss16_makeRGBAImage:dst width:dw height:dh];
}

#pragma mark - Pure CPU foreground segmentation fallback

// GrabCut-style color histogram segmentation with a center-biased trimap.
// Runs entirely on CPU (CoreGraphics + Accelerate) with no Vision / Espresso / ANE
// dependency, so it still works on jailbroken devices where Apple's ML backend
// refuses to initialize.
+ (CGImageRef)ss16_cpuForegroundMaskFromImage:(UIImage *)image size:(CGSize)size {
    if (!image.CGImage || size.width < 4 || size.height < 4) return NULL;

    CGFloat k = 192.0 / MAX(size.width, size.height);
    size_t w = MAX(16, (size_t)round(size.width * k));
    size_t h = MAX(16, (size_t)round(size.height * k));
    size_t n = w * h;
    uint8_t *rgba = calloc(n * 4, 1);
    if (!rgba) return NULL;
    uint8_t *read = [self ss16_rgbaBytesFromImage:image size:CGSizeMake(w, h)];
    if (!read) { free(rgba); return NULL; }
    memcpy(rgba, read, n * 4);
    free(read);

    // 0 = definite background, 1 = definite foreground, 2 = probable
    uint8_t *label = malloc(n);
    uint8_t *bin = malloc(n);
    float *score = calloc(n, sizeof(float));
    float *fgHist = calloc(4096, sizeof(float));
    float *bgHist = calloc(4096, sizeof(float));
    if (!label || !bin || !score || !fgHist || !bgHist) {
        free(rgba); free(label); free(bin); free(score); free(fgHist); free(bgHist);
        return NULL;
    }

    for (size_t y = 0; y < h; y++) {
        CGFloat ny = (y + 0.5) / h;
        for (size_t x = 0; x < w; x++) {
            CGFloat nx = (x + 0.5) / w;
            size_t i = y * w + x;
            uint8_t *p = rgba + i * 4;
            bin[i] = (uint8_t)(((p[0] >> 4) << 8) | ((p[1] >> 4) << 4) | (p[2] >> 4));
            CGFloat dx = (nx - 0.5) / 0.29;
            CGFloat dy = (ny - 0.46) / 0.39;
            CGFloat rInner = dx * dx + dy * dy;
            CGFloat dx2 = (nx - 0.5) / 0.47;
            CGFloat dy2 = (ny - 0.46) / 0.48;
            CGFloat rOuter = dx2 * dx2 + dy2 * dy2;
            BOOL border = (nx < 0.035 || nx > 0.965 || ny < 0.03 || ny > 0.97);
            label[i] = (rInner <= 1.0) ? 1 : ((rOuter >= 1.0 || border) ? 0 : 2);
        }
    }

    const float smooth = 0.25f;
    for (int it = 0; it < 7; it++) {
        float fgTotal = 0, bgTotal = 0;
        for (size_t i = 0; i < n; i++) {
            if (label[i] == 1) { fgHist[bin[i]] += 1.0f; fgTotal += 1.0f; }
            else if (label[i] == 0) { bgHist[bin[i]] += 1.0f; bgTotal += 1.0f; }
        }
        if (fgTotal < 20.0f || bgTotal < 20.0f) break;
        float fgNorm = 1.0f / (fgTotal + smooth * 4096.0f);
        float bgNorm = 1.0f / (bgTotal + smooth * 4096.0f);
        for (size_t i = 0; i < n; i++) {
            float pf = (fgHist[bin[i]] + smooth) * fgNorm;
            float pb = (bgHist[bin[i]] + smooth) * bgNorm;
            score[i] = logf(pf) - logf(pb);
            if (label[i] == 1) score[i] = fmaxf(score[i], 3.0f);
            else if (label[i] == 0) score[i] = fminf(score[i], -3.0f);
        }
        memset(fgHist, 0, 4096 * sizeof(float));
        memset(bgHist, 0, 4096 * sizeof(float));

        // Smooth the log-likelihood field (MRF-like spatial regularization).
        // Separable 5-tap box blur implemented directly to avoid SDK-dependent
        // vImage PlanarF convolution availability.
        float *tmp = calloc(n, sizeof(float));
        if (tmp) {
            const int r = 2;
            for (int p = 0; p < 2; p++) {
                for (size_t y = 0; y < h; y++) {
                    size_t row = y * w;
                    for (size_t x = 0; x < w; x++) {
                        float sum = 0;
                        for (int d = -r; d <= r; d++) {
                            size_t sx = MIN(w - 1, (size_t)MAX(0, (int)x + d));
                            sum += score[row + sx];
                        }
                        tmp[row + x] = sum / (2 * r + 1);
                    }
                }
                for (size_t x = 0; x < w; x++) {
                    for (size_t y = 0; y < h; y++) {
                        float sum = 0;
                        for (int d = -r; d <= r; d++) {
                            size_t sy = MIN(h - 1, (size_t)MAX(0, (int)y + d));
                            sum += tmp[sy * w + x];
                        }
                        score[y * w + x] = sum / (2 * r + 1);
                    }
                }
            }
            free(tmp);
        }
        for (size_t i = 0; i < n; i++) {
            label[i] = (score[i] > -0.25f) ? 1 : 0;
        }
    }

    // On busy photos the center-biased trimap can grow to swallow most of the
    // frame, leaving no visible near/far separation. Tighten the final threshold
    // when foreground coverage is excessive so parallax remains perceptible.
    {
        float thr = -0.25f;
        for (int guard = 0; guard < 12; guard++) {
            size_t fgCount = 0;
            for (size_t i = 0; i < n; i++) {
                if (score[i] > thr) fgCount++;
            }
            if ((double)fgCount / (double)n <= 0.55) break;
            thr += 0.25f;
        }
        for (size_t i = 0; i < n; i++) {
            label[i] = (score[i] > thr) ? 1 : 0;
        }
    }

    // Keep the largest connected foreground component (remove stray speckles).
    int32_t *comp = calloc(n, sizeof(int32_t));
    int32_t *queue = malloc(n * sizeof(int32_t));
    if (comp && queue) {
        int32_t bestId = 0, bestSize = 0;
        int32_t nextId = 1;
        for (size_t s = 0; s < n; s++) {
            if (label[s] != 1 || comp[s] != 0) continue;
            int32_t head = 0, tail = 0;
            queue[tail++] = (int32_t)s;
            comp[s] = nextId;
            while (head < tail) {
                int32_t cur = queue[head++];
                int32_t cx = cur % (int32_t)w;
                int32_t cy = cur / (int32_t)w;
                static const int8_t dxs[4] = { -1, 1, 0, 0 };
                static const int8_t dys[4] = { 0, 0, -1, 1 };
                for (int d = 0; d < 4; d++) {
                    int32_t nx = cx + dxs[d], ny = cy + dys[d];
                    if (nx < 0 || ny < 0 || nx >= (int32_t)w || ny >= (int32_t)h) continue;
                    int32_t nb = ny * (int32_t)w + nx;
                    if (label[nb] == 1 && comp[nb] == 0) {
                        comp[nb] = nextId;
                        queue[tail++] = nb;
                    }
                }
            }
            if (tail > bestSize) { bestSize = tail; bestId = nextId; }
            nextId++;
        }
        for (size_t i = 0; i < n; i++) {
            if (comp[i] != bestId) label[i] = 0;
        }
    }
    free(comp);
    free(queue);

    // Build a soft alpha mask at working resolution, then upscale to output size.
    uint8_t *maskSmall = calloc(n, 1);
    uint8_t *maskSmallTmp = calloc(n, 1);
    if (!maskSmall || !maskSmallTmp) {
        free(rgba); free(label); free(bin); free(score); free(fgHist); free(bgHist);
        free(maskSmall); free(maskSmallTmp);
        return NULL;
    }
    for (size_t i = 0; i < n; i++) maskSmall[i] = label[i] ? 255 : 0;
    vImage_Buffer mSrc = { maskSmall, h, w, w };
    vImage_Buffer mTmp = { maskSmallTmp, h, w, w };
    vImageBoxConvolve_Planar8(&mSrc, &mTmp, NULL, 0, 0, 3, 3, 0, kvImageEdgeExtend);
    vImageBoxConvolve_Planar8(&mTmp, &mSrc, NULL, 0, 0, 3, 3, 0, kvImageEdgeExtend);

    size_t dw = (size_t)size.width;
    size_t dh = (size_t)size.height;
    uint8_t *out = calloc(dw * dh * 4, 1);
    if (out) {
        // Bilinear upscale: nearest-neighbor sampling produced visible vertical
        // striping at the ~6x scale from the 192px working mask to screen size.
        for (size_t y = 0; y < dh; y++) {
            CGFloat fy = (y + 0.5) * h / dh - 0.5;
            if (fy < 0) fy = 0;
            if (fy > (CGFloat)(h - 1)) fy = (CGFloat)(h - 1);
            size_t y0 = (size_t)fy;
            size_t y1 = MIN(h - 1, y0 + 1);
            CGFloat wy = fy - (CGFloat)y0;
            for (size_t x = 0; x < dw; x++) {
                CGFloat fx = (x + 0.5) * w / dw - 0.5;
                if (fx < 0) fx = 0;
                if (fx > (CGFloat)(w - 1)) fx = (CGFloat)(w - 1);
                size_t x0 = (size_t)fx;
                size_t x1 = MIN(w - 1, x0 + 1);
                CGFloat wx = fx - (CGFloat)x0;
                CGFloat a00 = maskSmall[y0 * w + x0];
                CGFloat a10 = maskSmall[y0 * w + x1];
                CGFloat a01 = maskSmall[y1 * w + x0];
                CGFloat a11 = maskSmall[y1 * w + x1];
                CGFloat a = (a00 * (1 - wx) + a10 * wx) * (1 - wy)
                          + (a01 * (1 - wx) + a11 * wx) * wy;
                // Gentle S-curve for crisper edges without banding.
                a = MIN(255.0, MAX(0.0, (a - 102.0) * 5.0));
                size_t idx = (y * dw + x) * 4;
                out[idx + 0] = 255;
                out[idx + 1] = 255;
                out[idx + 2] = 255;
                out[idx + 3] = (uint8_t)a;
            }
        }
    }
    free(rgba); free(label); free(bin); free(score); free(fgHist); free(bgHist);
    free(maskSmall); free(maskSmallTmp);
    return out ? [self ss16_makeRGBAImage:out width:dw height:dh] : NULL;
}

#pragma mark - Image utilities

// Grow the subject mask by `radius` pixels so the inpaint covers the soft halo
// around the cutout as well as the opaque silhouette.
+ (void)ss16_dilateMask:(uint8_t *)mask width:(size_t)w height:(size_t)h radius:(size_t)radius {
    if (radius == 0) return;
    size_t n = w * h;
    uint8_t *tmp = malloc(n);
    size_t k = radius * 2 + 1;
    uint8_t *kernel = malloc(k * k);
    if (!tmp || !kernel) { free(tmp); free(kernel); return; }
    // vImageDilate uses non-zero kernel entries as the structuring element;
    // an all-zero kernel produces an all-zero mask and disables inpainting.
    memset(kernel, 1, k * k);
    vImage_Buffer src = { mask, h, w, w };
    vImage_Buffer dst = { tmp, h, w, w };
    vImageDilate_Planar8(&src, &dst, radius, radius, kernel, k, k, kvImageEdgeExtend);
    memcpy(mask, tmp, n);
    free(tmp);
    free(kernel);
}

// Replace the subject area of the far layer with the median colour of the
// surrounding background border. Interpolating across a full-width cutout
// produced horizontal banding; a single median background colour is clean for
// portrait/studio backdrops and never leaves a duplicate subject or stripe.
+ (void)ss16_inpaintHoleInRGBA:(uint8_t *)rgba
                          mask:(uint8_t *)mask
                         width:(size_t)w height:(size_t)h {
    size_t n = w * h;
    const size_t cap = 4096;
    uint8_t *rs = malloc(cap), *gs = malloc(cap), *bs = malloc(cap);
    size_t cnt = 0;
    if (rs && gs && bs) {
        for (size_t y = 0; y < h; y += 4) {
            for (size_t x = 0; x < w; x += 4) {
                size_t i = y * w + x;
                if (mask[i] || rgba[i * 4 + 3] <= 8) continue;
                BOOL nearHole = NO;
                for (int dy = -8; dy <= 8 && !nearHole; dy += 8) {
                    int yy = (int)y + dy;
                    if (yy < 0 || yy >= (int)h) continue;
                    for (int dx = -8; dx <= 8; dx += 8) {
                        int xx = (int)x + dx;
                        if (xx < 0 || xx >= (int)w) continue;
                        if (mask[(size_t)yy * w + (size_t)xx]) { nearHole = YES; break; }
                    }
                }
                if (nearHole && cnt < cap) {
                    rs[cnt] = rgba[i * 4 + 0];
                    gs[cnt] = rgba[i * 4 + 1];
                    bs[cnt] = rgba[i * 4 + 2];
                    cnt++;
                }
            }
        }
    }
    uint8_t bg[3] = { 0, 0, 0 };
    if (cnt > 0) {
        for (int c = 0; c < 3; c++) {
            const uint8_t *src = (c == 0) ? rs : ((c == 1) ? gs : bs);
            uint32_t hist[256] = { 0 };
            for (size_t k = 0; k < cnt; k++) hist[src[k]]++;
            uint32_t half = (uint32_t)(cnt / 2), acc = 0;
            for (int v = 0; v < 256; v++) {
                acc += hist[v];
                if (acc > half) { bg[c] = (uint8_t)v; break; }
            }
        }
    }
    free(rs); free(gs); free(bs);
    for (size_t i = 0; i < n; i++) {
        if (mask[i] || rgba[i * 4 + 3] <= 8) {
            rgba[i * 4 + 0] = bg[0];
            rgba[i * 4 + 1] = bg[1];
            rgba[i * 4 + 2] = bg[2];
            rgba[i * 4 + 3] = 255;
        }
    }
    // Softly blend the interior of the filled region so the colour joins the
    // original background without a hard edge.
    uint8_t *blurred = malloc(n * 4);
    uint8_t *softMask = malloc(n);
    if (blurred && softMask) {
        vImage_Buffer src = { rgba, h, w, w * 4 };
        vImage_Buffer dst = { blurred, h, w, w * 4 };
        vImageBoxConvolve_ARGB8888(&src, &dst, NULL, 0, 0, 7, 7, NULL, kvImageEdgeExtend);
        memcpy(softMask, mask, n);
        vImage_Buffer mSrc = { softMask, h, w, w };
        vImage_Buffer mDst = { mask, h, w, w };
        vImageBoxConvolve_Planar8(&mSrc, &mDst, NULL, 0, 0, 9, 9, 0, kvImageEdgeExtend);
        for (size_t i = 0; i < n; i++) {
            uint8_t a = mask[i];
            if (a == 0) continue;
            double t = a / 255.0;
            for (int c = 0; c < 3; c++) {
                rgba[i * 4 + c] = (uint8_t)(rgba[i * 4 + c] * (1.0 - t) + blurred[i * 4 + c] * t);
            }
        }
    }
    free(blurred);
    free(softMask);
}

// Blur only the alpha channel of a premultiplied RGBA buffer, rescaling RGB
// with the new alpha so no bright or coloured halo leaks out of the cutout.
+ (void)ss16_softenAlphaOnly:(uint8_t *)rgba width:(size_t)w height:(size_t)h {
    size_t n = w * h;
    uint8_t *a = malloc(n);
    uint8_t *tmp = malloc(n);
    if (!a || !tmp) { free(a); free(tmp); return; }
    for (size_t i = 0; i < n; i++) a[i] = rgba[i * 4 + 3];
    vImage_Buffer src = { a, h, w, w };
    vImage_Buffer dst = { tmp, h, w, w };
    vImageBoxConvolve_Planar8(&src, &dst, NULL, 0, 0, 3, 3, 0, kvImageEdgeExtend);
    vImageBoxConvolve_Planar8(&dst, &src, NULL, 0, 0, 3, 3, 0, kvImageEdgeExtend);
    for (size_t i = 0; i < n; i++) {
        uint8_t oldA = rgba[i * 4 + 3];
        uint8_t newA = a[i];
        if (oldA == 0 || newA == 0) {
            rgba[i * 4 + 0] = 0;
            rgba[i * 4 + 1] = 0;
            rgba[i * 4 + 2] = 0;
            rgba[i * 4 + 3] = 0;
        } else if (newA != oldA) {
            double k = (double)newA / (double)oldA;
            rgba[i * 4 + 0] = (uint8_t)MIN(255.0, rgba[i * 4 + 0] * k);
            rgba[i * 4 + 1] = (uint8_t)MIN(255.0, rgba[i * 4 + 1] * k);
            rgba[i * 4 + 2] = (uint8_t)MIN(255.0, rgba[i * 4 + 2] * k);
            rgba[i * 4 + 3] = newA;
        }
    }
    free(a);
    free(tmp);
}

// Flood-fill near-white backdrop connected to the canvas border and clear the
// 1px white matte halo around the cutout. A white wall / white paper backdrop
// is otherwise mistaken for the subject by the CPU foreground fallback.
+ (void)ss16_removeWhiteMatte:(uint8_t *)rgba width:(size_t)w height:(size_t)h {
    if (w == 0 || h == 0) return;
    size_t n = w * h;
    uint8_t *visited = calloc(n, 1);
    size_t *queue = malloc(n * sizeof(size_t));
    if (!visited || !queue) { free(visited); free(queue); return; }
    size_t head = 0, tail = 0;

    for (size_t x = 0; x < w; x++) {
        size_t idxs[2] = { x, (h - 1) * w + x };
        for (int k = 0; k < 2; k++) {
            size_t i = idxs[k];
            uint8_t r = rgba[i * 4 + 0], g = rgba[i * 4 + 1], b = rgba[i * 4 + 2];
            uint8_t a = rgba[i * 4 + 3];
            uint8_t mx = MAX(r, MAX(g, b)), mn = MIN(r, MIN(g, b));
            if (a < 16 || (mn >= 185 && (mx - mn) <= 55)) {
                visited[i] = 1;
                queue[tail++] = i;
            }
        }
    }
    for (size_t y = 0; y < h; y++) {
        size_t idxs[2] = { y * w, y * w + (w - 1) };
        for (int k = 0; k < 2; k++) {
            size_t i = idxs[k];
            if (visited[i]) continue;
            uint8_t r = rgba[i * 4 + 0], g = rgba[i * 4 + 1], b = rgba[i * 4 + 2];
            uint8_t a = rgba[i * 4 + 3];
            uint8_t mx = MAX(r, MAX(g, b)), mn = MIN(r, MIN(g, b));
            if (a < 16 || (mn >= 185 && (mx - mn) <= 55)) {
                visited[i] = 1;
                queue[tail++] = i;
            }
        }
    }

    while (head < tail) {
        size_t i = queue[head++];
        rgba[i * 4 + 0] = 0;
        rgba[i * 4 + 1] = 0;
        rgba[i * 4 + 2] = 0;
        rgba[i * 4 + 3] = 0;
        size_t x = i % w, y = i / w;
        size_t nb[4];
        int cnt = 0;
        if (x > 0) nb[cnt++] = i - 1;
        if (x + 1 < w) nb[cnt++] = i + 1;
        if (y > 0) nb[cnt++] = i - w;
        if (y + 1 < h) nb[cnt++] = i + w;
        for (int k = 0; k < cnt; k++) {
            size_t j = nb[k];
            if (visited[j]) continue;
            uint8_t r = rgba[j * 4 + 0], g = rgba[j * 4 + 1], b = rgba[j * 4 + 2];
            uint8_t a = rgba[j * 4 + 3];
            uint8_t mx = MAX(r, MAX(g, b)), mn = MIN(r, MIN(g, b));
            // Traverse transparent pixels too: the white backdrop can be
            // separated from the canvas border by a transparent margin.
            if (a < 16 || (mn >= 185 && (mx - mn) <= 55)) {
                visited[j] = 1;
                queue[tail++] = j;
            }
        }
    }
    free(visited);
    free(queue);

    uint8_t *halo = calloc(n, 1);
    if (halo) {
        for (int pass = 0; pass < 3; pass++) {
            memset(halo, 0, n);
            for (size_t y = 1; y + 1 < h; y++) {
                for (size_t x = 1; x + 1 < w; x++) {
                    size_t i = y * w + x;
                    if (rgba[i * 4 + 3] < 16) continue;
                    uint8_t r = rgba[i * 4 + 0], g = rgba[i * 4 + 1], b = rgba[i * 4 + 2];
                    uint8_t mx = MAX(r, MAX(g, b)), mn = MIN(r, MIN(g, b));
                    if (mn < 170 || (mx - mn) > 70) continue;
                    if (rgba[(i - 1) * 4 + 3] < 16 || rgba[(i + 1) * 4 + 3] < 16 ||
                        rgba[(i - w) * 4 + 3] < 16 || rgba[(i + w) * 4 + 3] < 16) {
                        halo[i] = 1;
                    }
                }
            }
            for (size_t i = 0; i < n; i++) {
                if (halo[i]) {
                    rgba[i * 4 + 0] = 0;
                    rgba[i * 4 + 1] = 0;
                    rgba[i * 4 + 2] = 0;
                    rgba[i * 4 + 3] = 0;
                }
            }
        }
        free(halo);
    }
}

// Read premultiplied RGBA pixels in UIKit orientation (row 0 = visual top).
// Every helper goes through this single path so no layer can come out flipped
// or with swapped red/blue channels. UIGraphicsBeginImageContextWithOptions
// uses BGRA on iOS while ss16_makeRGBAImage writes RGBA, so we create our own
// explicitly byte-ordered RGBA context with tight (unpadded) rows instead.
+ (nullable uint8_t *)ss16_rgbaBytesFromImage:(UIImage *)image size:(CGSize)size {
    if (!image || size.width < 1 || size.height < 1) return NULL;
    size_t w = (size_t)round(size.width);
    size_t h = (size_t)round(size.height);
    uint8_t *bytes = calloc(w * h * 4, 1);
    if (!bytes) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo info = (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGContextRef ctx = CGBitmapContextCreate(bytes, w, h, 8, w * 4, cs, info);
    CGColorSpaceRelease(cs);
    if (!ctx) { free(bytes); return NULL; }
    UIGraphicsPushContext(ctx);
    CGContextTranslateCTM(ctx, 0.0, (CGFloat)h);
    CGContextScaleCTM(ctx, 1.0, -1.0);
    [image drawInRect:CGRectMake(0, 0, w, h)];
    UIGraphicsPopContext();
    CGContextRelease(ctx);
    return bytes;
}

// Soften the cutout contour and fade straight rectangular crop edges so no
// hard dividing line moves with the gyroscope.
+ (nullable UIImage *)ss16_featherForeground:(UIImage *)image
                                       rect:(CGRect)rect
                                       size:(CGSize)size {
    size_t w = (size_t)round(size.width);
    size_t h = (size_t)round(size.height);
    uint8_t *rgba = [self ss16_rgbaBytesFromImage:image size:size];
    if (!rgba) return nil;
    uint8_t *tmp = malloc(w * h * 4);
    if (tmp) {
        vImage_Buffer src = { rgba, h, w, w * 4 };
        vImage_Buffer dst = { tmp, h, w, w * 4 };
        for (int i = 0; i < 2; i++) {
            vImageBoxConvolve_ARGB8888(&src, &dst, NULL, 0, 0, 5, 5, NULL, kvImageEdgeExtend);
            vImageBoxConvolve_ARGB8888(&dst, &src, NULL, 0, 0, 5, 5, NULL, kvImageEdgeExtend);
        }
        free(tmp);
    }
    CGFloat fadeWidth = MIN(36.0, MIN(rect.size.width, rect.size.height) * 0.08);
    if (fadeWidth > 1.0) {
        BOOL fadeLeft  = rect.origin.x >= 0;
        BOOL fadeRight = rect.origin.x + rect.size.width <= w;
        BOOL fadeTop   = rect.origin.y >= 0;
        BOOL fadeBottom = rect.origin.y + rect.size.height <= h;
        for (size_t y = 0; y < h; y++) {
            CGFloat dTop = fadeTop ? (y - rect.origin.y) : CGFLOAT_MAX;
            CGFloat dBottom = fadeBottom ? (rect.origin.y + rect.size.height - 1 - y) : CGFLOAT_MAX;
            for (size_t x = 0; x < w; x++) {
                CGFloat dLeft = fadeLeft ? (x - rect.origin.x) : CGFLOAT_MAX;
                CGFloat dRight = fadeRight ? (rect.origin.x + rect.size.width - 1 - x) : CGFLOAT_MAX;
                CGFloat d = MIN(MIN(dLeft, dRight), MIN(dTop, dBottom));
                if (d >= fadeWidth) continue;
                CGFloat t = MAX(0.0, d) / fadeWidth;
                CGFloat f = t * t * (3.0 - 2.0 * t);
                uint8_t *p = rgba + (y * w + x) * 4;
                p[0] = (uint8_t)(p[0] * f);
                p[1] = (uint8_t)(p[1] * f);
                p[2] = (uint8_t)(p[2] * f);
                p[3] = (uint8_t)(p[3] * f);
            }
        }
    }
    CGImageRef cg = [self ss16_makeRGBAImage:rgba width:w height:h];
    if (!cg) { free(rgba); return nil; }
    UIImage *out = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return out;
}

+ (BOOL)ss16_imageHasContent:(UIImage *)image {
    if (!image.CGImage) return NO;
    const size_t w = 64, h = 64;
    uint8_t *bytes = calloc(w * h * 4, 1);
    if (!bytes) return NO;
    uint8_t *read = [self ss16_rgbaBytesFromImage:image size:CGSizeMake(w, h)];
    if (!read) { free(bytes); return NO; }
    memcpy(bytes, read, w * h * 4);
    free(read);
    NSInteger different = 0;
    uint8_t first = 0;
    for (size_t i = 0; i < w * h; i++) {
        uint8_t *p = bytes + i * 4;
        int v = (p[0] + p[1] + p[2]) / 3;
        if (i == 0) first = (uint8_t)v;
        else if (abs(v - first) > 8) different++;
        if (p[3] < 16) different++;
    }
    free(bytes);
    return different > 20;
}

+ (BOOL)ss16_alphaMaskHasForeground:(nullable CGImageRef)mask {
    if (!mask) return NO;
    const size_t w = 64, h = 64;
    uint8_t *bytes = calloc(w * h * 4, 1);
    if (!bytes) return NO;
    uint8_t *read = [self ss16_rgbaBytesFromImage:[UIImage imageWithCGImage:mask] size:CGSizeMake(w, h)];
    if (!read) { free(bytes); return NO; }
    memcpy(bytes, read, w * h * 4);
    free(read);
    NSInteger fg = 0;
    for (size_t i = 0; i < w * h; i++) {
        if (bytes[i * 4 + 3] > 40) fg++;
    }
    free(bytes);
    double ratio = (double)fg / (double)(w * h);
    SS16LogDiagnostic([NSString stringWithFormat:@"mask foreground ratio = %.3f", ratio]);
    return ratio > 0.005 && ratio < 0.995;
}

+ (CGSize)ss16_outputSize {
    UIScreen *screen = UIScreen.mainScreen;
    CGFloat scale = MIN(3.0, MAX(2.0, screen.scale));
    CGSize bounds = screen.bounds.size;
    CGSize size = CGSizeMake(bounds.width * scale, bounds.height * scale);
    CGFloat maxSide = 2048.0;
    if (MAX(size.width, size.height) > maxSide) {
        CGFloat k = maxSide / MAX(size.width, size.height);
        size = CGSizeMake(size.width * k, size.height * k);
    }
    return CGSizeMake(round(size.width), round(size.height));
}

+ (UIImage *)ss16_aspectFill:(UIImage *)image toSize:(CGSize)size {
    if (!image || size.width <= 0 || size.height <= 0) return nil;
    CGSize imgSize = image.size;
    if (imgSize.width <= 0 || imgSize.height <= 0) return nil;
    CGFloat scale = MAX(size.width / imgSize.width, size.height / imgSize.height);
    CGFloat drawW = imgSize.width * scale;
    CGFloat drawH = imgSize.height * scale;
    CGRect rect = CGRectMake((size.width - drawW) / 2.0, (size.height - drawH) / 2.0, drawW, drawH);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [image drawInRect:rect];
    }];
}

+ (UIImage *)ss16_aspectFit:(UIImage *)image toSize:(CGSize)size {
    if (!image || size.width <= 0 || size.height <= 0) return nil;
    CGSize imgSize = image.size;
    if (imgSize.width <= 0 || imgSize.height <= 0) return nil;
    CGFloat scale = MIN(size.width / imgSize.width, size.height / imgSize.height);
    CGFloat drawW = imgSize.width * scale;
    CGFloat drawH = imgSize.height * scale;
    CGRect rect = CGRectMake((size.width - drawW) / 2.0, (size.height - drawH) / 2.0, drawW, drawH);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [image drawInRect:rect];
    }];
}

+ (BOOL)ss16_imageHasTransparency:(UIImage *)image {
    CGImageRef cg = image.CGImage;
    if (!cg) return NO;
    CGImageAlphaInfo alpha = CGImageGetAlphaInfo(cg);
    if (alpha == kCGImageAlphaNone || alpha == kCGImageAlphaNoneSkipLast ||
        alpha == kCGImageAlphaNoneSkipFirst) return NO;
    size_t w = CGImageGetWidth(cg);
    size_t h = CGImageGetHeight(cg);
    if (w == 0 || h == 0) return NO;
    size_t sw = MIN(128, w), sh = MIN(128, h);
    uint8_t *bytes = calloc(sw * sh * 4, 1);
    if (!bytes) return NO;
    uint8_t *read = [self ss16_rgbaBytesFromImage:[UIImage imageWithCGImage:cg] size:CGSizeMake(sw, sh)];
    if (!read) { free(bytes); return NO; }
    memcpy(bytes, read, sw * sh * 4);
    free(read);
    BOOL has = NO;
    for (size_t i = 0; i < sw * sh; i++) {
        if (bytes[i * 4 + 3] < 250) { has = YES; break; }
    }
    free(bytes);
    return has;
}

+ (UIImage *)ss16_blurredBase:(UIImage *)base blur:(CGFloat)radius size:(CGSize)size {
    if (radius <= 0.1 || !base.CGImage) return base;
    size_t w = (size_t)size.width;
    size_t h = (size_t)size.height;
    if (w < 4 || h < 4) return base;

    // Blur at quarter resolution with three vImage box passes (Gaussian approximation).
    size_t bw = MAX(2, w / 4);
    size_t bh = MAX(2, h / 4);
    uint8_t *rgba = [self ss16_rgbaBytesFromImage:base size:CGSizeMake(bw, bh)];
    if (!rgba) return base;

    NSInteger k = (NSInteger)(radius * 2.0 / 4.0) | 1;
    if (k < 3) k = 3;
    vImage_Buffer src = { rgba, bh, bw, bw * 4 };
    uint8_t *tmpBytes = calloc(bw * bh * 4, 1);
    if (tmpBytes) {
        vImage_Buffer tmp = { tmpBytes, bh, bw, bw * 4 };
        for (int i = 0; i < 3; i++) {
            vImageBoxConvolve_ARGB8888(&src, &tmp, NULL, 0, 0, (uint32_t)k, (uint32_t)k, NULL, kvImageEdgeExtend);
            vImageBoxConvolve_ARGB8888(&tmp, &src, NULL, 0, 0, (uint32_t)k, (uint32_t)k, NULL, kvImageEdgeExtend);
        }
        free(tmpBytes);
    }

    CGColorSpaceRef outCS = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, rgba, bw * bh * 4, SS16FreeMaskData);
    CGImageRef small = CGImageCreate(bw, bh, 8, 32, bw * 4, outCS,
                                     (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big),
                                     provider, NULL, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(outCS);

    UIImage *out = nil;
    if (small) {
        UIGraphicsBeginImageContextWithOptions(size, NO, 1.0);
        [[UIImage imageWithCGImage:small] drawInRect:CGRectMake(0, 0, size.width, size.height)];
        out = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        CGImageRelease(small);
    }
    return out ?: base;
}

+ (UIImage *)ss16_applyAlphaMask:(CGImageRef)mask toImage:(UIImage *)image size:(CGSize)size {
    if (!mask || !image.CGImage) return nil;
    UIGraphicsBeginImageContextWithOptions(size, NO, 1.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGRect rect = CGRectMake(0, 0, size.width, size.height);
    [image drawInRect:rect];
    CGContextSetBlendMode(ctx, kCGBlendModeDestinationIn);
    [[UIImage imageWithCGImage:mask] drawInRect:rect];
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

+ (CGImageRef)ss16_alphaChannelOfImage:(UIImage *)image size:(CGSize)size {
    if (!image.CGImage) return NULL;
    size_t w = (size_t)size.width;
    size_t h = (size_t)size.height;
    uint8_t *bytes = calloc(w * h * 4, 1);
    if (!bytes) return NULL;
    uint8_t *read = [self ss16_rgbaBytesFromImage:image size:CGSizeMake(w, h)];
    if (!read) { free(bytes); return NULL; }
    memcpy(bytes, read, w * h * 4);
    free(read);
    // Force RGB to white while keeping original alpha, so DestinationIn uses the PNG alpha.
    for (size_t i = 0; i < w * h; i++) {
        bytes[i * 4 + 0] = 255;
        bytes[i * 4 + 1] = 255;
        bytes[i * 4 + 2] = 255;
    }
    return [self ss16_makeRGBAImage:bytes width:w height:h];
}

+ (CGImageRef)ss16_grayImage:(UIImage *)image size:(CGSize)size {
    if (!image.CGImage) return NULL;
    size_t w = (size_t)size.width;
    size_t h = (size_t)size.height;
    uint8_t *bytes = calloc(w * h, 1);
    if (!bytes) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
    uint8_t *read = [self ss16_rgbaBytesFromImage:image size:CGSizeMake(w, h)];
    if (!read) { free(bytes); CGColorSpaceRelease(cs); return NULL; }
    for (size_t i = 0; i < w * h; i++) {
        bytes[i] = (uint8_t)((read[i*4] + read[i*4+1] + read[i*4+2]) / 3);
    }
    free(read);
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, bytes, w * h, SS16FreeMaskData);
    CGImageRef out = CGImageCreate(w, h, 8, 8, w, cs, (CGBitmapInfo)kCGImageAlphaNone, provider, NULL, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(cs);
    return out;
}

+ (CGImageRef)ss16_alphaMaskFromGrayCGImage:(CGImageRef)gray
                                      lower:(CGFloat)lower
                                      upper:(CGFloat)upper
                                       size:(CGSize)size {
    size_t w = (size_t)size.width;
    size_t h = (size_t)size.height;
    uint8_t *src = calloc(w * h, 1);
    uint8_t *dst = calloc(w * h * 4, 1);
    if (!src || !dst) { free(src); free(dst); return NULL; }
    CGColorSpaceRef grayCS = CGColorSpaceCreateDeviceGray();
    uint8_t *read = [self ss16_rgbaBytesFromImage:[UIImage imageWithCGImage:gray] size:CGSizeMake(w, h)];
    if (!read) { free(src); free(dst); CGColorSpaceRelease(grayCS); return NULL; }
    for (size_t i = 0; i < w * h; i++) {
        src[i] = (uint8_t)((read[i*4] + read[i*4+1] + read[i*4+2]) / 3);
    }
    free(read);
    CGColorSpaceRelease(grayCS);
    for (size_t i = 0; i < w * h; i++) {
        CGFloat v = src[i] / 255.0;
        BOOL inside = (v >= lower && v < upper);
        dst[i * 4 + 0] = 255;
        dst[i * 4 + 1] = 255;
        dst[i * 4 + 2] = 255;
        dst[i * 4 + 3] = inside ? 255 : 0;
    }
    free(src);
    return [self ss16_makeRGBAImage:dst width:w height:h];
}

+ (CGImageRef)ss16_makeRGBAImage:(uint8_t *)bytes width:(size_t)w height:(size_t)h {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, bytes, w * h * 4, SS16FreeMaskData);
    CGImageRef out = CGImageCreate(w, h, 8, 32, w * 4, cs,
                                   (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big),
                                   provider, NULL, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(cs);
    return out;
}

+ (BOOL)ss16_saveImage:(nullable UIImage *)image path:(NSString *)path JPEG:(BOOL)jpeg {
    if (!path) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:[path stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    if (!image) {
        if ([fm fileExistsAtPath:path]) {
            return [fm removeItemAtPath:path error:nil];
        }
        return YES;
    }
    NSData *data = jpeg ? UIImageJPEGRepresentation(image, 0.92) : UIImagePNGRepresentation(image);
    return data ? [data writeToFile:path atomically:YES] : NO;
}

+ (void)ss16_finish:(void (^)(BOOL, NSString * _Nullable))completion
            success:(BOOL)success
            message:(NSString *)message {
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(success, message);
    });
}

@end

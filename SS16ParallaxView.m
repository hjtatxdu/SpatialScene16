#import "SS16ParallaxView.h"
#import "SS16Preferences.h"
#import <CoreMotion/CoreMotion.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>

// Authoritative SpringBoard lock state. On iOS 16.2 the CoverSheet window
// stays visible and key for most of the unlock animation, so window scanning
// alone cannot tell that unlocking has already started.
static BOOL SS16LockScreenIsLocked(void) {
    Class mgrCls = objc_getClass("SBLockScreenManager");
    if (!mgrCls) return YES;
    id mgr = ((id (*)(id, SEL))objc_msgSend)(mgrCls, @selector(sharedInstance));
    if (!mgr) return YES;
    if ([mgr respondsToSelector:@selector(isLocked)]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, @selector(isLocked));
    }
    return YES;
}

static CGFloat SS16Clamp(CGFloat v, CGFloat low, CGFloat high) {
    return MAX(low, MIN(high, v));
}

// Foreground and background are pixel-aligned at the calibrated sensor tilt
// (prefs.alignTiltDeg, default 40 deg, which the user measures as ~60 deg from
// horizontal). Deviating from that pose by SS16FullTiltDeg reaches full parallax.
static const CGFloat SS16AlignTiltDegDefault = 40.0;
static const CGFloat SS16FullTiltDeg = 22.0;

// Diagnostics are disabled in release builds: no log files are created on the device.
static void SS16ViewLog(NSString *text) {
    (void)text;
}

static CGFloat SS16ApplyDeadZone(CGFloat value, CGFloat dead) {
    if (value > dead) return value - dead;
    if (value < -dead) return value + dead;
    return 0.0;
}

@interface SS16ParallaxView ()
@property (nonatomic, strong) CMMotionManager *motionManager;
@property (nonatomic, strong) NSOperationQueue *motionQueue;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, strong) CALayer *stageLayer;
@property (nonatomic, strong) CALayer *bleedLayer;
@property (nonatomic, strong) CALayer *farLayer;
@property (nonatomic, strong) CALayer *midLayer;
@property (nonatomic, strong) CALayer *nearLayer;
@property (nonatomic, assign) CGFloat rawRoll;
@property (nonatomic, assign) CGFloat rawPitch;
@property (nonatomic, assign) CGFloat tiltDeg;
@property (nonatomic, assign) CGFloat leanDeg;
@property (nonatomic, assign) double rawGX;
@property (nonatomic, assign) double rawGY;
@property (nonatomic, assign) double rawGZ;
@property (nonatomic, assign) double filtGX;
@property (nonatomic, assign) double filtGY;
@property (nonatomic, assign) double filtGZ;
@property (nonatomic, assign) BOOL filtInitialized;
@property (nonatomic, assign) CGFloat smoothRoll;
@property (nonatomic, assign) CGFloat smoothPitch;
@property (nonatomic, assign) CGFloat lastNX;
@property (nonatomic, assign) CGFloat lastNY;
@property (nonatomic, assign) CGPoint lastForegroundOffset;
@property (nonatomic, assign) CGFloat lastForegroundScale;
@property (nonatomic, assign) CGFloat lastBackgroundScale;
@property (nonatomic, assign) CGFloat lastAppliedStrength;
@property (nonatomic, assign) CFAbsoluteTime lastMotionLogTime;
@property (nonatomic, assign) CGPoint hostBaseCenter;
@property (nonatomic, assign) CGAffineTransform hostBaseTransform;
@property (nonatomic, assign) BOOL sceneTargetExplicit;
@property (nonatomic, assign) BOOL hostBaselineCaptured;
@property (nonatomic, copy) NSString *hostChainBase;
@property (nonatomic, copy) NSString *lastHostChainSig;
@property (nonatomic, assign) NSInteger stableHostFrames;
- (void)ss16_applyTransformsWithNx:(CGFloat)nx ny:(CGFloat)ny;
@end

@implementation SS16ParallaxView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor blackColor];
        self.opaque = YES;
        self.clipsToBounds = YES;
        self.userInteractionEnabled = NO;

        // Plain 2D stage, never CATransformLayer. A CATransformLayer with m34
        // sorts its sublayers by depth every frame; since all wallpaper layers
        // sit on the same z=0 plane, the compositor's z-order flips repeatedly
        // and the lock screen flickers. Pure 2D transforms keep a deterministic
        // paint order and cannot cross in depth.
        _stageLayer = [CALayer layer];
        _stageLayer.frame = self.layer.bounds;
        _stageLayer.anchorPoint = CGPointMake(0.5, 0.5);
        _stageLayer.position = CGPointMake(CGRectGetMidX(self.layer.bounds),
                                           CGRectGetMidY(self.layer.bounds));
        [self.layer addSublayer:_stageLayer];

        // Static overscanned copy of the background. It only shows through the
        // few points exposed when the parallax background shifts; it never
        // moves, so the main background and foreground can stay 1:1 aligned
        // without overscan magnification that cropped edge-touching subjects.
        _bleedLayer = [CALayer layer];
        _farLayer = [CALayer layer];
        _midLayer = [CALayer layer];
        _nearLayer = [CALayer layer];
        // Depth separation must exceed the foreground's 3D rotation excursion
        // (up to ~150 pt across the padded bounds). With the old -1/0/1 spacing
        // the tilted foreground dipped BEHIND the opaque far layer; the plane
        // intersection line appeared as a slanted cut across the subject in
        // both preview and lock screen. Keeping the opaque planes thousands of
        // points behind guarantees the foreground is never occluded.
        _bleedLayer.zPosition = -12000.0;
        _farLayer.zPosition = -8000.0;
        _midLayer.zPosition = -4000.0;
        _nearLayer.zPosition = 0.0;
        // CRITICAL: plain CALayers animate animatable properties implicitly
        // with the default 0.25s CATransaction duration. Updating affineTransform
        // every display-link frame then makes the layers chase the previous
        // target instead of tracking the phone in real time. Disable all
        // implicit actions so every frame commits immediately.
        NSDictionary *noActions = @{@"transform": [NSNull null],
                                    @"affineTransform": [NSNull null],
                                    @"position": [NSNull null],
                                    @"bounds": [NSNull null],
                                    @"frame": [NSNull null],
                                    @"opacity": [NSNull null],
                                    @"hidden": [NSNull null],
                                    @"contents": [NSNull null]};
        _stageLayer.actions = noActions;
        _bleedLayer.actions = noActions;
        _bleedLayer.contentsGravity = kCAGravityResizeAspectFill;
        _bleedLayer.contentsScale = UIScreen.mainScreen.scale;
        _bleedLayer.anchorPoint = CGPointMake(0.5, 0.5);
        [_stageLayer addSublayer:_bleedLayer];
        for (CALayer *layer in @[_farLayer, _midLayer, _nearLayer]) {
            layer.actions = noActions;
            // Center gravity draws the CGImage at 1:1 pt size (driven by
            // contentsScale) inside a generously padded transparent bounds.
            // The layer's rectangle therefore never rotates into the visible
            // area, which previously produced a slanted cut across the subject.
            layer.contentsGravity = kCAGravityCenter;
            layer.anchorPoint = CGPointMake(0.5, 0.5);
            [_stageLayer addSublayer:layer];
        }
        _lastNX = 999.0;
        _lastNY = 999.0;
        _lastForegroundOffset = CGPointMake(999.0, 999.0);
        _lastForegroundScale = 999.0;
        _lastBackgroundScale = 999.0;
        _lastAppliedStrength = -1.0;
        [self reloadLayers];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(ss16_prefsChanged)
                                                     name:SS16PrefsChangedNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(ss16_appBackgrounded)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(ss16_appForegrounded)
                                                     name:UIApplicationWillEnterForegroundNotification
                                                   object:nil];
    }
    return self;
}

- (void)setPreviewMode:(BOOL)previewMode {
    _previewMode = previewMode;
    [self ss16_layoutLayers];
}

- (void)setHomeScreenMode:(BOOL)homeScreenMode {
    _homeScreenMode = homeScreenMode;
    if (!self.sceneTargetExplicit) {
        SS16SceneTarget target = homeScreenMode ? SS16SceneTargetHome : SS16SceneTargetLock;
        if (_sceneTarget != target) {
            _sceneTarget = target;
            // initWithFrame: loaded layers for the default (lock) scene before
            // this property was assigned; reload so the Home overlay actually
            // renders the Home scene's background/foreground instead of the
            // lock scene's copies.
            [self reloadLayers];
        }
    }
}

- (void)setSceneTarget:(SS16SceneTarget)sceneTarget {
    BOOL needsReload = (_sceneTarget != sceneTarget) || !self.sceneTargetExplicit;
    _sceneTarget = sceneTarget;
    self.sceneTargetExplicit = YES;
    if (needsReload) {
        [self reloadLayers];
    }
}

- (void)dealloc {
    [self stopMotion];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self ss16_layoutLayers];
}

// Transparent padding around each content layer (in points). The foreground's
// 3D perspective rotation can pull its layer edge inward; 120 pt of padding
// keeps that rectangle far outside the visible screen at any tilt.
static const CGFloat SS16LayerPad = 120.0;
// Mild 8% overscan gives ~17 pt horizontal / ~37 pt vertical margin on a
// 430x932 screen, so large tilts cannot expose the image edges while keeping
// foreground and background at exactly the same scale (alignment preserved).
static const CGFloat SS16OverscanScale = 1.08;

static void SS16ApplyImageGeometry(CALayer *layer, CGFloat w, CGFloat h) {
    layer.bounds = CGRectMake(-SS16LayerPad, -SS16LayerPad,
                              w + 2.0 * SS16LayerPad, h + 2.0 * SS16LayerPad);
    layer.position = CGPointMake(w / 2.0, h / 2.0);
    layer.anchorPoint = CGPointMake(0.5, 0.5);
    layer.contentsGravity = kCAGravityCenter;
    id contents = layer.contents;
    if (!contents || CFGetTypeID((CFTypeRef)contents) != CGImageGetTypeID()) return;
    CGImageRef cg = (__bridge CGImageRef)contents;
    CGFloat pw = (CGFloat)CGImageGetWidth(cg);
    CGFloat ph = (CGFloat)CGImageGetHeight(cg);
    if (pw < 1.0 || ph < 1.0 || w < 1.0 || h < 1.0) return;
    // Fit the full image inside the viewport at its original aspect ratio, with
    // no overscan magnification, so edge-touching subjects are never cropped.
    // contentsScale converts image pixels to the exact on-screen point size.
    CGFloat fit = MIN(w / pw, h / ph) * SS16OverscanScale;
    layer.contentsScale = MAX(0.25, 1.0 / fit);
}

- (void)ss16_layoutLayers {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);
    self.stageLayer.frame = self.layer.bounds;
    self.stageLayer.position = CGPointMake(CGRectGetMidX(self.layer.bounds),
                                           CGRectGetMidY(self.layer.bounds));
    // Static overscanned background fills any few points exposed at the edges
    // when the main background layer shifts during parallax. It follows the
    // user's background size so shrinking the background never leaves a
    // differently-sized copy peeking out behind it.
    CGFloat bgScale = [SS16Preferences.sharedInstance backgroundScaleForScene:self.sceneTarget];
    CGFloat bleedW = w * 1.12 * bgScale;
    CGFloat bleedH = h * 1.12 * bgScale;
    self.bleedLayer.frame = CGRectMake((w - bleedW) / 2.0, (h - bleedH) / 2.0, bleedW, bleedH);
    self.bleedLayer.contentsGravity = kCAGravityResizeAspectFill;
    self.bleedLayer.contentsScale = UIScreen.mainScreen.scale;
    SS16ApplyImageGeometry(self.farLayer, w, h);
    SS16ApplyImageGeometry(self.midLayer, w, h);
    SS16ApplyImageGeometry(self.nearLayer, w, h);
    [CATransaction commit];
}

- (void)reloadLayers {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    BOOL draft = self.useDraftLayers && [prefs hasDraftLayersForScene:self.sceneTarget];
    UIImage *far = [UIImage imageWithContentsOfFile:[prefs layerPathForIndex:0 scene:self.sceneTarget draft:draft]];
    UIImage *mid = [UIImage imageWithContentsOfFile:[prefs layerPathForIndex:1 scene:self.sceneTarget draft:draft]];
    UIImage *near = [UIImage imageWithContentsOfFile:[prefs layerPathForIndex:2 scene:self.sceneTarget draft:draft]];

    self.bleedLayer.contents = far ? (id)far.CGImage : nil;
    self.farLayer.contents = far ? (id)far.CGImage : nil;
    self.midLayer.contents = mid ? (id)mid.CGImage : nil;
    self.nearLayer.contents = near ? (id)near.CGImage : nil;
    self.midLayer.hidden = (mid == nil);
    self.nearLayer.hidden = (near == nil);
    [self ss16_layoutLayers];
    // Force the next display-link tick to commit the current parallax and
    // foreground offset for the (possibly new) layer set.
    self.lastNX = 999.0;
    self.lastNY = 999.0;
    self.lastForegroundOffset = CGPointMake(999.0, 999.0);
    self.lastForegroundScale = 999.0;
    self.lastBackgroundScale = 999.0;
    self.lastAppliedStrength = -1.0;
}

- (void)refreshFromPreferences {
    [self reloadLayers];
    // Outside the app preview the view may not have a running display link
    // (e.g. hidden overlay); apply the static transform right away so the new
    // parameters / foreground offset are in place when it becomes visible.
    if (!self.previewMode) {
        [self ss16_applyTransformsWithNx:0.0 ny:0.0];
    }
}

- (void)refreshParameters {
    // Re-layout so the bleed copy follows a changed background scale.
    [self ss16_layoutLayers];
    self.lastNX = 999.0;
    self.lastNY = 999.0;
    self.lastForegroundOffset = CGPointMake(999.0, 999.0);
    self.lastForegroundScale = 999.0;
    self.lastBackgroundScale = 999.0;
    self.lastAppliedStrength = -1.0;
    if (!self.previewMode && !self.displayLink) {
        [self ss16_applyTransformsWithNx:0.0 ny:0.0];
    }
}

- (BOOL)ss16_hasRenderableLayers {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    if (self.useDraftLayers && [prefs hasDraftLayersForScene:self.sceneTarget]) return YES;
    return [prefs hasValidLayersForScene:self.sceneTarget];
}

- (void)ss16_dumpState {
    SS16ViewLog([NSString stringWithFormat:@"view frame=%@ bounds=%@ hidden=%d preview=%d bg=%@",
                 NSStringFromCGRect(self.frame), NSStringFromCGRect(self.bounds), self.hidden, self.previewMode,
                 self.backgroundColor]);
    CATransform3D st = self.stageLayer.transform;
    SS16ViewLog([NSString stringWithFormat:@"stage=%@ frame=%@ m11=%.3f m12=%.3f m21=%.3f m22=%.3f m34=%.5f tx=%.1f ty=%.1f",
                 NSStringFromClass([self.stageLayer class]), NSStringFromCGRect(self.stageLayer.frame),
                 st.m11, st.m12, st.m21, st.m22, st.m34, st.m41, st.m42]);
    NSArray<CALayer *> *layers = self.layer.sublayers;
    for (NSUInteger i = 0; i < layers.count; i++) {
        CALayer *l = layers[i];
        id c = l.contents;
        CGSize csz = CGSizeZero;
        NSString *ctype = @"nil";
        if (c && CFGetTypeID((CFTypeRef)c) == CGImageGetTypeID()) {
            CGImageRef cg = (__bridge CGImageRef)c;
            csz = CGSizeMake(CGImageGetWidth(cg), CGImageGetHeight(cg));
            ctype = @"CGImage";
        } else if (c) {
            ctype = NSStringFromClass([(id)c class]);
        }
        SS16ViewLog([NSString stringWithFormat:@"layer[%lu] %@ frame=%@ gravity=%@ hidden=%d opacity=%.2f contents=%@ size=%@ scale=%.2f anchor=%@ z=%.1f",
                     (unsigned long)i, NSStringFromClass([l class]), NSStringFromCGRect(l.frame),
                     l.contentsGravity ?: @"(nil)", l.hidden, l.opacity, ctype,
                     NSStringFromCGSize(csz), l.contentsScale, NSStringFromCGPoint(l.anchorPoint), l.zPosition]);
    }
    CATransform3D nt = self.nearLayer.transform;
    SS16ViewLog([NSString stringWithFormat:@"nearLayer bounds=%@ pos=%@ scale=%.3f gravity=%@ m11=%.3f m12=%.3f m21=%.3f m22=%.3f m34=%.5f tx=%.1f ty=%.1f",
                 NSStringFromCGRect(self.nearLayer.bounds), NSStringFromCGPoint(self.nearLayer.position),
                 self.nearLayer.contentsScale, self.nearLayer.contentsGravity ?: @"(nil)",
                 nt.m11, nt.m12, nt.m21, nt.m22, nt.m34, nt.m41, nt.m42]);
    UIView *host = self.superview;
    if (host) {
        SS16ViewLog([NSString stringWithFormat:@"host=%@ frame=%@ bounds=%@ subviews=%lu",
                     NSStringFromClass([host class]), NSStringFromCGRect(host.frame),
                     NSStringFromCGRect(host.bounds), (unsigned long)host.subviews.count]);
        for (NSUInteger i = 0; i < host.subviews.count; i++) {
            UIView *v = host.subviews[i];
            SS16ViewLog([NSString stringWithFormat:@"  sub[%lu] %@ frame=%@ hidden=%d alpha=%.2f",
                         (unsigned long)i, NSStringFromClass([v class]), NSStringFromCGRect(v.frame),
                         v.hidden, v.alpha]);
        }
    }
}

- (void)startMotion {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    if ((!prefs.enabled && !self.previewMode) || ![self ss16_hasRenderableLayers]) {
        [self stopMotion];
        return;
    }
    if (!self.motionManager) {
        self.motionManager = [[CMMotionManager alloc] init];
    }
    if (!self.motionQueue) {
        self.motionQueue = [[NSOperationQueue alloc] init];
        self.motionQueue.name = @"com.spatialscene16.motion";
        self.motionQueue.maxConcurrentOperationCount = 1;
        self.motionQueue.qualityOfService = NSQualityOfServiceUserInteractive;
    }
    if (!self.motionManager.accelerometerActive) {
        // Use raw accelerometer samples instead of CMDeviceMotion.gravity:
        // CoreMotion low-pass filters gravity with a ~0.3s time constant,
        // which made the layers visibly lag behind fast hand movement.
        // 100 Hz keeps sample latency under 10 ms.
        self.motionManager.accelerometerUpdateInterval = 1.0 / 100.0;
        __weak typeof(self) weakSelf = self;
        [self.motionManager startAccelerometerUpdatesToQueue:self.motionQueue
                                                 withHandler:^(CMAccelerometerData * _Nullable data, NSError * _Nullable error) {
            if (!data) return;
            // Acceleration is in the DEVICE coordinate system (y up along the
            // screen, z out of the screen). Recover the physical angles:
            //   tilt = angle between screen and horizontal plane
            //          (0 = flat on table, 90 = upright)
            //   lean = side-to-side roll around the screen normal
            // At tilt = alignTiltDeg and lean = 0, nx = ny = 0 so the paired
            // foreground and background layers line up exactly.
            CMAcceleration g = data.acceleration;
            // Normalize to the world-up direction in device coordinates, then
            // low-pass the VECTOR (not the final angle). Raw accelerometer
            // samples contain sensor noise and hand-swing linear acceleration;
            // without this filter the near layer (8.5x travel) visibly jumps.
            // A 100 Hz vector filter with alpha 0.22 has a ~41 ms time
            // constant: smooth without the ~0.3s lag of CMDeviceMotion.gravity.
            double vx = g.x;
            double vy = -g.y;  // upward component when screen faces up
            double vz = -g.z;
            double mag = sqrt(vx * vx + vy * vy + vz * vz);
            if (mag < 0.25) return;
            vx /= mag; vy /= mag; vz /= mag;
            // Down-weight samples whose magnitude deviates strongly from 1g
            // (fast hand flick / linear acceleration spike).
            double vecAlpha = (fabs(mag - 1.0) > 0.28) ? 0.05 : 0.22;
            SS16ParallaxView *strongSelf = weakSelf;
            if (!strongSelf) return;
            if (!strongSelf.filtInitialized) {
                strongSelf.filtGX = vx;
                strongSelf.filtGY = vy;
                strongSelf.filtGZ = vz;
                strongSelf.filtInitialized = YES;
            } else {
                strongSelf.filtGX += (vx - strongSelf.filtGX) * vecAlpha;
                strongSelf.filtGY += (vy - strongSelf.filtGY) * vecAlpha;
                strongSelf.filtGZ += (vz - strongSelf.filtGZ) * vecAlpha;
            }
            double fx = strongSelf.filtGX;
            double fy = strongSelf.filtGY;
            double fz = strongSelf.filtGZ;
            double fm = sqrt(fx * fx + fy * fy + fz * fz);
            if (fm < 0.25) return;
            fx /= fm; fy /= fm; fz /= fm;
            double tilt = atan2(fy, fz) * 180.0 / M_PI;
            double lean = atan2(fx, sqrt(fy * fy + fz * fz)) * 180.0 / M_PI;
            CGFloat alignDeg = [SS16Preferences.sharedInstance alignTiltDegForScene:strongSelf.sceneTarget];
            if (alignDeg < 5.0 || alignDeg > 85.0) alignDeg = SS16AlignTiltDegDefault;
            strongSelf.rawGX = g.x;
            strongSelf.rawGY = g.y;
            strongSelf.rawGZ = g.z;
            strongSelf.tiltDeg = (CGFloat)tilt;
            strongSelf.leanDeg = (CGFloat)lean;
            strongSelf.rawPitch = (CGFloat)((tilt - alignDeg) / SS16FullTiltDeg);
            strongSelf.rawRoll = (CGFloat)(lean / SS16FullTiltDeg);
        }];
    }
    if (!self.displayLink) {
        self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(ss16_tick)];
        self.displayLink.preferredFramesPerSecond = 60;
        [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
}

- (void)stopMotion {
    [self.displayLink invalidate];
    self.displayLink = nil;
    if (self.motionManager.accelerometerActive) {
        [self.motionManager stopAccelerometerUpdates];
    }
    self.hostBaselineCaptured = NO;
    self.hostChainBase = nil;
    self.lastHostChainSig = nil;
    self.stableHostFrames = 0;
    self.smoothRoll = 0;
    self.smoothPitch = 0;
    self.filtInitialized = NO;
    self.lastNX = 999.0;
    self.lastNY = 999.0;
    self.lastForegroundOffset = CGPointMake(999.0, 999.0);
    self.lastForegroundScale = 999.0;
    self.lastBackgroundScale = 999.0;
    self.lastAppliedStrength = -1.0;
    self.lastMotionLogTime = 0;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.stageLayer.affineTransform = CGAffineTransformIdentity;
    self.bleedLayer.affineTransform = CGAffineTransformIdentity;
    self.farLayer.affineTransform = CGAffineTransformIdentity;
    self.midLayer.affineTransform = CGAffineTransformIdentity;
    self.nearLayer.transform = CATransform3DIdentity;
    self.nearLayer.affineTransform = CGAffineTransformIdentity;
    [CATransaction commit];
}

// Snapshot the geometry of the CoverSheet host and its visible content root.
// On iOS 16.2 the unlock animation moves the CoverSheet's inner view (not the
// UIWindow itself), so watching only the window misses the first ~1s of the
// transition. Once this signature has been stable on the lock screen, any
// change means the lock screen is being dismissed.
- (NSString *)ss16_hostChainSignature {
    NSMutableString *sig = [NSMutableString string];
    UIView *v = self.superview;
    for (int depth = 0; v && depth < 3; depth++) {
        [sig appendFormat:@"|%@ c=%.1f,%.1f t=%.4f,%.4f,%.4f,%.4f,%.1f,%.1f a=%.3f o=%.3f b=%.1f,%.1f h=%d",
         NSStringFromClass([v class]), v.center.x, v.center.y,
         v.transform.a, v.transform.b, v.transform.c, v.transform.d, v.transform.tx, v.transform.ty,
         v.alpha, v.layer.opacity, v.bounds.size.width, v.bounds.size.height, v.hidden];
        UIView *largest = nil;
        CGFloat bestArea = 0.0;
        for (UIView *sub in v.subviews) {
            if (sub == self || sub.hidden) continue;
            CGFloat area = sub.frame.size.width * sub.frame.size.height;
            if (area > bestArea) { bestArea = area; largest = sub; }
        }
        v = largest;
    }
    return sig;
}

- (void)ss16_tick {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    if ((!prefs.enabled && !self.previewMode) || ![self ss16_hasRenderableLayers]) {
        [self stopMotion];
        return;
    }

    // Only the authoritative lock state may trigger unlock from inside the
    // view. During lock-in, SpringBoard animates CoverSheet alpha and leaves
    // SBHomeScreenWindow visible for a moment; treating those window fades as
    // an unlock removed our overlay right after it appeared on the lock screen.
    if (!self.previewMode && !self.homeScreenMode && !SS16LockScreenIsLocked()) {
        [self stopMotion];
        [[NSNotificationCenter defaultCenter] postNotificationName:@"SS16HostFadingOutNotification" object:nil];
        return;
    }

    SS16SceneTarget scene = self.sceneTarget;
    // rawRoll / rawPitch are already normalized angles (1.0 = 22 deg from the
    // calibrated alignment pose). The dead zone is continuous (subtractive),
    // so it suppresses hand tremor without shifting the alignment point.
    // Every parameter is read for this view's own scene (lock vs home) so the
    // two scenes never interfere with each other.
    CGFloat dead = SS16Clamp([prefs deadZoneForScene:scene], 0.0, 0.2);
    CGFloat roll = SS16ApplyDeadZone(self.rawRoll, dead);
    CGFloat pitch = SS16ApplyDeadZone(self.rawPitch, dead);
    roll = SS16Clamp(roll, -1.0, 1.0);
    pitch = SS16Clamp(pitch, -1.0, 1.0);

    CGFloat alpha = SS16Clamp([prefs smoothingForScene:scene], 0.05, 1.0);
    CGFloat dRoll = SS16Clamp((roll - self.smoothRoll) * alpha, -0.12, 0.12);
    CGFloat dPitch = SS16Clamp((pitch - self.smoothPitch) * alpha, -0.12, 0.12);
    self.smoothRoll += dRoll;
    self.smoothPitch += dPitch;

    // Cap the normalized tilt; horizontal excursion is additionally clamped
    // to the overscan margin inside ss16_applyTransformsWithNx:ny: so high
    // strength values (up to 60) can never expose the image edges.
    CGFloat nx = SS16Clamp(self.smoothRoll, -0.85, 0.85);
    CGFloat ny = SS16Clamp(self.smoothPitch, -0.85, 0.85);
    CGFloat s = SS16Clamp([prefs parallaxStrengthForScene:scene], 0.0, 60.0);
    CGFloat alignDeg = SS16Clamp([prefs alignTiltDegForScene:scene], 5.0, 85.0);
    CGPoint fgOffset = [prefs foregroundOffsetForScene:scene];
    CGFloat fgScale = [prefs foregroundScaleForScene:scene];
    CGFloat bgScale = [prefs backgroundScaleForScene:scene];

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - self.lastMotionLogTime > 4.0) {
        self.lastMotionLogTime = now;
        SS16ViewLog([NSString stringWithFormat:@"motion scene=%ld tilt=%.1f lean=%.1f align=%.1f g=%.3f,%.3f,%.3f nx=%.3f ny=%.3f s=%.1f sm=%.2f off=%.1f,%.1f fgScale=%.2f bgScale=%.2f preview=%d active=%d link=%d",
                     (long)scene, self.tiltDeg, self.leanDeg, alignDeg,
                     self.rawGX, self.rawGY, self.rawGZ, nx, ny, s, alpha,
                     fgOffset.x, fgOffset.y, fgScale, bgScale, self.previewMode,
                     self.motionManager.accelerometerActive, self.displayLink != nil]);
    }

    // Skip redundant layer commits when the phone is still and no parameter
    // (strength / foreground position) changed.
    BOOL unchanged = fabs(nx - self.lastNX) < 0.0005 &&
                     fabs(ny - self.lastNY) < 0.0005 &&
                     fabs(s - self.lastAppliedStrength) < 0.01 &&
                     fabs(fgOffset.x - self.lastForegroundOffset.x) < 0.01 &&
                     fabs(fgOffset.y - self.lastForegroundOffset.y) < 0.01 &&
                     fabs(fgScale - self.lastForegroundScale) < 0.001 &&
                     fabs(bgScale - self.lastBackgroundScale) < 0.001;
    if (unchanged) return;
    self.lastNX = nx;
    self.lastNY = ny;
    self.lastForegroundOffset = fgOffset;
    self.lastForegroundScale = fgScale;
    self.lastBackgroundScale = bgScale;
    self.lastAppliedStrength = s;
    [self ss16_applyTransformsWithNx:nx ny:ny];
}

// Applies the parallax transform for the current scene's parameters.
// nx / ny are the normalized tilt inputs (-.85...85).
- (void)ss16_applyTransformsWithNx:(CGFloat)nx ny:(CGFloat)ny {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    SS16SceneTarget scene = self.sceneTarget;
    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);
    if (w < 1.0 || h < 1.0) return;
    CGFloat s = SS16Clamp([prefs parallaxStrengthForScene:scene], 0.0, 60.0);
    CGPoint fgOffset = [prefs foregroundOffsetForScene:scene];
    CGFloat fgScale = SS16Clamp([prefs foregroundScaleForScene:scene], 0.5, 2.0);
    CGFloat bgScale = SS16Clamp([prefs backgroundScaleForScene:scene], 0.7, 1.8);
    // Foreground offset is stored in reference points measured on a 430pt-wide
    // screen; scale it to this view (preview is smaller than the real screen).
    CGFloat refScale = w / 430.0;

    // Commit transforms with actions disabled so there is no implicit 0.25s
    // CAAnimation tail on any layer; movement follows the hand frame by frame.
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    // Pure 2D stage: no rotation and no extra scale so the foreground keeps
    // its original size relative to the background.
    self.stageLayer.affineTransform = CGAffineTransformIdentity;

    // Keep the background shift inside the overscan margin left by the
    // user's background size, so even the maximum strength (60) never exposes
    // an image edge. The clamp scales with the view size, so the in-app
    // preview matches the real screen proportionally.
    CGFloat effectiveOverscan = SS16OverscanScale * bgScale;
    CGFloat marginFactor = MAX(0.0, effectiveOverscan - 1.0);
    CGFloat maxFarX = marginFactor * 0.5 * w * 0.94;
    CGFloat maxFarY = marginFactor * 0.5 * h * 0.94;
    CGFloat farX = SS16Clamp(-nx * s * 0.38, -maxFarX, maxFarX);
    CGFloat farY = SS16Clamp(ny * s * 0.38, -maxFarY, maxFarY);
    // Background size: scale around the view centre, then translate. The
    // mid layer (auto depth mode) follows the background size as well.
    CGAffineTransform bgTransform =
        CGAffineTransformConcat(CGAffineTransformMakeScale(bgScale, bgScale),
                                CGAffineTransformMakeTranslation(farX, farY));
    self.farLayer.affineTransform = bgTransform;
    if (!self.midLayer.hidden) {
        CGFloat midX = SS16Clamp(-nx * s * 0.13, -maxFarX, maxFarX);
        CGFloat midY = SS16Clamp(ny * s * 0.13, -maxFarY, maxFarY);
        self.midLayer.affineTransform =
            CGAffineTransformConcat(CGAffineTransformMakeScale(bgScale, bgScale),
                                    CGAffineTransformMakeTranslation(midX, midY));
    }
    // Foreground: user-chosen size and base position offset plus a subtle
    // parallax shift and perspective trapezoid (yaw +/-2.5 deg, pitch +/-1.5
    // deg); depth planes remain thousands of points apart so the near layer
    // can never be occluded by the background.
    CATransform3D nearT = CATransform3DIdentity;
    nearT.m34 = -1.0 / 420.0;
    nearT = CATransform3DTranslate(nearT,
                                   fgOffset.x * refScale + nx * s * 0.10,
                                   fgOffset.y * refScale - ny * s * 0.10,
                                   0.0);
    nearT = CATransform3DRotate(nearT, (CGFloat)(nx * 2.5 * M_PI / 180.0), 0.0, 1.0, 0.0);
    nearT = CATransform3DRotate(nearT, (CGFloat)(-ny * 1.5 * M_PI / 180.0), 1.0, 0.0, 0.0);
    nearT = CATransform3DScale(nearT, fgScale, fgScale, 1.0);
    self.nearLayer.transform = nearT;
    [CATransaction commit];
}

- (void)ss16_prefsChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        [SS16Preferences.sharedInstance reload];
        [self reloadLayers];
        // Only the in-app preview stays visible when the lock screen switch is
        // off; the lock screen instance is controlled by the SpringBoard tweak.
        if (self.previewMode) {
            self.hidden = NO;
            if (SS16Preferences.sharedInstance.enabled) {
                [self startMotion];
            } else {
                [self stopMotion];
            }
        }
    });
}

- (void)ss16_appBackgrounded {
    if (SS16Preferences.sharedInstance.pauseWhenScreenOff) {
        [self stopMotion];
    }
}

- (void)ss16_appForegrounded {
    [self startMotion];
}

@end

#import "SS16RootViewController.h"
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <spawn.h>
#import <unistd.h>
#import <sys/wait.h>
#import "SS16Preferences.h"
#import "SS16DepthProcessor.h"
#import "SS16ParallaxView.h"

extern char **environ;

typedef NS_ENUM(NSInteger, SS16PendingAssetType) {
    SS16PendingAssetTypeNone = 0,
    SS16PendingAssetTypeForeground = 1,
    SS16PendingAssetTypeDepth = 2,
    SS16PendingAssetTypeManualForeground = 3,
    SS16PendingAssetTypeManualBackground = 4
};

typedef NS_ENUM(NSInteger, SS16ButtonStyle) {
    SS16ButtonStylePrimary = 0,
    SS16ButtonStyleSecondary = 1,
    SS16ButtonStyleDestructive = 2
};

@interface SS16RootViewController () <PHPickerViewControllerDelegate,
                                      UIDocumentPickerDelegate>
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) NSMutableArray<UIView *> *elements;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UISwitch *enableSwitch;
@property (nonatomic, strong) UISwitch *lockSwitch;
@property (nonatomic, strong) UISwitch *homeSwitch;
@property (nonatomic, strong) SS16ParallaxView *previewView;
@property (nonatomic, strong) SS16ParallaxView *fullscreenPreviewView;
@property (nonatomic, strong) UIImage *sourceImage;
@property (nonatomic, strong) UIImage *pendingForeground;
@property (nonatomic, strong) UIImage *pendingDepth;
@property (nonatomic, strong) UIImage *manualForeground;
@property (nonatomic, strong) UIImage *manualBackground;
@property (nonatomic, assign) SS16PendingAssetType pendingType;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, UILabel *> *valueLabels;
@end

@implementation SS16RootViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"空间场景壁纸";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.elements = [NSMutableArray array];
    self.valueLabels = [NSMutableDictionary dictionary];

    self.scrollView = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    self.scrollView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.scrollView];

    __weak typeof(self) weakSelf = self;
    CGFloat y = 12.0;

    // Status + master switch
    CGFloat statusH = 68.0;
    UIView *statusCard = [self ss16_cardWithTitle:nil height:statusH content:^(UIView *card, CGFloat top) {
        weakSelf.statusDot = [[UIView alloc] initWithFrame:CGRectMake(18, 29, 10, 10)];
        weakSelf.statusDot.layer.cornerRadius = 5;
        weakSelf.statusDot.backgroundColor = [UIColor systemOrangeColor];
        [card addSubview:weakSelf.statusDot];

        weakSelf.statusLabel = [weakSelf ss16_hintLabel:@"尚未生成分层壁纸"];
        weakSelf.statusLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        weakSelf.statusLabel.numberOfLines = 2;
        weakSelf.statusLabel.frame = CGRectMake(36, 14, CGRectGetWidth(card.bounds) - 118, 40);
        weakSelf.statusLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:weakSelf.statusLabel];

        weakSelf.enableSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(CGRectGetWidth(card.bounds) - 70, 18, 0, 0)];
        weakSelf.enableSwitch.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [weakSelf.enableSwitch addTarget:weakSelf action:@selector(ss16_switchChanged:) forControlEvents:UIControlEventValueChanged];
        [card addSubview:weakSelf.enableSwitch];
    }];
    [self ss16_placeCard:statusCard atY:&y height:statusH];

    // Live preview
    CGFloat previewH = 468.0;
    UIView *previewCard = [self ss16_cardWithTitle:@"实时预览" subtitle:@"倾斜手机查看视差" height:previewH content:^(UIView *card, CGFloat top) {
        CGFloat cw = CGRectGetWidth(card.bounds);
        weakSelf.previewView = [[SS16ParallaxView alloc] initWithFrame:CGRectMake(16, top, cw - 32, 356)];
        weakSelf.previewView.previewMode = YES;
        weakSelf.previewView.layer.cornerRadius = 12;
        weakSelf.previewView.layer.masksToBounds = YES;
        weakSelf.previewView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:weakSelf.previewView];

        UIButton *btn = [weakSelf ss16_button:@"全屏预览（点击画面关闭）"
                                        style:SS16ButtonStyleSecondary
                                       action:@selector(ss16_fullscreenPreview)];
        btn.frame = CGRectMake(16, top + 368, cw - 32, 40);
        btn.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:btn];
    }];
    [self ss16_placeCard:previewCard atY:&y height:previewH];

    // Layer image selection
    CGFloat pickH = 186.0;
    UIView *pickCard = [self ss16_cardWithTitle:@"分层图片" height:pickH content:^(UIView *card, CGFloat top) {
        CGFloat cw = CGRectGetWidth(card.bounds);
        UIButton *fg = [weakSelf ss16_button:@"选择前景图（透明 PNG 优先）"
                                       style:SS16ButtonStylePrimary
                                      action:@selector(ss16_pickManualForeground)];
        fg.frame = CGRectMake(16, top, cw - 32, 46);
        fg.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:fg];

        UIButton *bg = [weakSelf ss16_button:@"选择背景图"
                                       style:SS16ButtonStylePrimary
                                      action:@selector(ss16_pickManualBackground)];
        bg.frame = CGRectMake(16, top + 54, cw - 32, 46);
        bg.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:bg];

        UILabel *note = [weakSelf ss16_hintLabel:@"前景与背景建议同尺寸；选完背景后自动合成并应用。"];
        note.frame = CGRectMake(16, top + 108, cw - 32, 30);
        note.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:note];
    }];
    [self ss16_placeCard:pickCard atY:&y height:pickH];

    // Apply targets: lock screen and/or Home screen
    CGFloat targetsH = 144.0;
    UIView *targetsCard = [self ss16_cardWithTitle:@"应用目标" height:targetsH content:^(UIView *card, CGFloat top) {
        CGFloat cw = CGRectGetWidth(card.bounds);
        UILabel *lockLabel = [weakSelf ss16_label:@"锁屏壁纸"];
        lockLabel.frame = CGRectMake(16, top + 6, 200, 28);
        [card addSubview:lockLabel];
        weakSelf.lockSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(cw - 70, top + 5, 0, 0)];
        weakSelf.lockSwitch.tag = 1;
        weakSelf.lockSwitch.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [weakSelf.lockSwitch addTarget:weakSelf action:@selector(ss16_targetSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        [card addSubview:weakSelf.lockSwitch];

        UILabel *homeLabel = [weakSelf ss16_label:@"桌面壁纸"];
        homeLabel.frame = CGRectMake(16, top + 52, 200, 28);
        [card addSubview:homeLabel];
        weakSelf.homeSwitch = [[UISwitch alloc] initWithFrame:CGRectMake(cw - 70, top + 51, 0, 0)];
        weakSelf.homeSwitch.tag = 2;
        weakSelf.homeSwitch.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [weakSelf.homeSwitch addTarget:weakSelf action:@selector(ss16_targetSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        [card addSubview:weakSelf.homeSwitch];
    }];
    [self ss16_placeCard:targetsCard atY:&y height:targetsH];

    // Adjustable parameters
    CGFloat paramsH = 302.0;
    UIView *paramsCard = [self ss16_cardWithTitle:@"效果参数" height:paramsH content:^(UIView *card, CGFloat top) {
        SS16Preferences *prefs = SS16Preferences.sharedInstance;
        [weakSelf ss16_addSliderTag:1 title:@"视差强度" min:0 max:35 value:prefs.parallaxStrength format:@"%.0f" inCard:card y:top];
        [weakSelf ss16_addSliderTag:2 title:@"平滑系数" min:0.05 max:1.0 value:prefs.smoothing format:@"%.2f" inCard:card y:top + 62];
        [weakSelf ss16_addSliderTag:3 title:@"重合角" min:15 max:80 value:prefs.alignTiltDeg format:@"%.0f°" inCard:card y:top + 124];
        [weakSelf ss16_addSliderTag:4 title:@"静止死区" min:0 max:0.15 value:prefs.deadZone format:@"%.2f" inCard:card y:top + 186];
    }];
    [self ss16_placeCard:paramsCard atY:&y height:paramsH];

    // Brief usage guide
    CGFloat guideH = 320.0;
    UIView *guideCard = [self ss16_cardWithTitle:@"使用说明" height:guideH content:^(UIView *card, CGFloat top) {
        NSString *guide = @"1. 先点「选择前景图」选主体透明背景的 PNG，再点「选择背景图」选照片；选完自动合成并应用。\n"
                          @"2. 在「应用目标」开启「锁屏壁纸」和/或「桌面壁纸」，可单独或同时使用；桌面图标与操作不受影响。\n"
                          @"3. 两张图建议同为竖屏且尺寸一致，前景透明底会原样使用，不会额外改动边缘。\n"
                          @"4. 锁屏或桌面倾斜手机查看视差；在「重合角」附近前景与背景正好对齐，可调该滑块校准。\n"
                          @"5. 追求跟手调高「平滑系数」，想更稳重调低「视差强度」或调大「静止死区」。\n"
                          @"6. 卸载插件会自动还原系统壁纸，也可随时用下方按钮手动还原。";
        UILabel *label = [weakSelf ss16_hintLabel:guide];
        label.font = [UIFont systemFontOfSize:13];
        label.frame = CGRectMake(16, top, CGRectGetWidth(card.bounds) - 32, 270);
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:label];
    }];
    [self ss16_placeCard:guideCard atY:&y height:guideH];

    // Apply / restore
    CGFloat actionH = 118.0;
    UIView *actionCard = [self ss16_cardWithTitle:nil height:actionH content:^(UIView *card, CGFloat top) {
        CGFloat cw = CGRectGetWidth(card.bounds);
        UIButton *apply = [weakSelf ss16_button:@"立即应用"
                                          style:SS16ButtonStylePrimary
                                         action:@selector(ss16_apply)];
        apply.frame = CGRectMake(16, top + 4, cw - 32, 46);
        apply.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:apply];

        UIButton *restore = [weakSelf ss16_button:@"还原系统壁纸"
                                            style:SS16ButtonStyleDestructive
                                           action:@selector(ss16_restoreWallpaper)];
        restore.frame = CGRectMake(16, top + 58, cw - 32, 44);
        restore.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [card addSubview:restore];
    }];
    [self ss16_placeCard:actionCard atY:&y height:actionH];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(ss16_prefsChanged)
                                                 name:SS16PrefsChangedNotification
                                               object:nil];
    [self ss16_prefsChanged];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat bottom = 0.0;
    for (UIView *card in self.elements) {
        bottom = MAX(bottom, CGRectGetMaxY(card.frame));
    }
    self.scrollView.contentSize = CGSizeMake(CGRectGetWidth(self.scrollView.bounds), bottom + 24.0);
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.previewView reloadLayers];
    [self.previewView startMotion];
}

- (void)viewWillDisappear:(BOOL)animated {
    [self.previewView stopMotion];
    [super viewWillDisappear:animated];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - UI builders

- (void)ss16_placeCard:(UIView *)card atY:(CGFloat *)y height:(CGFloat)height {
    card.frame = CGRectMake(16, *y, CGRectGetWidth(self.scrollView.bounds) - 32.0, height);
    *y += height + 14.0;
}

- (UIView *)ss16_cardWithTitle:(NSString *)title
                        height:(CGFloat)height
                       content:(void (^)(UIView *card, CGFloat top))content {
    return [self ss16_cardWithTitle:title subtitle:nil height:height content:content];
}

- (UIView *)ss16_cardWithTitle:(NSString *)title
                      subtitle:(NSString *)subtitle
                        height:(CGFloat)height
                       content:(void (^)(UIView *card, CGFloat top))content {
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(16, 0, CGRectGetWidth(self.view.bounds) - 32.0, height)];
    card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    card.layer.cornerRadius = 14;
    card.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [self.scrollView addSubview:card];
    [self.elements addObject:card];

    CGFloat top = 12.0;
    if (title.length > 0) {
        UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(16, 14, 200, 22)];
        titleLabel.text = title;
        titleLabel.font = [UIFont boldSystemFontOfSize:16];
        [card addSubview:titleLabel];
        if (subtitle.length > 0) {
            UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(CGRectGetWidth(card.bounds) - 196, 16, 180, 18)];
            sub.text = subtitle;
            sub.font = [UIFont systemFontOfSize:12];
            sub.textColor = [UIColor secondaryLabelColor];
            sub.textAlignment = NSTextAlignmentRight;
            sub.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
            [card addSubview:sub];
        }
        top = 46.0;
    }
    if (content) content(card, top);
    return card;
}

- (UILabel *)ss16_hintLabel:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:13];
    label.textColor = [UIColor secondaryLabelColor];
    label.numberOfLines = 0;
    return label;
}

- (UILabel *)ss16_label:(NSString *)text {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    return label;
}

- (UIButton *)ss16_button:(NSString *)title style:(SS16ButtonStyle)style action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    button.layer.cornerRadius = 10;
    button.clipsToBounds = YES;
    if (style == SS16ButtonStylePrimary) {
        button.backgroundColor = [UIColor systemBlueColor];
        [button setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    } else if (style == SS16ButtonStyleDestructive) {
        button.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.12];
        [button setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
    } else {
        button.backgroundColor = [UIColor tertiarySystemFillColor];
        [button setTitleColor:[UIColor labelColor] forState:UIControlStateNormal];
    }
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (void)ss16_addSliderTag:(NSInteger)tag
                    title:(NSString *)title
                      min:(CGFloat)min
                      max:(CGFloat)max
                    value:(CGFloat)value
                   format:(NSString *)format
                   inCard:(UIView *)card
                        y:(CGFloat)y {
    CGFloat cw = CGRectGetWidth(card.bounds);
    UILabel *titleLabel = [self ss16_label:title];
    titleLabel.frame = CGRectMake(16, y, 160, 22);
    [card addSubview:titleLabel];

    UILabel *valueLabel = [self ss16_label:[NSString stringWithFormat:format, value]];
    valueLabel.frame = CGRectMake(cw - 86, y, 70, 22);
    valueLabel.textAlignment = NSTextAlignmentRight;
    valueLabel.textColor = [UIColor secondaryLabelColor];
    valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightMedium];
    valueLabel.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    self.valueLabels[@(tag)] = valueLabel;
    [card addSubview:valueLabel];

    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(16, y + 28, cw - 32, 24)];
    slider.tag = tag;
    slider.minimumValue = min;
    slider.maximumValue = max;
    slider.value = value;
    slider.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [slider addTarget:self action:@selector(ss16_sliderChanged:) forControlEvents:UIControlEventValueChanged];
    [card addSubview:slider];
}

#pragma mark - Actions

- (void)ss16_prefsChanged {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    self.enableSwitch.on = prefs.enabled;
    self.lockSwitch.on = prefs.applyToLockScreen;
    self.homeSwitch.on = prefs.applyToHomeScreen;
    BOOL ready = [prefs hasValidLayers];
    NSString *modeText = prefs.layerMode == 2 ? @"3 层深度" : (prefs.layerMode == 1 ? @"2 层前景" : @"未生成");
    NSMutableArray<NSString *> *targets = [NSMutableArray array];
    if (prefs.applyToLockScreen) [targets addObject:@"锁屏"];
    if (prefs.applyToHomeScreen) [targets addObject:@"桌面"];
    NSString *targetsText = targets.count > 0 ? [targets componentsJoinedByString:@" + "] : @"未选目标";
    NSString *stateText = !ready ? @"请先选择前景图与背景图"
                        : (prefs.enabled ? [NSString stringWithFormat:@"已启用 · %@", targetsText]
                                         : @"已就绪（未启用）");
    self.statusLabel.text = [NSString stringWithFormat:@"当前分层：%@ · %@", modeText, stateText];
    BOOL active = ready && prefs.enabled && targets.count > 0;
    self.statusDot.backgroundColor = active ? [UIColor systemGreenColor] : [UIColor systemOrangeColor];
    [self.previewView reloadLayers];
}

- (void)ss16_switchChanged:(UISwitch *)sender {
    SS16Preferences.sharedInstance.enabled = sender.on;
    [SS16Preferences.sharedInstance save];
    [self ss16_prefsChanged];
}

- (void)ss16_targetSwitchChanged:(UISwitch *)sender {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    if (sender.tag == 1) prefs.applyToLockScreen = sender.on;
    else if (sender.tag == 2) prefs.applyToHomeScreen = sender.on;
    [prefs save];
    [self ss16_prefsChanged];
}

- (void)ss16_sliderChanged:(UISlider *)slider {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    NSString *format = (slider.tag == 1) ? @"%.0f" : ((slider.tag == 3) ? @"%.0f°" : @"%.2f");
    self.valueLabels[@(slider.tag)].text = [NSString stringWithFormat:format, slider.value];
    switch (slider.tag) {
        case 1: prefs.parallaxStrength = slider.value; break;
        case 2: prefs.smoothing = slider.value; break;
        case 3: prefs.alignTiltDeg = slider.value; break;
        case 4: prefs.deadZone = slider.value; break;
        default: break;
    }
    [prefs save];
}

- (void)ss16_pickPhoto {
    // PHPickerViewController avoids the legacy UIImagePickerController/PhotosUI
    // export path that throws in PUPhotoPickerExtensionHostContext on iOS 16.
    PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
    configuration.filter = [PHPickerFilter imagesFilter];
    configuration.selectionLimit = 1;
    if (@available(iOS 15.0, *)) {
        // Prefer the locally available asset representation (avoid iCloud download failures).
        configuration.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
    }
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)ss16_pastePhoto {
    UIPasteboard *pasteboard = [UIPasteboard generalPasteboard];
    UIImage *image = pasteboard.image;
    if (!image) {
        NSArray *preferred = @[@"public.jpeg", @"public.png", @"public.heic", @"public.tiff", @"public.image"];
        for (NSString *type in preferred) {
            NSData *data = [pasteboard dataForPasteboardType:type];
            if (data) {
                image = [UIImage imageWithData:data];
                if (image) break;
            }
        }
    }
    if (!image) {
        for (NSString *type in pasteboard.pasteboardTypes) {
            NSData *data = [pasteboard dataForPasteboardType:type];
            image = data ? [UIImage imageWithData:data] : nil;
            if (image) break;
        }
    }
    if (!image) {
        [self ss16_showMessage:@"剪贴板中没有可解码的图片。请打开「照片」App 选一张图，点分享 →「拷贝」，再回来点此按钮；或改用 1D。"];
        return;
    }
    self.sourceImage = [self ss16_normalizedImage:image];
    [self ss16_updateStatus:@"已从剪贴板导入照片：点 2A 自动分割，或 2B / 2C 导入前景与深度图"];
}

- (BOOL)ss16_loadImportedBaseWithNotify:(BOOL)notify {
    NSArray *names = @[@"import.jpg", @"import.jpeg", @"import.png", @"import.heic"];
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    NSArray<NSString *> *docDirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (docDirs.count > 0) [dirs addObject:docDirs[0]];
    [dirs addObject:[[NSBundle mainBundle] bundlePath]];
    [dirs addObject:SS16AssetsDir];
    [dirs addObject:@"/var/mobile/Media/Downloads/SpatialScene16"];
    [dirs addObject:@"/var/mobile/Documents"];

    NSMutableString *detail = [NSMutableString string];
    for (NSString *dir in dirs) {
        for (NSString *name in names) {
            NSString *path = [dir stringByAppendingPathComponent:name];
            NSError *readError = nil;
            NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&readError];
            if (!data) {
                if (readError && detail.length < 400) {
                    [detail appendFormat:@"%@ → %@\n", path, readError.localizedDescription];
                }
                continue;
            }
            UIImage *image = [UIImage imageWithData:data];
            if (image) {
                self.sourceImage = [self ss16_normalizedImage:image];
                if (notify) {
                    [self ss16_updateStatus:@"已读取导入底图：点 2A 自动分割，或 2B / 2C 导入前景与深度图"];
                }
                return YES;
            }
        }
    }
    if (notify) {
        NSString *hint = detail.length > 0
            ? [NSString stringWithFormat:@"\n\n读取细节：\n%@", detail]
            : @"";
        [self ss16_showMessage:[NSString stringWithFormat:
            @"未找到导入图片。请把图片放到 /var/jb/Library/Application Support/SpatialScene16/import.jpg 或 App 的 Documents/import.jpg 后再点本按钮。%@", hint]];
    }
    return NO;
}

- (void)ss16_loadImportedBase {
    [self ss16_loadImportedBaseWithNotify:YES];
}

- (void)ss16_pickPhotoFile {
    self.pendingType = SS16PendingAssetTypeNone;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                                              initWithDocumentTypes:@[@"public.image", @"public.png", @"public.jpeg", @"public.heic"]
                                                             inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)ss16_autoSegment {
    if (!self.sourceImage) {
        [self ss16_showMessage:@"请先点「1B 从剪贴板导入」或「1C 从文件导入」选择底图"];
        return;
    }
    [self ss16_updateStatus:@"正在端侧分割前景，请稍候…"];
    __weak typeof(self) weakSelf = self;
    [SS16DepthProcessor generateLayersFromImage:self.sourceImage
                                     completion:^(BOOL success, NSString *message) {
        [weakSelf ss16_updateStatus:message ?: (success ? @"生成成功" : @"生成失败")];
        [weakSelf.previewView reloadLayers];
        if (success) {
            [weakSelf.previewView startMotion];
        }
    }];
}

- (void)ss16_pickManualForeground {
    self.pendingType = SS16PendingAssetTypeManualForeground;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                                              initWithDocumentTypes:@[@"public.image", @"public.png",
                                                                      @"public.jpeg", @"public.heic",
                                                                      @"public.tiff", @"public.webp"]
                                                             inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)ss16_pickManualBackground {
    self.pendingType = SS16PendingAssetTypeManualBackground;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                                              initWithDocumentTypes:@[@"public.image", @"public.png", @"public.jpeg", @"public.heic"]
                                                             inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)ss16_pickForeground {
    self.pendingType = SS16PendingAssetTypeForeground;
    [self ss16_openDocumentPicker];
}

- (void)ss16_pickDepth {
    self.pendingType = SS16PendingAssetTypeDepth;
    [self ss16_openDocumentPicker];
}

- (void)ss16_openDocumentPicker {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                                              initWithDocumentTypes:@[@"public.image", @"public.png",
                                                                      @"public.jpeg", @"public.heic",
                                                                      @"public.tiff", @"public.webp"]
                                                             inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)ss16_fullscreenPreview {
    if (![SS16Preferences.sharedInstance hasValidLayers]) {
        [self ss16_showMessage:@"还没有生成分层壁纸，请先完成选图与分层"];
        return;
    }
    [self.previewView stopMotion];
    UIViewController *vc = [[UIViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    SS16ParallaxView *full = [[SS16ParallaxView alloc] initWithFrame:vc.view.bounds];
    full.previewMode = YES;
    full.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [vc.view addSubview:full];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                         action:@selector(ss16_closeFullscreenPreview)];
    [vc.view addGestureRecognizer:tap];
    self.fullscreenPreviewView = full;
    [self presentViewController:vc animated:YES completion:^{
        [full reloadLayers];
        [full startMotion];
    }];
}

- (void)ss16_closeFullscreenPreview {
    [self.fullscreenPreviewView stopMotion];
    self.fullscreenPreviewView = nil;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)ss16_apply {
    SS16Preferences *prefs = SS16Preferences.sharedInstance;
    if (![prefs hasValidLayers]) {
        [self ss16_showMessage:@"还没有生成分层壁纸，请先完成选图与分层"];
        return;
    }
    // Capture the original system lock wallpaper before applying for the first time.
    [SS16Preferences backupSystemWallpaperIfNeeded];
    prefs.enabled = YES;
    [prefs save];
    [self ss16_showMessage:@"已应用。按「应用目标」在锁屏或桌面倾斜手机查看 3D 空间视差；若未立即变化，请锁屏一次或 respring。"];
}

- (void)ss16_tryRespring {
    const char *path = "/var/jb/usr/bin/killall";
    if (access(path, X_OK) != 0) path = "/usr/bin/killall";
    if (access(path, X_OK) != 0) return;
    char *argv[] = { (char *)path, "-9", "SpringBoard", NULL };
    pid_t pid = 0;
    if (posix_spawn(&pid, path, NULL, NULL, argv, environ) == 0) {
        int status = 0;
        waitpid(pid, &status, 0);
    }
}

- (void)ss16_restoreWallpaper {
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"还原系统壁纸"
                                                                    message:@"将清除本插件生成的分层与设置，恢复系统锁屏与桌面壁纸并重启 SpringBoard。确定继续？"
                                                             preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [confirm addAction:[UIAlertAction actionWithTitle:@"还原" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        BOOL restored = [SS16Preferences restoreSystemWallpaper];
        [SS16Preferences clearGeneratedAssets];
        [weakSelf ss16_prefsChanged];
        [weakSelf ss16_updateStatus:restored ? @"已还原系统壁纸并清除分层" : @"已清除分层，锁屏恢复系统默认壁纸"];
        [weakSelf ss16_tryRespring];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

#pragma mark - PHPickerViewControllerDelegate

- (void)picker:(PHPickerViewController *)picker
didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    PHPickerResult *result = results.firstObject;
    if (!result) return;
    __weak typeof(self) weakSelf = self;
    [self ss16_loadImageFromPickerResult:result
                              completion:^(UIImage *image, NSString *errorText) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!image) {
                NSString *detail = errorText ?: @"读取照片失败";
                [weakSelf ss16_updateStatus:[detail stringByAppendingString:@"；请改用「1B 从剪贴板导入」或「1C 从文件导入」"]];
                return;
            }
            weakSelf.sourceImage = image;
            [weakSelf ss16_updateStatus:@"已选照片：点 2A 自动分割，或 2B / 2C 导入前景与深度图"];
        });
    }];
}

- (void)ss16_loadImageFromPickerResult:(PHPickerResult *)result
                            completion:(void (^)(UIImage * _Nullable image, NSString * _Nullable errorText))completion {
    // Preferred path: read the original asset directly through Photos framework.
    // This avoids NSItemProvider XPC data loading, which can fail on jailbroken iOS 16.
    NSString *identifier = result.assetIdentifier;
    if (identifier.length > 0) {
        PHFetchResult<PHAsset *> *fetched = [PHAsset fetchAssetsWithLocalIdentifiers:@[identifier] options:nil];
        PHAsset *asset = fetched.firstObject;
        if (asset) {
            PHImageRequestOptions *options = [[PHImageRequestOptions alloc] init];
            options.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat;
            options.resizeMode = PHImageRequestOptionsResizeModeNone;
            options.version = PHImageRequestOptionsVersionCurrent;
            options.networkAccessAllowed = NO;
            [[PHImageManager defaultManager] requestImageDataAndOrientationForAsset:asset
                                                                           options:options
                                                                     resultHandler:^(NSData * _Nullable imageData,
                                                                                     NSString * _Nullable dataUTI,
                                                                                     CGImagePropertyOrientation orientation,
                                                                                     NSDictionary * _Nullable info) {
                UIImage *image = imageData ? [UIImage imageWithData:imageData] : nil;
                if (image) {
                    completion([self ss16_normalizedImage:image], nil);
                    return;
                }
                NSError *assetError = info[PHImageErrorKey];
                [self ss16_loadImageFromProvider:result.itemProvider
                                      completion:^(UIImage * _Nullable providerImage, NSString * _Nullable providerError) {
                    if (providerImage) {
                        completion(providerImage, nil);
                    } else {
                        NSString *detail = assetError.localizedDescription ?: providerError;
                        completion(nil, detail ? [@"读取照片失败：" stringByAppendingString:detail]
                                               : @"读取照片失败，请检查「设置 → 隐私 → 照片」权限");
                    }
                }];
            }];
            return;
        }
    }
    [self ss16_loadImageFromProvider:result.itemProvider completion:completion];
}

- (UIImage *)ss16_normalizedImage:(UIImage *)image {
    if (!image) return nil;
    // Downscale overly large photos before any processing: decoding 4000px+
    // HEIC/JPEG on a jailbroken iPhone 16.2 can fail or produce blank pixels.
    CGFloat maxSide = MAX(image.size.width * image.scale, image.size.height * image.scale);
    CGFloat k = maxSide > 2048.0 ? (2048.0 / maxSide) : 1.0;
    BOOL needOrientation = (image.imageOrientation != UIImageOrientationUp);
    if (!needOrientation && k >= 0.999) return image;
    CGSize outSize = CGSizeMake(MAX(1.0, round(image.size.width * k)),
                                MAX(1.0, round(image.size.height * k)));
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:outSize format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [image drawInRect:CGRectMake(0, 0, outSize.width, outSize.height)];
    }];
}

- (void)ss16_loadImageFromProvider:(NSItemProvider *)provider
                        completion:(void (^)(UIImage * _Nullable image, NSString * _Nullable errorText))completion {
    NSString *preferredType = @"public.image";
    for (NSString *type in provider.registeredTypeIdentifiers ?: @[]) {
        if (![type isEqualToString:@"public.image"] &&
            [type containsString:@"image"] &&
            [provider hasItemConformingToTypeIdentifier:type]) {
            preferredType = type;
            break;
        }
    }
    NSArray<NSString *> *candidates = [preferredType isEqualToString:@"public.image"]
        ? @[@"public.image"] : @[preferredType, @"public.image"];

    [self ss16_loadImageFromProvider:provider
                          candidates:candidates
                               index:0
                           lastError:nil
                          completion:completion];
}

- (void)ss16_loadImageFromProvider:(NSItemProvider *)provider
                        candidates:(NSArray<NSString *> *)types
                             index:(NSInteger)index
                         lastError:(NSString * _Nullable)lastError
                        completion:(void (^)(UIImage * _Nullable image, NSString * _Nullable errorText))completion {
    if (index >= (NSInteger)types.count) {
        if ([provider canLoadObjectOfClass:[UIImage class]]) {
            __weak typeof(self) weakSelf = self;
            [provider loadObjectOfClass:[UIImage class]
                      completionHandler:^(id<NSItemProviderReading> object, NSError *error) {
                if ([object isKindOfClass:[UIImage class]]) {
                    completion([weakSelf ss16_normalizedImage:(UIImage *)object], nil);
                } else {
                    NSString *detail = error.localizedDescription ?: lastError;
                    completion(nil, detail ? [@"读取照片失败：" stringByAppendingString:detail] : @"读取照片失败，请换一张");
                }
            }];
        } else {
            completion(nil, lastError ? [@"读取照片失败：" stringByAppendingString:lastError] : @"照片类型不支持读取");
        }
        return;
    }

    NSString *type = types[index];
    __weak typeof(self) weakSelf = self;
    [provider loadDataRepresentationForTypeIdentifier:type
                                    completionHandler:^(NSData *data, NSError *error) {
        UIImage *image = data ? [UIImage imageWithData:data] : nil;
        if (image) {
            completion([weakSelf ss16_normalizedImage:image], nil);
        } else {
            [weakSelf ss16_loadImageFromProvider:provider
                                      candidates:types
                                           index:index + 1
                                       lastError:error.localizedDescription ?: lastError
                                      completion:completion];
        }
    }];
}

#pragma mark - UIDocumentPickerDelegate

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    UIImage *image = [UIImage imageWithData:data];
    if (!image) {
        [self ss16_updateStatus:@"无法读取所选图片"];
        return;
    }
    image = [self ss16_normalizedImage:image];
    if (self.pendingType == SS16PendingAssetTypeNone) {
        self.sourceImage = image;
        [self ss16_updateStatus:@"已导入底图：点 2A 自动分割，或 2B / 2C 导入前景与深度图"];
        return;
    }
    if (self.pendingType == SS16PendingAssetTypeManualForeground) {
        self.manualForeground = image;
        [self ss16_updateStatus:@"已选前景图，现在点「B. 选择背景图」自动合成并应用（不透明前景会自动抠出主体）"];
        return;
    }
    if (self.pendingType == SS16PendingAssetTypeManualBackground) {
        self.manualBackground = image;
        if (!self.manualForeground) {
            [self ss16_updateStatus:@"已选背景图，请先点「选择前景图（透明 PNG 优先）」"];
            return;
        }
        [self ss16_updateStatus:@"正在合成手动双层壁纸…"];
        __weak typeof(self) weakSelf = self;
        [SS16DepthProcessor generateLayersFromBackground:image
                                              foreground:self.manualForeground
                                              completion:^(BOOL success, NSString *message) {
            [weakSelf ss16_updateStatus:message ?: (success ? @"合成成功" : @"合成失败")];
            [weakSelf.previewView reloadLayers];
            if (success) [weakSelf.previewView startMotion];
        }];
        return;
    }
    if (self.pendingType == SS16PendingAssetTypeForeground) {
        self.pendingForeground = image;
        if (!self.sourceImage) {
            [self ss16_updateStatus:@"已导入前景 PNG，现在请点「1B / 1C」导入底图"];
            return;
        }
        [self ss16_updateStatus:@"正在合成前景分层…"];
        __weak typeof(self) weakSelf = self;
        [SS16DepthProcessor generateLayersFromImage:self.sourceImage
                                     foregroundPNG:image
                                         completion:^(BOOL success, NSString *message) {
            [weakSelf ss16_updateStatus:message ?: (success ? @"生成成功" : @"生成失败")];
            [weakSelf.previewView reloadLayers];
        }];
    } else if (self.pendingType == SS16PendingAssetTypeDepth) {
        self.pendingDepth = image;
        if (!self.sourceImage) {
            [self ss16_updateStatus:@"已导入深度图，现在请点「1B / 1C」导入底图"];
            return;
        }
        [self ss16_updateStatus:@"正在合成 3 层深度视差…"];
        __weak typeof(self) weakSelf = self;
        [SS16DepthProcessor generateLayersFromImage:self.sourceImage
                                         depthImage:image
                                         completion:^(BOOL success, NSString *message) {
            [weakSelf ss16_updateStatus:message ?: (success ? @"生成成功" : @"生成失败")];
            [weakSelf.previewView reloadLayers];
        }];
    }
}

#pragma mark - Feedback

- (void)ss16_updateStatus:(NSString *)text {
    self.statusLabel.text = text;
    [self ss16_prefsChanged];
    self.statusLabel.text = text;
}

- (void)ss16_showMessage:(NSString *)text {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"SpatialScene16"
                                                                   message:text
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

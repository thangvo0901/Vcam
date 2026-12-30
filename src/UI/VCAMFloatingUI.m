#import "VCAMFloatingUI.h"
#import "VCAMConfig.h"
#import "VCAMSessionState.h"
#import "VCAMWebServer.h"
#import <UIKit/UIKit.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#pragma mark - Pass-Through Overlay Window (iOS 15 - 26 Multi-Scene Safe)

@interface VCAMOverlayWindow : UIWindow
@property (nonatomic, weak) UIView *interactiveButtonView;
@end

@implementation VCAMOverlayWindow

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.rootViewController.presentedViewController != nil) {
        return [super pointInside:point withEvent:event];
    }
    UIView *btn = self.interactiveButtonView;
    if (btn && !btn.hidden && btn.alpha > 0.05) {
        CGPoint converted = [self convertPoint:point toView:btn];
        // Slightly expand touch hit area by 6pt on each side for effortless tapping & dragging
        if (CGRectContainsPoint(CGRectInset(btn.bounds, -6.0, -6.0), converted)) {
            return YES;
        }
    }
    return NO;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.rootViewController.presentedViewController != nil) {
        return [super hitTest:point withEvent:event];
    }
    UIView *btn = self.interactiveButtonView;
    if (btn && !btn.hidden && btn.alpha > 0.05) {
        CGPoint converted = [self convertPoint:point toView:btn];
        if (CGRectContainsPoint(CGRectInset(btn.bounds, -6.0, -6.0), converted)) {
            return btn;
        }
    }
    return nil; // Pass through all other touches to host app
}

@end

#pragma mark - Native UIKit Control Panel Sheet (VI / EN)

@interface VCAMControlPanelViewController : UITableViewController <PHPickerViewControllerDelegate>
@property (nonatomic, copy, nullable) void (^onDismissBlock)(void);
@end

@implementation VCAMControlPanelViewController {
    BOOL _pickingVideo;
    NSTimer *_statusRefreshTimer;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self configureNavigationBar];
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleConfigUpdate:)
                                                 name:VCAMConfigDidChangeNotification
                                               object:nil];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleConfigUpdate:)
                                                 name:VCAMWebServerStateDidChangeNotification
                                               object:nil];

    _statusRefreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                           target:self
                                                         selector:@selector(refreshLiveStatusSection)
                                                         userInfo:nil
                                                          repeats:YES];
}

- (void)dealloc {
    [_statusRefreshTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || self.navigationController.isBeingDismissed) {
        if (self.onDismissBlock) {
            self.onDismissBlock();
        }
    }
}

- (void)configureNavigationBar {
    self.title = VCAMLoc(@"app_title");

    NSString *langBtnTitle = ([VCAMConfig shared].language == VCAMLanguageVietnamese) ? @"VI → EN" : @"EN → VI";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:langBtnTitle
                                                                             style:UIBarButtonItemStylePlain
                                                                            target:self
                                                                            action:@selector(toggleLanguage)];

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:VCAMLoc(@"close")
                                                                              style:UIBarButtonItemStyleDone
                                                                             target:self
                                                                             action:@selector(dismissSelf)];
}

- (void)handleConfigUpdate:(NSNotification *)note {
    [self configureNavigationBar];
    [self.tableView reloadData];
}

- (void)refreshLiveStatusSection {
    if (self.tableView.window && self.tableView.numberOfSections > 0) {
        [UIView performWithoutAnimation:^{
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationNone];
        }];
    }
}

- (void)toggleLanguage {
    VCAMConfig *cfg = [VCAMConfig shared];
    cfg.language = (cfg.language == VCAMLanguageVietnamese) ? VCAMLanguageEnglish : VCAMLanguageVietnamese;
}

- (void)dismissSelf {
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.onDismissBlock) {
            self.onDismissBlock();
        }
    }];
}

#pragma mark - Table Data Source

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 4;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 3; // Enable switch, Live status, Current source
        case 1: return 4; // Pick Video, Pick Image, Stream URL, Clear Source
        case 2: return 3; // Scale, Rotation, Mirror
        case 3: return [VCAMConfig shared].webServerEnabled ? 2 : 1; // LAN Web Server switch + URL row
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return VCAMLoc(@"status_section");
        case 1: return VCAMLoc(@"source_section");
        case 2: return VCAMLoc(@"transform_section");
        case 3: return VCAMLoc(@"web_section");
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return VCAMLoc(@"float_hint");
    }
    if (section == 3) {
        return VCAMLoc(@"web_hint");
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    VCAMConfig *cfg = [VCAMConfig shared];
    VCAMSessionState *state = [VCAMSessionState shared];

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = VCAMLoc(@"enable_vcam");
            cell.imageView.image = [UIImage systemImageNamed:(cfg.isEffectivelyActive ? @"video.fill" : @"video.slash.fill")];
            cell.imageView.tintColor = cfg.isEffectivelyActive ? [UIColor systemGreenColor] : [UIColor secondaryLabelColor];

            UISwitch *sw = [[UISwitch alloc] init];
            sw.on = cfg.enabled;
            [sw addTarget:self action:@selector(onEnableSwitchChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            return cell;
        }
        if (indexPath.row == 1) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;

            NSString *statusText = cfg.isEffectivelyActive ? VCAMLoc(@"state_active")
                                 : (cfg.enabled ? VCAMLoc(@"state_standby") : VCAMLoc(@"state_disabled"));
            NSString *camText = VCAMLoc(@"camera_unknown");
            if (state.cameraPosition == AVCaptureDevicePositionFront) {
                camText = VCAMLoc(@"camera_front");
            } else if (state.cameraPosition == AVCaptureDevicePositionBack) {
                camText = VCAMLoc(@"camera_back");
            }

            cell.textLabel.text = [NSString stringWithFormat:@"%@ • %@", statusText, camText];
            cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];

            CGSize res = state.targetResolution;
            NSString *resText = (res.width > 0 && res.height > 0)
                ? [NSString stringWithFormat:@"%.0f×%.0f (%@)", res.width, res.height, [VCAMSessionState stringForPixelFormat:state.targetPixelFormat]]
                : @"—";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@: %@", VCAMLoc(@"resolution_label"), resText];
            cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

            cell.imageView.image = [UIImage systemImageNamed:@"circle.fill"];
            cell.imageView.tintColor = cfg.isEffectivelyActive ? [UIColor systemGreenColor]
                                     : (cfg.enabled ? [UIColor systemOrangeColor] : [UIColor systemGrayColor]);
            return cell;
        }
        if (indexPath.row == 2) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = VCAMLoc(@"source_label");

            NSString *desc = VCAMLoc(@"source_none");
            switch (cfg.sourceType) {
                case VCAMSourceTypeVideo:
                    desc = [NSString stringWithFormat:@"%@ (%@)", VCAMLoc(@"source_video"), cfg.mediaPath.lastPathComponent ?: @""];
                    break;
                case VCAMSourceTypeImage:
                    desc = [NSString stringWithFormat:@"%@ (%@)", VCAMLoc(@"source_image"), cfg.mediaPath.lastPathComponent ?: @""];
                    break;
                case VCAMSourceTypeStreamURL:
                    desc = [NSString stringWithFormat:@"%@ (%@)", VCAMLoc(@"source_stream"), cfg.streamURLString ?: @""];
                    break;
                case VCAMSourceTypeNone:
                default:
                    break;
            }
            cell.detailTextLabel.text = desc;
            cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
            cell.detailTextLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
            return cell;
        }
    }

    if (indexPath.section == 1) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        switch (indexPath.row) {
            case 0:
                cell.textLabel.text = VCAMLoc(@"pick_video");
                cell.imageView.image = [UIImage systemImageNamed:@"film"];
                cell.imageView.tintColor = [UIColor systemBlueColor];
                break;
            case 1:
                cell.textLabel.text = VCAMLoc(@"pick_image");
                cell.imageView.image = [UIImage systemImageNamed:@"photo"];
                cell.imageView.tintColor = [UIColor systemTealColor];
                break;
            case 2:
                cell.textLabel.text = VCAMLoc(@"enter_stream");
                cell.imageView.image = [UIImage systemImageNamed:@"dot.radiowaves.left.and.right"];
                cell.imageView.tintColor = [UIColor systemIndigoColor];
                break;
            case 3:
                cell.textLabel.text = VCAMLoc(@"clear_source");
                cell.textLabel.textColor = [UIColor systemRedColor];
                cell.imageView.image = [UIImage systemImageNamed:@"trash"];
                cell.imageView.tintColor = [UIColor systemRedColor];
                cell.accessoryType = UITableViewCellAccessoryNone;
                break;
            default:
                break;
        }
        return cell;
    }

    if (indexPath.section == 2) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        NSString *title = nil;
        NSArray<NSString *> *items = nil;
        NSInteger selected = 0;
        SEL action = NULL;

        if (indexPath.row == 0) {
            title = VCAMLoc(@"scale_mode");
            items = @[ VCAMLoc(@"scale_fill"), VCAMLoc(@"scale_fit"), VCAMLoc(@"scale_stretch") ];
            selected = cfg.scaleMode;
            action = @selector(onScaleModeChanged:);
        } else if (indexPath.row == 1) {
            title = VCAMLoc(@"rotation_mode");
            items = @[ VCAMLoc(@"rot_auto"), @"0°", @"90°", @"180°", @"270°" ];
            selected = cfg.rotationMode;
            action = @selector(onRotationModeChanged:);
        } else {
            title = VCAMLoc(@"mirror_mode");
            items = @[ VCAMLoc(@"mirror_auto"), VCAMLoc(@"mirror_off"), VCAMLoc(@"mirror_h"), VCAMLoc(@"mirror_v") ];
            selected = cfg.mirrorMode;
            action = @selector(onMirrorModeChanged:);
        }

        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = title;
        lbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        lbl.translatesAutoresizingMaskIntoConstraints = NO;

        UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
        seg.selectedSegmentIndex = (selected >= 0 && selected < (NSInteger)items.count) ? selected : 0;
        [seg addTarget:self action:action forControlEvents:UIControlEventValueChanged];
        seg.translatesAutoresizingMaskIntoConstraints = NO;

        [cell.contentView addSubview:lbl];
        [cell.contentView addSubview:seg];

        [NSLayoutConstraint activateConstraints:@[
            [lbl.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10],
            [lbl.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [lbl.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],

            [seg.topAnchor constraintEqualToAnchor:lbl.bottomAnchor constant:8],
            [seg.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [seg.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
            [seg.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10],
        ]];
        return cell;
    }

    // Section 3: PC Web Control (LAN)
    if (indexPath.row == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = VCAMLoc(@"web_enable");
        cell.imageView.image = [UIImage systemImageNamed:@"wifi"];
        cell.imageView.tintColor = [VCAMWebServer shared].isRunning ? [UIColor systemGreenColor] : [UIColor systemBlueColor];

        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = cfg.webServerEnabled;
        [sw addTarget:self action:@selector(onWebServerSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    NSString *urlStr = [VCAMWebServer shared].serverURLString;
    cell.textLabel.text = VCAMLoc(@"web_address");
    cell.detailTextLabel.text = urlStr ?: VCAMLoc(@"web_not_connected");
    cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:14 weight:UIFontWeightSemibold];
    cell.detailTextLabel.textColor = urlStr ? [UIColor systemBlueColor] : [UIColor systemOrangeColor];
    cell.imageView.image = [UIImage systemImageNamed:@"doc.on.doc"];
    cell.imageView.tintColor = [UIColor systemBlueColor];
    cell.selectionStyle = urlStr ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    return cell;
}

#pragma mark - Table Delegate & Actions

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 3 && indexPath.row == 1) {
        NSString *urlStr = [VCAMWebServer shared].serverURLString;
        if (urlStr.length > 0) {
            [UIPasteboard generalPasteboard].string = urlStr;
            UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [haptic impactOccurred];
            UIAlertController *copied = [UIAlertController alertControllerWithTitle:VCAMLoc(@"web_copied")
                                                                            message:urlStr
                                                                     preferredStyle:UIAlertControllerStyleAlert];
            [copied addAction:[UIAlertAction actionWithTitle:VCAMLoc(@"ok") style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:copied animated:YES completion:nil];
        }
        return;
    }
    if (indexPath.section != 1) return;

    switch (indexPath.row) {
        case 0:
            [self presentMediaPickerForVideo:YES];
            break;
        case 1:
            [self presentMediaPickerForVideo:NO];
            break;
        case 2:
            [self presentStreamURLPrompt];
            break;
        case 3:
            [[VCAMConfig shared] clearSource];
            break;
        default:
            break;
    }
}

- (void)onEnableSwitchChanged:(UISwitch *)sender {
    [VCAMConfig shared].enabled = sender.on;
}

- (void)onScaleModeChanged:(UISegmentedControl *)sender {
    [VCAMConfig shared].scaleMode = (VCAMScaleMode)sender.selectedSegmentIndex;
}

- (void)onRotationModeChanged:(UISegmentedControl *)sender {
    [VCAMConfig shared].rotationMode = (VCAMRotationMode)sender.selectedSegmentIndex;
}

- (void)onMirrorModeChanged:(UISegmentedControl *)sender {
    [VCAMConfig shared].mirrorMode = (VCAMMirrorMode)sender.selectedSegmentIndex;
}

- (void)onWebServerSwitchChanged:(UISwitch *)sender {
    [VCAMConfig shared].webServerEnabled = sender.on;
    [[VCAMWebServer shared] syncWithConfig];
}

#pragma mark - Media Picking (PHPickerViewController - Zero Permission Crashes on iOS 15-26)

- (void)presentMediaPickerForVideo:(BOOL)isVideo {
    _pickingVideo = isVideo;
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.selectionLimit = 1;
    config.filter = isVideo ? [PHPickerFilter videosFilter] : [PHPickerFilter imagesFilter];
    config.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;

    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];

    PHPickerResult *result = results.firstObject;
    if (!result) return;

    NSItemProvider *provider = result.itemProvider;
    __weak typeof(self) weakSelf = self;

    if (_pickingVideo) {
        NSString *typeId = UTTypeMovie.identifier;
        if (![provider hasItemConformingToTypeIdentifier:typeId]) {
            typeId = UTTypeVideo.identifier;
        }
        [provider loadFileRepresentationForTypeIdentifier:typeId completionHandler:^(NSURL *url, NSError *error) {
            if (url && !error) {
                NSError *importErr = nil;
                BOOL ok = [[VCAMConfig shared] importVideoFromURL:url error:&importErr];
                if (!ok) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [weakSelf showErrorAlert:importErr.localizedDescription ?: VCAMLoc(@"import_error_msg")];
                    });
                }
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf showErrorAlert:error.localizedDescription ?: VCAMLoc(@"import_error_msg")];
                });
            }
        }];
    } else {
        NSString *typeId = UTTypeImage.identifier;
        [provider loadFileRepresentationForTypeIdentifier:typeId completionHandler:^(NSURL *url, NSError *error) {
            if (url && !error) {
                NSError *importErr = nil;
                BOOL ok = [[VCAMConfig shared] importImageFromURL:url error:&importErr];
                if (!ok) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [weakSelf showErrorAlert:importErr.localizedDescription ?: VCAMLoc(@"import_error_msg")];
                    });
                }
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf showErrorAlert:error.localizedDescription ?: VCAMLoc(@"import_error_msg")];
                });
            }
        }];
    }
}

- (void)presentStreamURLPrompt {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:VCAMLoc(@"stream_title")
                                                                   message:VCAMLoc(@"stream_message")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = VCAMLoc(@"stream_placeholder");
        tf.text = [VCAMConfig shared].streamURLString ?: @"";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    [alert addAction:[UIAlertAction actionWithTitle:VCAMLoc(@"cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:VCAMLoc(@"confirm") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *text = alert.textFields.firstObject.text ?: @"";
        if (![[VCAMConfig shared] setActiveStreamURLString:text]) {
            [weakSelf showErrorAlert:VCAMLoc(@"stream_invalid")];
        }
    }]];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showErrorAlert:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:VCAMLoc(@"import_error_title")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:VCAMLoc(@"ok") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - Floating Camera Button Controller (Free Drag, Tap to Open, Long-Press Quick Toggle)

@interface VCAMFloatingController : NSObject <UIAdaptivePresentationControllerDelegate, UIGestureRecognizerDelegate>
@property (class, readonly, strong) VCAMFloatingController *shared;
- (void)start;
@end

@implementation VCAMFloatingController {
    VCAMOverlayWindow *_overlayWindow;
    UIViewController *_overlayRootVC;
    UIView *_floatingPill;
    UIImageView *_iconView;
    UIView *_statusDot;
    UILabel *_toastLabel;
    NSTimer *_idleDimTimer;
    BOOL _started;
    BOOL _panelOpen;
    __weak UIWindow *_previousKeyWindow;
}

+ (instancetype)shared {
    static VCAMFloatingController *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCAMFloatingController alloc] init];
    });
    return instance;
}

- (void)start {
    if (_started) return;
    _started = YES;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleSceneActivated:)
                                                 name:UISceneDidActivateNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleAppActivated:)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleConfigDidChange:)
                                                 name:VCAMConfigDidChangeNotification
                                               object:nil];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self ensureOverlayAttached];
    });
}

- (void)handleSceneActivated:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self ensureOverlayAttached];
    });
}

- (void)handleAppActivated:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self ensureOverlayAttached];
    });
}

- (void)handleConfigDidChange:(NSNotification *)note {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updatePillAppearance];
    });
}

- (nullable UIWindowScene *)activeWindowScene {
    UIWindowScene *fallback = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.activationState == UISceneActivationStateForegroundActive) {
            return ws;
        }
        if (!fallback && ws.activationState == UISceneActivationStateForegroundInactive) {
            fallback = ws;
        }
    }
    return fallback;
}

- (void)ensureOverlayAttached {
    UIWindowScene *scene = [self activeWindowScene];
    if (!scene) return;

    CGRect sceneBounds = scene.coordinateSpace.bounds;
    if (CGRectIsEmpty(sceneBounds)) {
        sceneBounds = CGRectMake(0, 0, 375, 667);
    }

    if (!_overlayWindow) {
        _overlayWindow = [[VCAMOverlayWindow alloc] initWithWindowScene:scene];
        _overlayWindow.frame = sceneBounds;
        _overlayWindow.windowLevel = UIWindowLevelAlert + 50.0;
        _overlayWindow.backgroundColor = [UIColor clearColor];
        _overlayWindow.opaque = NO;

        _overlayRootVC = [[UIViewController alloc] init];
        _overlayRootVC.view.frame = _overlayWindow.bounds;
        _overlayRootVC.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _overlayRootVC.view.backgroundColor = [UIColor clearColor];
        _overlayWindow.rootViewController = _overlayRootVC;

        [self buildFloatingPillInView:_overlayRootVC.view];
        _overlayWindow.interactiveButtonView = _floatingPill;
        _overlayWindow.hidden = NO;
    } else {
        if (_overlayWindow.windowScene != scene) {
            _overlayWindow.windowScene = scene;
        }
        if (!CGRectEqualToRect(_overlayWindow.frame, sceneBounds)) {
            _overlayWindow.frame = sceneBounds;
        }
        _overlayWindow.hidden = NO;
        [self clampFloatingPillToContainer];
    }

    [self updatePillAppearance];
    [[VCAMSessionState shared] refreshInterfaceOrientationOnMainThread];
}

- (void)buildFloatingPillInView:(UIView *)container {
    CGFloat size = 48.0;
    CGRect bounds = container.bounds;
    CGPoint saved = [VCAMConfig shared].floatingButtonPosition;

    CGPoint startCenter;
    if (saved.x >= 0.0 && saved.y >= 0.0) {
        startCenter = saved;
    } else {
        startCenter = CGPointMake(MAX(32.0, bounds.size.width - size * 0.5 - 12.0),
                                  MAX(120.0, bounds.size.height * 0.35));
    }

    _floatingPill = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size, size)];
    _floatingPill.center = startCenter;
    _floatingPill.userInteractionEnabled = YES;
    _floatingPill.layer.cornerRadius = size * 0.5;
    _floatingPill.layer.borderWidth = 1.25;
    _floatingPill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    _floatingPill.layer.shadowColor = [UIColor blackColor].CGColor;
    _floatingPill.layer.shadowOpacity = 0.4;
    _floatingPill.layer.shadowRadius = 6.0;
    _floatingPill.layer.shadowOffset = CGSizeMake(0, 2);

    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    blur.frame = _floatingPill.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    blur.layer.cornerRadius = size * 0.5;
    blur.clipsToBounds = YES;
    blur.userInteractionEnabled = NO;
    [_floatingPill addSubview:blur];

    _iconView = [[UIImageView alloc] initWithFrame:CGRectInset(_floatingPill.bounds, 12, 12)];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.tintColor = [UIColor whiteColor];
    _iconView.userInteractionEnabled = NO;
    [_floatingPill addSubview:_iconView];

    _statusDot = [[UIView alloc] initWithFrame:CGRectMake(size - 12, 3, 10, 10)];
    _statusDot.layer.cornerRadius = 5.0;
    _statusDot.layer.borderWidth = 1.5;
    _statusDot.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.65].CGColor;
    _statusDot.userInteractionEnabled = NO;
    [_floatingPill addSubview:_statusDot];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handlePillTap:)];
    tap.numberOfTapsRequired = 1;
    tap.delegate = self;

    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handlePillLongPress:)];
    longPress.minimumPressDuration = 0.35;
    longPress.delegate = self;

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePillPan:)];
    pan.maximumNumberOfTouches = 1;
    pan.delegate = self;

    // Ensure dragging or long-pressing never accidentally triggers a tap
    [tap requireGestureRecognizerToFail:pan];
    [tap requireGestureRecognizerToFail:longPress];

    [_floatingPill addGestureRecognizer:tap];
    [_floatingPill addGestureRecognizer:longPress];
    [_floatingPill addGestureRecognizer:pan];

    [container addSubview:_floatingPill];
    [self clampFloatingPillToContainer];
    [self scheduleIdleDim];
}

- (void)clampFloatingPillToContainer {
    UIView *container = _overlayRootVC.view;
    if (!container || !_floatingPill) return;

    UIEdgeInsets safe = container.safeAreaInsets;
    CGFloat halfW = _floatingPill.bounds.size.width * 0.5;
    CGFloat halfH = _floatingPill.bounds.size.height * 0.5;
    CGFloat minX = safe.left + halfW + 6.0;
    CGFloat maxX = MAX(minX, container.bounds.size.width - safe.right - halfW - 6.0);
    CGFloat minY = safe.top + halfH + 6.0;
    CGFloat maxY = MAX(minY, container.bounds.size.height - safe.bottom - halfH - 6.0);

    CGPoint c = _floatingPill.center;
    c.x = MIN(MAX(c.x, minX), maxX);
    c.y = MIN(MAX(c.y, minY), maxY);
    _floatingPill.center = c;
}

- (void)updatePillAppearance {
    if (!_floatingPill) return;
    VCAMConfig *cfg = [VCAMConfig shared];
    _floatingPill.hidden = NO;

    if (cfg.isEffectivelyActive) {
        NSString *sym = (cfg.sourceType == VCAMSourceTypeStreamURL) ? @"dot.radiowaves.left.and.right" : @"video.fill";
        _iconView.image = [UIImage systemImageNamed:sym];
        _iconView.tintColor = [UIColor whiteColor];
        _statusDot.backgroundColor = [UIColor systemGreenColor];
    } else if (cfg.enabled) {
        _iconView.image = [UIImage systemImageNamed:@"video.badge.exclamationmark"];
        _iconView.tintColor = [UIColor systemOrangeColor];
        _statusDot.backgroundColor = [UIColor systemOrangeColor];
    } else {
        _iconView.image = [UIImage systemImageNamed:@"video.slash.fill"];
        _iconView.tintColor = [UIColor colorWithWhite:0.9 alpha:1.0];
        _statusDot.backgroundColor = [UIColor systemGrayColor];
    }
}

- (void)scheduleIdleDim {
    [_idleDimTimer invalidate];
    _floatingPill.alpha = 1.0;
    __weak typeof(self) weakSelf = self;
    _idleDimTimer = [NSTimer scheduledTimerWithTimeInterval:3.5 repeats:NO block:^(NSTimer *timer) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_panelOpen) return;
        [UIView animateWithDuration:0.35 animations:^{
            s->_floatingPill.alpha = 0.55;
        }];
    }];
}

#pragma mark - Gestures & Panel Presentation

- (void)handlePillTap:(UITapGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateEnded) return;
    [self scheduleIdleDim];
    [self openControlPanel];
}

- (void)handlePillLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];

    VCAMConfig *cfg = [VCAMConfig shared];
    cfg.enabled = !cfg.enabled;
    [self scheduleIdleDim];
    [self showBriefToast:(cfg.enabled ? VCAMLoc(@"quick_toggled_on") : VCAMLoc(@"quick_toggled_off"))];
}

- (void)handlePillPan:(UIPanGestureRecognizer *)gr {
    UIView *container = _overlayRootVC.view;
    if (!container) return;

    if (gr.state == UIGestureRecognizerStateBegan) {
        [_idleDimTimer invalidate];
        _floatingPill.alpha = 1.0;
    }

    CGPoint delta = [gr translationInView:container];
    _floatingPill.center = CGPointMake(_floatingPill.center.x + delta.x, _floatingPill.center.y + delta.y);
    [gr setTranslation:CGPointZero inView:container];
    [self clampFloatingPillToContainer];

    if (gr.state == UIGestureRecognizerStateEnded || gr.state == UIGestureRecognizerStateCancelled) {
        // Persist user's chosen position freely anywhere on screen
        [VCAMConfig shared].floatingButtonPosition = _floatingPill.center;
        [self scheduleIdleDim];
    }
}

- (void)restorePreviousKeyWindow {
    _panelOpen = NO;
    UIWindow *prev = _previousKeyWindow;
    _previousKeyWindow = nil;
    if (prev && prev != _overlayWindow) {
        [prev makeKeyWindow];
    }
    [self scheduleIdleDim];
}

- (void)openControlPanel {
    if (_panelOpen || !_overlayRootVC) return;
    _panelOpen = YES;
    [_idleDimTimer invalidate];
    _floatingPill.alpha = 1.0;

    // Remember host app key window & temporarily make overlay window key for sheet + keyboard input
    UIWindowScene *scene = _overlayWindow.windowScene;
    for (UIWindow *w in scene.windows) {
        if (w.isKeyWindow && w != _overlayWindow) {
            _previousKeyWindow = w;
            break;
        }
    }
    [_overlayWindow makeKeyAndVisible];

    VCAMControlPanelViewController *panel = [[VCAMControlPanelViewController alloc] init];
    __weak typeof(self) weakSelf = self;
    panel.onDismissBlock = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s restorePreviousKeyWindow];
    };

    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:panel];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.presentationController.delegate = self;
    if ([nav respondsToSelector:@selector(sheetPresentationController)]) {
        UISheetPresentationController *sheet = nav.sheetPresentationController;
        if (sheet) {
            sheet.detents = @[
                [UISheetPresentationControllerDetent mediumDetent],
                [UISheetPresentationControllerDetent largeDetent],
            ];
            sheet.prefersGrabberVisible = YES;
            sheet.preferredCornerRadius = 20.0;
        }
    }

    [_overlayRootVC presentViewController:nav animated:YES completion:nil];
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
    [self restorePreviousKeyWindow];
}

- (void)showBriefToast:(NSString *)text {
    UIView *container = _overlayRootVC.view;
    if (!container) return;

    [_toastLabel removeFromSuperview];
    UILabel *toast = [[UILabel alloc] init];
    toast.text = [NSString stringWithFormat:@"  %@  ", text];
    toast.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    toast.textColor = [UIColor whiteColor];
    toast.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.86];
    toast.textAlignment = NSTextAlignmentCenter;
    toast.layer.cornerRadius = 14.0;
    toast.clipsToBounds = YES;
    toast.userInteractionEnabled = NO;
    toast.alpha = 0.0;

    [toast sizeToFit];
    CGRect f = toast.frame;
    f.size.width += 18.0;
    f.size.height = 30.0;
    f.origin.x = (container.bounds.size.width - f.size.width) * 0.5;
    f.origin.y = container.safeAreaInsets.top + 16.0;
    toast.frame = f;

    [container addSubview:toast];
    _toastLabel = toast;

    [UIView animateWithDuration:0.2 animations:^{
        toast.alpha = 1.0;
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.3 delay:1.2 options:0 animations:^{
            toast.alpha = 0.0;
        } completion:^(BOOL done) {
            [toast removeFromSuperview];
        }];
    }];
}

@end

#ifdef __cplusplus
extern "C" {
#endif

void VCAMInitFloatingUI(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[VCAMFloatingController shared] start];
    });
}

#ifdef __cplusplus
}
#endif

#import "VCAMFloatingUI.h"
#import "VCAMConfig.h"
#import "VCAMSessionState.h"
#import "VCAMWebServer.h"
#import "VCAMCloudSync.h"
#import <UIKit/UIKit.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <math.h>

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
        if (CGRectContainsPoint(CGRectInset(btn.bounds, -8.0, -8.0), converted)) {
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
        if (CGRectContainsPoint(CGRectInset(btn.bounds, -8.0, -8.0), converted)) {
            return btn;
        }
    }
    return nil;
}

@end

#pragma mark - Direct-Touch Draggable Floating Button (Zero Gesture Contention)

@interface VCAMDraggableButton : UIView
@property (nonatomic, strong, readonly) UIImageView *iconView;
@property (nonatomic, strong, readonly) UIView *statusDot;
@property (nonatomic, copy, nullable) void (^onTap)(void);
@property (nonatomic, copy, nullable) void (^onLongPress)(void);
@property (nonatomic, copy, nullable) void (^onDragEnded)(CGPoint finalCenter);
@property (nonatomic, copy, nullable) void (^onInteractionBegan)(void);
- (void)clampToSuperviewSafeArea;
@end

@implementation VCAMDraggableButton {
    CGPoint _touchStartInSuperview;
    CGPoint _centerAtTouchStart;
    BOOL _hasMoved;
    BOOL _didTriggerLongPress;
    NSTimer *_longPressTimer;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        CGFloat size = frame.size.width;
        self.userInteractionEnabled = YES;
        self.multipleTouchEnabled = NO;
        self.exclusiveTouch = YES;

        self.layer.cornerRadius = size * 0.5;
        self.layer.borderWidth = 1.25;
        self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.38].CGColor;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.42;
        self.layer.shadowRadius = 6.0;
        self.layer.shadowOffset = CGSizeMake(0, 2);

        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        blur.frame = self.bounds;
        blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        blur.layer.cornerRadius = size * 0.5;
        blur.clipsToBounds = YES;
        blur.userInteractionEnabled = NO;
        [self addSubview:blur];

        _iconView = [[UIImageView alloc] initWithFrame:CGRectInset(self.bounds, 12.0, 12.0)];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.tintColor = [UIColor whiteColor];
        _iconView.userInteractionEnabled = NO;
        [self addSubview:_iconView];

        _statusDot = [[UIView alloc] initWithFrame:CGRectMake(size - 12.0, 3.0, 10.0, 10.0)];
        _statusDot.layer.cornerRadius = 5.0;
        _statusDot.layer.borderWidth = 1.5;
        _statusDot.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:0.65].CGColor;
        _statusDot.userInteractionEnabled = NO;
        [self addSubview:_statusDot];
    }
    return self;
}

- (void)dealloc {
    [self cancelLongPressTimer];
}

- (void)cancelLongPressTimer {
    if (_longPressTimer) {
        [_longPressTimer invalidate];
        _longPressTimer = nil;
    }
}

- (void)clampToSuperviewSafeArea {
    UIView *container = self.superview;
    if (!container) return;

    CGRect bounds = container.bounds;
    if (bounds.size.width < 100.0 || bounds.size.height < 100.0) {
        return;
    }

    UIEdgeInsets safe = container.safeAreaInsets;
    CGFloat halfW = self.bounds.size.width * 0.5;
    CGFloat halfH = self.bounds.size.height * 0.5;
    CGFloat minX = safe.left + halfW + 6.0;
    CGFloat maxX = MAX(minX, bounds.size.width - safe.right - halfW - 6.0);
    CGFloat minY = safe.top + halfH + 6.0;
    CGFloat maxY = MAX(minY, bounds.size.height - safe.bottom - halfH - 6.0);

    CGPoint c = self.center;
    c.x = MIN(MAX(c.x, minX), maxX);
    c.y = MIN(MAX(c.y, minY), maxY);
    self.center = c;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *touch = touches.anyObject;
    if (!touch || !self.superview) return;

    _touchStartInSuperview = [touch locationInView:self.superview];
    _centerAtTouchStart = self.center;
    _hasMoved = NO;
    _didTriggerLongPress = NO;

    if (self.onInteractionBegan) {
        self.onInteractionBegan();
    }

    [UIView animateWithDuration:0.12 animations:^{
        self.alpha = 1.0;
        self.transform = CGAffineTransformMakeScale(0.92, 0.92);
    }];

    [self cancelLongPressTimer];
    __weak typeof(self) weakSelf = self;
    _longPressTimer = [NSTimer scheduledTimerWithTimeInterval:0.45 repeats:NO block:^(NSTimer *timer) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_hasMoved) return;
        s->_didTriggerLongPress = YES;
        if (s.onLongPress) {
            s.onLongPress();
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:_longPressTimer forMode:NSRunLoopCommonModes];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *touch = touches.anyObject;
    if (!touch || !self.superview) return;

    CGPoint cur = [touch locationInView:self.superview];
    CGFloat dx = cur.x - _touchStartInSuperview.x;
    CGFloat dy = cur.y - _touchStartInSuperview.y;

    if (!_hasMoved && hypot(dx, dy) > 6.0) {
        _hasMoved = YES;
        [self cancelLongPressTimer];
    }

    if (_hasMoved) {
        self.center = CGPointMake(_centerAtTouchStart.x + dx, _centerAtTouchStart.y + dy);
        [self clampToSuperviewSafeArea];
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self cancelLongPressTimer];
    [UIView animateWithDuration:0.15 animations:^{
        self.transform = CGAffineTransformIdentity;
    }];

    if (_hasMoved) {
        [self clampToSuperviewSafeArea];
        if (self.onDragEnded) {
            self.onDragEnded(self.center);
        }
    } else if (!_didTriggerLongPress) {
        if (self.onTap) {
            self.onTap();
        }
    }
    _hasMoved = NO;
    _didTriggerLongPress = NO;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self cancelLongPressTimer];
    [UIView animateWithDuration:0.15 animations:^{
        self.transform = CGAffineTransformIdentity;
    }];
    _hasMoved = NO;
    _didTriggerLongPress = NO;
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

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleConfigUpdate:)
                                                 name:VCAMCloudSyncStateDidChangeNotification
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

    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:VCAMLoc(@"done")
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
    // Section 2 (Advanced Controls) ONLY appears when Virtual Camera is enabled!
    return [VCAMConfig shared].enabled ? 3 : 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    VCAMConfig *cfg = [VCAMConfig shared];
    switch (section) {
        case 0: return 2; // Row 0: Enable Virtual Camera (Global) + Row 1: Show Floating VCAM Button
        case 1: {
            switch (cfg.deliveryMode) {
                case VCAMDeliveryModeIPhone:
                    return 5; // Mode selector + Video + Image + Stream URL + Clear
                case VCAMDeliveryModeWiFi:
                    return cfg.webServerEnabled ? 4 : 3; // Mode selector + WiFi switch + [Address] + Clear
                case VCAMDeliveryModeOnline:
                default:
                    return 4; // Mode selector + Device ID + Cloud status + Clear
            }
        }
        case 2:
            // Advanced: Zoom + Scale + Rotation + Mirror + Reset [+ Cloud Server URL in Online mode]
            return (cfg.deliveryMode == VCAMDeliveryModeOnline) ? 6 : 5;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return nil;
        case 1: return VCAMLoc(@"source_section");
        case 2: return VCAMLoc(@"advanced_section");
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 1) {
        VCAMDeliveryMode mode = [VCAMConfig shared].deliveryMode;
        if (mode == VCAMDeliveryModeWiFi) return VCAMLoc(@"web_hint");
        if (mode == VCAMDeliveryModeOnline) return VCAMLoc(@"cloud_hint");
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    VCAMConfig *cfg = [VCAMConfig shared];
    VCAMSessionState *state = [VCAMSessionState shared];

    // Section 0: Compact Power + Floating Button Visibility Card
    if (indexPath.section == 0) {
        if (indexPath.row == 1) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            cell.textLabel.text = VCAMLoc(@"floating_button_toggle");
            cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
            cell.imageView.image = [UIImage systemImageNamed:@"circle.circle.fill"];
            cell.imageView.tintColor = cfg.floatingButtonEnabled ? [UIColor systemBlueColor] : [UIColor secondaryLabelColor];

            UISwitch *sw = [[UISwitch alloc] init];
            sw.on = cfg.floatingButtonEnabled;
            [sw addTarget:self action:@selector(onFloatingButtonSwitchChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            return cell;
        }

        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.textLabel.text = VCAMLoc(@"enable_vcam");
        cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
        cell.imageView.image = [UIImage systemImageNamed:(cfg.isEffectivelyActive ? @"video.fill" : @"video.slash.fill")];
        cell.imageView.tintColor = cfg.isEffectivelyActive ? [UIColor systemGreenColor]
                                 : (cfg.enabled ? [UIColor systemOrangeColor] : [UIColor secondaryLabelColor]);

        NSString *srcName = VCAMLoc(@"source_none");
        if (cfg.sourceType == VCAMSourceTypeVideo || cfg.sourceType == VCAMSourceTypeImage) {
            srcName = cfg.mediaPath.lastPathComponent ?: VCAMLoc(@"source_video");
        } else if (cfg.sourceType == VCAMSourceTypeStreamURL) {
            srcName = cfg.streamURLString ?: VCAMLoc(@"source_stream");
        }
        CGSize res = state.targetResolution;
        NSString *resPart = (res.width > 0 && res.height > 0)
            ? [NSString stringWithFormat:@" • %.0f×%.0f", res.width, res.height]
            : @"";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%@", srcName, resPart];
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.detailTextLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = cfg.enabled;
        [sw addTarget:self action:@selector(onEnableSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }

    if (indexPath.section == 1) {
        // Row 0: 3-way delivery mode selector [ iPhone | Wi-Fi | Online ]
        if (indexPath.row == 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;

            NSArray<NSString *> *modes = @[ VCAMLoc(@"mode_iphone"), VCAMLoc(@"mode_wifi"), VCAMLoc(@"mode_online") ];
            UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:modes];
            NSInteger idx = (NSInteger)cfg.deliveryMode;
            seg.selectedSegmentIndex = (idx >= 0 && idx < 3) ? idx : 2;
            [seg addTarget:self action:@selector(onDeliveryModeChanged:) forControlEvents:UIControlEventValueChanged];
            seg.translatesAutoresizingMaskIntoConstraints = NO;

            [cell.contentView addSubview:seg];
            [NSLayoutConstraint activateConstraints:@[
                [seg.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10],
                [seg.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
                [seg.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
                [seg.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10],
            ]];
            return cell;
        }

        VCAMDeliveryMode mode = cfg.deliveryMode;

        // Mode 1: iPhone local picker
        if (mode == VCAMDeliveryModeIPhone) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            switch (indexPath.row) {
                case 1:
                    cell.textLabel.text = VCAMLoc(@"pick_video");
                    cell.imageView.image = [UIImage systemImageNamed:@"film"];
                    cell.imageView.tintColor = [UIColor systemBlueColor];
                    break;
                case 2:
                    cell.textLabel.text = VCAMLoc(@"pick_image");
                    cell.imageView.image = [UIImage systemImageNamed:@"photo"];
                    cell.imageView.tintColor = [UIColor systemTealColor];
                    break;
                case 3:
                    cell.textLabel.text = VCAMLoc(@"enter_stream");
                    cell.imageView.image = [UIImage systemImageNamed:@"dot.radiowaves.left.and.right"];
                    cell.imageView.tintColor = [UIColor systemIndigoColor];
                    break;
                case 4:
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

        // Mode 2: Wi-Fi LAN HTTP Server
        if (mode == VCAMDeliveryModeWiFi) {
            if (indexPath.row == 1) {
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
            if (cfg.webServerEnabled && indexPath.row == 2) {
                UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
                NSString *urlStr = [VCAMWebServer shared].serverURLString;
                cell.textLabel.text = VCAMLoc(@"web_address");
                cell.detailTextLabel.text = urlStr ?: VCAMLoc(@"web_not_connected");
                cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightSemibold];
                cell.detailTextLabel.textColor = urlStr ? [UIColor systemBlueColor] : [UIColor systemOrangeColor];
                cell.imageView.image = [UIImage systemImageNamed:@"doc.on.doc"];
                cell.imageView.tintColor = [UIColor systemBlueColor];
                cell.selectionStyle = urlStr ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
                return cell;
            }
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.textLabel.text = VCAMLoc(@"clear_source");
            cell.textLabel.textColor = [UIColor systemRedColor];
            cell.imageView.image = [UIImage systemImageNamed:@"trash"];
            cell.imageView.tintColor = [UIColor systemRedColor];
            return cell;
        }

        // Mode 3: Online (Cloudflare Workers + R2 — Ultra-Simple 3 rows: Device ID, Sync Status, Clear)
        if (indexPath.row == 1) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.textLabel.text = VCAMLoc(@"cloud_device_label");
            cell.detailTextLabel.text = cfg.cloudDeviceId;
            cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:16 weight:UIFontWeightBold];
            cell.detailTextLabel.textColor = [UIColor systemGreenColor];
            cell.imageView.image = [UIImage systemImageNamed:@"iphone"];
            cell.imageView.tintColor = [UIColor systemTealColor];
            return cell;
        }
        if (indexPath.row == 2) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            VCAMCloudSync *sync = [VCAMCloudSync shared];
            cell.textLabel.text = VCAMLoc(@"cloud_status_label");
            cell.detailTextLabel.text = sync.statusText;
            UIColor *stColor = [UIColor secondaryLabelColor];
            if (sync.status == VCAMCloudSyncStatusConnected) stColor = [UIColor systemGreenColor];
            else if (sync.status == VCAMCloudSyncStatusDownloading || sync.status == VCAMCloudSyncStatusConnecting) stColor = [UIColor systemBlueColor];
            else if (sync.status == VCAMCloudSyncStatusError || sync.status == VCAMCloudSyncStatusNoServerURL) stColor = [UIColor systemOrangeColor];
            cell.detailTextLabel.textColor = stColor;
            cell.imageView.image = [UIImage systemImageNamed:@"icloud.fill"];
            cell.imageView.tintColor = stColor;
            return cell;
        }
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = VCAMLoc(@"clear_source");
        cell.textLabel.textColor = [UIColor systemRedColor];
        cell.imageView.image = [UIImage systemImageNamed:@"trash"];
        cell.imageView.tintColor = [UIColor systemRedColor];
        return cell;
    }

    // Section 2: Advanced Controls (Visible ONLY when Virtual Camera is ON!)
    if (indexPath.row == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = [NSString stringWithFormat:@"%@: %.0f%%", VCAMLoc(@"zoom_label"), cfg.zoom * 100.0];
        lbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        lbl.translatesAutoresizingMaskIntoConstraints = NO;

        UISlider *slider = [[UISlider alloc] init];
        slider.minimumValue = 0.5f;
        slider.maximumValue = 3.0f;
        slider.value = (float)cfg.zoom;
        slider.continuous = NO;
        [slider addTarget:self action:@selector(onZoomSliderChanged:) forControlEvents:UIControlEventValueChanged];
        slider.translatesAutoresizingMaskIntoConstraints = NO;

        [cell.contentView addSubview:lbl];
        [cell.contentView addSubview:slider];

        [NSLayoutConstraint activateConstraints:@[
            [lbl.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10],
            [lbl.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [lbl.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],

            [slider.topAnchor constraintEqualToAnchor:lbl.bottomAnchor constant:4],
            [slider.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16],
            [slider.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16],
            [slider.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10],
        ]];
        return cell;
    }

    if (indexPath.row == 4) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = VCAMLoc(@"reset_transform");
        cell.textLabel.textColor = [UIColor systemBlueColor];
        cell.imageView.image = [UIImage systemImageNamed:@"arrow.counterclockwise"];
        cell.imageView.tintColor = [UIColor systemBlueColor];
        return cell;
    }

    if (indexPath.row == 5) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.textLabel.text = VCAMLoc(@"cloud_server_label");
        cell.detailTextLabel.text = cfg.cloudServerURL ?: VCAMLoc(@"cloud_server_empty");
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.detailTextLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        cell.imageView.image = [UIImage systemImageNamed:@"globe"];
        cell.imageView.tintColor = [UIColor systemIndigoColor];
        return cell;
    }

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    NSString *title = nil;
    NSArray<NSString *> *items = nil;
    NSInteger selected = 0;
    SEL action = NULL;

    if (indexPath.row == 1) {
        title = VCAMLoc(@"scale_mode");
        items = @[ VCAMLoc(@"scale_fill"), VCAMLoc(@"scale_fit"), VCAMLoc(@"scale_stretch") ];
        selected = cfg.scaleMode;
        action = @selector(onScaleModeChanged:);
    } else if (indexPath.row == 2) {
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

#pragma mark - Table Delegate & Actions

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    VCAMConfig *cfg = [VCAMConfig shared];

    if (indexPath.section == 2) {
        if (indexPath.row == 4) {
            [cfg resetTransform];
        } else if (indexPath.row == 5) {
            [self presentCloudServerURLPrompt];
        }
        return;
    }

    if (indexPath.section != 1 || indexPath.row == 0) return;
    VCAMDeliveryMode mode = cfg.deliveryMode;

    if (mode == VCAMDeliveryModeIPhone) {
        switch (indexPath.row) {
            case 1: [self presentMediaPickerForVideo:YES]; break;
            case 2: [self presentMediaPickerForVideo:NO]; break;
            case 3: [self presentStreamURLPrompt]; break;
            case 4: [cfg clearSource]; break;
            default: break;
        }
        return;
    }

    if (mode == VCAMDeliveryModeWiFi) {
        if (cfg.webServerEnabled && indexPath.row == 2) {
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
        if ((cfg.webServerEnabled && indexPath.row == 3) || (!cfg.webServerEnabled && indexPath.row == 2)) {
            [cfg clearSource];
        }
        return;
    }

    // Online (Cloudflare) mode actions
    switch (indexPath.row) {
        case 1:
            [self presentCloudDeviceIdPrompt];
            break;
        case 2:
            [[VCAMCloudSync shared] syncNowWithForceReload:YES];
            break;
        case 3:
            [cfg clearSource];
            break;
        default:
            break;
    }
}

- (void)onZoomSliderChanged:(UISlider *)sender {
    [VCAMConfig shared].zoom = (CGFloat)sender.value;
}

- (void)onDeliveryModeChanged:(UISegmentedControl *)sender {
    VCAMConfig *cfg = [VCAMConfig shared];
    cfg.deliveryMode = (VCAMDeliveryMode)sender.selectedSegmentIndex;
    [[VCAMWebServer shared] syncWithConfig];
    [[VCAMCloudSync shared] syncWithConfig];
}

- (void)onEnableSwitchChanged:(UISwitch *)sender {
    [VCAMConfig shared].enabled = sender.on;
}

- (void)onFloatingButtonSwitchChanged:(UISwitch *)sender {
    [VCAMConfig shared].floatingButtonEnabled = sender.on;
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

- (void)onCloudSyncSwitchChanged:(UISwitch *)sender {
    [VCAMConfig shared].cloudSyncEnabled = sender.on;
    [[VCAMCloudSync shared] syncWithConfig];
}

- (void)presentCloudServerURLPrompt {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:VCAMLoc(@"cloud_server_label")
                                                                   message:VCAMLoc(@"cloud_server_msg")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://vcam-cloud-relay.xxx.workers.dev";
        tf.text = [VCAMConfig shared].cloudServerURL ?: @"";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:VCAMLoc(@"cancel") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:VCAMLoc(@"confirm") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *text = alert.textFields.firstObject.text ?: @"";
        [VCAMConfig shared].cloudServerURL = text;
        [[VCAMCloudSync shared] syncNowWithForceReload:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)presentCloudDeviceIdPrompt {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:VCAMLoc(@"cloud_device_label")
                                                                   message:VCAMLoc(@"cloud_device_msg")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"khach1";
        tf.text = [VCAMConfig shared].cloudDeviceId;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:VCAMLoc(@"cancel") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:VCAMLoc(@"confirm") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *text = alert.textFields.firstObject.text ?: @"";
        [VCAMConfig shared].cloudDeviceId = text;
        [[VCAMCloudSync shared] syncNowWithForceReload:YES];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Media Picking (PHPickerViewController or VCAM.app handoff on SpringBoard)

- (void)openVCAMHomeAppWithURLString:(NSString *)urlStr {
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return;
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.onDismissBlock) {
            self.onDismissBlock();
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            UIApplication *app = [UIApplication sharedApplication];
            if ([app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
                [app openURL:url options:@{} completionHandler:nil];
            }
        });
    }];
}

- (void)presentMediaPickerForVideo:(BOOL)isVideo {
    if ([VCAMConfig shared].processRole == VCAMProcessRoleSpringBoard) {
        // SpringBoard cannot reliably host PHPickerViewController; hand off cleanly to VCAM.app
        [self openVCAMHomeAppWithURLString:(isVideo ? @"vcam://pick-video" : @"vcam://pick-image")];
        return;
    }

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

#pragma mark - Self-Healing Floating Button Controller (Never Freezes, Never Disappears)

@interface VCAMFloatingController : NSObject <UIAdaptivePresentationControllerDelegate>
@property (class, readonly, strong) VCAMFloatingController *shared;
- (void)start;
@end

@implementation VCAMFloatingController {
    VCAMOverlayWindow *_overlayWindow;
    UIViewController *_overlayRootVC;
    VCAMDraggableButton *_floatingPill;
    UILabel *_toastLabel;
    NSTimer *_idleDimTimer;
    NSTimer *_watchdogTimer;
    BOOL _started;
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

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(scheduleAttach) name:UISceneDidActivateNotification object:nil];
    [nc addObserver:self selector:@selector(scheduleAttach) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(scheduleAttach) name:UIWindowDidBecomeVisibleNotification object:nil];
    [nc addObserver:self selector:@selector(handleConfigDidChange:) name:VCAMConfigDidChangeNotification object:nil];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self ensureOverlayAttached];
        [self startWatchdogTimer];
    });
}

- (void)startWatchdogTimer {
    if (_watchdogTimer) return;
    __weak typeof(self) weakSelf = self;
    _watchdogTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s ensureOverlayAttached];
        // Self-heal key window if sheet was dismissed unexpectedly
        if (s->_overlayWindow && s->_overlayRootVC &&
            s->_overlayRootVC.presentedViewController == nil &&
            s->_overlayWindow.isKeyWindow) {
            [s restorePreviousKeyWindow];
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:_watchdogTimer forMode:NSRunLoopCommonModes];
}

- (void)scheduleAttach {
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
    if (sceneBounds.size.width < 100.0 || sceneBounds.size.height < 100.0) {
        return; // Wait until scene has valid non-zero layout bounds
    }

    if (!_overlayWindow) {
        _overlayWindow = [[VCAMOverlayWindow alloc] initWithWindowScene:scene];
        _overlayWindow.frame = sceneBounds;
        _overlayWindow.windowLevel = 2050.0; // Always above Home Screen & all apps
        _overlayWindow.backgroundColor = [UIColor clearColor];
        _overlayWindow.opaque = NO;

        _overlayRootVC = [[UIViewController alloc] init];
        _overlayRootVC.view.frame = _overlayWindow.bounds;
        _overlayRootVC.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _overlayRootVC.view.backgroundColor = [UIColor clearColor];
        _overlayWindow.rootViewController = _overlayRootVC;

        [self buildFloatingPillInView:_overlayRootVC.view];
        _overlayWindow.interactiveButtonView = _floatingPill;
    } else {
        if (_overlayWindow.windowScene != scene) {
            _overlayWindow.windowScene = scene;
        }
        if (!CGRectEqualToRect(_overlayWindow.frame, sceneBounds)) {
            _overlayWindow.frame = sceneBounds;
            _overlayRootVC.view.frame = _overlayWindow.bounds;
        }
        if (_floatingPill.superview != _overlayRootVC.view) {
            [_overlayRootVC.view addSubview:_floatingPill];
        }
        [_overlayRootVC.view bringSubviewToFront:_floatingPill];
        [_floatingPill clampToSuperviewSafeArea];
    }

    [self updatePillAppearance];
    [[VCAMSessionState shared] refreshInterfaceOrientationOnMainThread];
}

- (void)buildFloatingPillInView:(UIView *)container {
    // Ensure zero duplicate floating buttons exist in container
    for (UIView *sub in [container.subviews copy]) {
        if ([sub isKindOfClass:[VCAMDraggableButton class]]) {
            [sub removeFromSuperview];
        }
    }

    CGFloat size = 48.0;
    CGRect bounds = container.bounds;
    CGPoint saved = [VCAMConfig shared].floatingButtonPosition;

    BOOL savedValid = (saved.x >= 16.0 && saved.y >= 16.0 &&
                       saved.x <= bounds.size.width - 16.0 &&
                       saved.y <= bounds.size.height - 16.0);

    CGPoint startCenter = savedValid
        ? saved
        : CGPointMake(MAX(34.0, bounds.size.width - size * 0.5 - 12.0),
                      MAX(120.0, bounds.size.height * 0.35));

    _floatingPill = [[VCAMDraggableButton alloc] initWithFrame:CGRectMake(0, 0, size, size)];
    _floatingPill.center = startCenter;

    __weak typeof(self) weakSelf = self;
    _floatingPill.onInteractionBegan = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s->_idleDimTimer invalidate];
        s->_floatingPill.alpha = 1.0;
    };
    _floatingPill.onTap = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s openControlPanel];
    };
    _floatingPill.onLongPress = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s toggleVCAMQuick];
    };
    _floatingPill.onDragEnded = ^(CGPoint finalCenter) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [VCAMConfig shared].floatingButtonPosition = finalCenter;
        [s scheduleIdleDim];
    };

    [container addSubview:_floatingPill];
    [_floatingPill clampToSuperviewSafeArea];
    [self updatePillAppearance];
    [self scheduleIdleDim];
}

- (void)updatePillAppearance {
    if (!_floatingPill) return;
    VCAMConfig *cfg = [VCAMConfig shared];
    BOOL showPill = cfg.floatingButtonEnabled;
    BOOL sheetOpen = (_overlayRootVC.presentedViewController != nil);

    _floatingPill.hidden = !showPill;
    _overlayWindow.hidden = (!showPill && !sheetOpen);
    if (!showPill) {
        return;
    }

    if (cfg.isEffectivelyActive) {
        NSString *sym = (cfg.sourceType == VCAMSourceTypeStreamURL) ? @"dot.radiowaves.left.and.right" : @"video.fill";
        _floatingPill.iconView.image = [UIImage systemImageNamed:sym];
        _floatingPill.iconView.tintColor = [UIColor whiteColor];
        _floatingPill.statusDot.backgroundColor = [UIColor systemGreenColor];
    } else if (cfg.enabled) {
        _floatingPill.iconView.image = [UIImage systemImageNamed:@"video.badge.exclamationmark"];
        _floatingPill.iconView.tintColor = [UIColor systemOrangeColor];
        _floatingPill.statusDot.backgroundColor = [UIColor systemOrangeColor];
    } else {
        _floatingPill.iconView.image = [UIImage systemImageNamed:@"video.slash.fill"];
        _floatingPill.iconView.tintColor = [UIColor colorWithWhite:0.92 alpha:1.0];
        _floatingPill.statusDot.backgroundColor = [UIColor systemGrayColor];
    }
}

- (void)scheduleIdleDim {
    [_idleDimTimer invalidate];
    _floatingPill.alpha = 1.0;
    __weak typeof(self) weakSelf = self;
    _idleDimTimer = [NSTimer scheduledTimerWithTimeInterval:3.5 repeats:NO block:^(NSTimer *timer) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_overlayRootVC.presentedViewController != nil) return;
        [UIView animateWithDuration:0.35 animations:^{
            s->_floatingPill.alpha = 0.58;
        }];
    }];
}

- (void)toggleVCAMQuick {
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];

    VCAMConfig *cfg = [VCAMConfig shared];
    cfg.enabled = !cfg.enabled;
    [self scheduleIdleDim];
    [self showBriefToast:(cfg.enabled ? VCAMLoc(@"quick_toggled_on") : VCAMLoc(@"quick_toggled_off"))];
}

- (void)restorePreviousKeyWindow {
    UIWindow *prev = _previousKeyWindow;
    _previousKeyWindow = nil;
    if (prev && prev != _overlayWindow && !prev.hidden) {
        [prev makeKeyWindow];
    } else {
        UIWindowScene *scene = _overlayWindow.windowScene;
        for (UIWindow *w in scene.windows) {
            if (w != _overlayWindow && !w.hidden && w.windowLevel == UIWindowLevelNormal) {
                [w makeKeyWindow];
                break;
            }
        }
    }
    [self updatePillAppearance];
    [self scheduleIdleDim];
}

- (void)openControlPanel {
    if (!_overlayRootVC) return;
    if (_overlayRootVC.presentedViewController != nil) return;

    [_idleDimTimer invalidate];
    _floatingPill.alpha = 1.0;

    UIWindowScene *scene = _overlayWindow.windowScene;
    for (UIWindow *w in scene.windows) {
        if (w.isKeyWindow && w != _overlayWindow && w.windowLevel == UIWindowLevelNormal) {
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
    toast.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.88];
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
    // Register observers immediately so early app lifecycle events are never missed
    [[VCAMFloatingController shared] start];
}

#ifdef __cplusplus
}
#endif

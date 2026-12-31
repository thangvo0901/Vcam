#import <UIKit/UIKit.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <sys/stat.h>
#import <unistd.h>

static NSString *const kHomeSharedDir          = @"/var/mobile/Media/VCAM";
static NSString *const kHomeSharedConfigPath   = @"/var/mobile/Media/VCAM/config.json";
static NSString *const kHomeDarwinNotifyName   = @"com.vcam.darwin.configChanged";
static NSString *const kHomeDefaultCloudURL    = @"https://vcam-cloud-relay.thangvo0901.workers.dev";
static NSString *const kHomeStoreDidChangeNote = @"VCAMHomeStoreDidChangeNotification";

static uint64_t VCAMHomeNowMs(void) {
    return (uint64_t)([[NSDate date] timeIntervalSince1970] * 1000.0);
}

#pragma mark - Global Shared Config Store (Zero Symbol Overlap with VCAM.dylib)

@interface VCAMHomeStore : NSObject
@property (class, readonly, strong) VCAMHomeStore *shared;
@property (nonatomic, strong) NSMutableDictionary *cfg;
@property (nonatomic, strong) NSDictionary *liveHubStatus;

- (void)reloadFromDisk;
- (void)saveAndBroadcast;
- (void)refreshLiveHubStatus:(void (^ _Nullable)(void))completion;
- (BOOL)importMediaFromURL:(NSURL *)url isVideo:(BOOL)isVideo error:(NSError **)error;
- (BOOL)setStreamURL:(NSString *)urlStr;
- (void)clearSource;
- (void)resetTransform;
- (NSString *)loc:(NSString *)key;
@end

static void VCAMHomeDarwinCallback(CFNotificationCenterRef center,
                                   void *observer,
                                   CFNotificationName name,
                                   const void *object,
                                   CFDictionaryRef userInfo) {
    VCAMHomeStore *store = (__bridge VCAMHomeStore *)observer;
    if (store) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [store reloadFromDisk];
            [[NSNotificationCenter defaultCenter] postNotificationName:kHomeStoreDidChangeNote object:store];
        });
    }
}

@implementation VCAMHomeStore {
    NSURLSession *_localSession;
}

+ (instancetype)shared {
    static VCAMHomeStore *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCAMHomeStore alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *sc = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        sc.timeoutIntervalForRequest = 2.0;
        _localSession = [NSURLSession sessionWithConfiguration:sc];
        _liveHubStatus = @{};

        [self ensureSharedDirectory];
        [self reloadFromDisk];

        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self,
            VCAMHomeDarwinCallback,
            (__bridge CFStringRef)kHomeDarwinNotifyName,
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    }
    return self;
}

- (void)ensureSharedDirectory {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kHomeSharedDir]) {
        [fm createDirectoryAtPath:kHomeSharedDir
      withIntermediateDirectories:YES
                       attributes:@{ NSFilePosixPermissions: @(0755) }
                            error:nil];
    }
    chmod(kHomeSharedDir.fileSystemRepresentation, 0755);
}

- (NSMutableDictionary *)defaultDictionary {
    NSString *preferred = NSLocale.preferredLanguages.firstObject ?: @"vi";
    NSInteger lang = [preferred.lowercaseString hasPrefix:@"vi"] ? 0 : 1;
    uint32_t rnd = arc4random_uniform(0xFFFF);
    NSString *devId = [NSString stringWithFormat:@"SE2-%04X", rnd];

    return [@{
        @"enabled": @NO,
        @"floatingButtonEnabled": @YES,
        @"sourceType": @0,
        @"mediaFileName": @"",
        @"mediaVersion": @0,
        @"streamURL": @"",
        @"scaleMode": @0,
        @"rotationMode": @0,
        @"mirrorMode": @0,
        @"zoom": @1.0,
        @"offsetX": @0.0,
        @"offsetY": @0.0,
        @"deliveryMode": @2,
        @"webServerEnabled": @NO,
        @"cloudSyncEnabled": @YES,
        @"cloudServerURL": kHomeDefaultCloudURL,
        @"cloudDeviceId": devId,
        @"language": @(lang),
        @"buttonPosX": @(-1.0),
        @"buttonPosY": @(-1.0),
        @"updatedAt": @(VCAMHomeNowMs()),
    } mutableCopy];
}

- (void)reloadFromDisk {
    NSMutableDictionary *merged = [self defaultDictionary];
    NSData *data = [NSData dataWithContentsOfFile:kHomeSharedConfigPath];
    if (data.length > 0) {
        NSDictionary *disk = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([disk isKindOfClass:[NSDictionary class]]) {
            [merged addEntriesFromDictionary:disk];
        }
    } else {
        self.cfg = merged;
        [self saveAndBroadcast];
        return;
    }
    self.cfg = merged;
}

- (void)saveAndBroadcast {
    [self ensureSharedDirectory];
    uint64_t cur = [self.cfg[@"updatedAt"] unsignedLongLongValue];
    uint64_t now = VCAMHomeNowMs();
    if (now <= cur) now = cur + 1;
    self.cfg[@"updatedAt"] = @(now);

    NSData *data = [NSJSONSerialization dataWithJSONObject:self.cfg options:0 error:nil];
    if (data.length > 0) {
        [data writeToFile:kHomeSharedConfigPath options:NSDataWritingAtomic error:nil];
        chmod(kHomeSharedConfigPath.fileSystemRepresentation, 0644);
    }

    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)kHomeDarwinNotifyName,
        NULL,
        NULL,
        true);

    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:kHomeStoreDidChangeNote object:self];
    });
}

- (void)refreshLiveHubStatus:(void (^ _Nullable)(void))completion {
    NSURL *url = [NSURL URLWithString:@"http://127.0.0.1:8899/api/status"];
    __weak typeof(self) weakSelf = self;
    [[_localSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        NSDictionary *st = nil;
        if (!err && data.length > 0) {
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([json isKindOfClass:[NSDictionary class]] && [json[@"status"] isKindOfClass:[NSDictionary class]]) {
                st = json[@"status"];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            s.liveHubStatus = st ?: @{};
            if (completion) completion();
        });
    }] resume];
}

- (void)cleanupOldMediaExcept:(nullable NSString *)keepName {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *item in [fm contentsOfDirectoryAtPath:kHomeSharedDir error:nil]) {
        if ([item isEqualToString:@"config.json"]) continue;
        if (keepName && [item isEqualToString:keepName]) continue;
        [fm removeItemAtPath:[kHomeSharedDir stringByAppendingPathComponent:item] error:nil];
    }
}

- (BOOL)importMediaFromURL:(NSURL *)url isVideo:(BOOL)isVideo error:(NSError **)error {
    if (!url) return NO;
    [self ensureSharedDirectory];

    NSString *ext = url.pathExtension.lowercaseString;
    if (ext.length == 0) ext = isVideo ? @"mov" : @"jpg";

    uint64_t ver = VCAMHomeNowMs();
    NSString *fileName = [NSString stringWithFormat:@"vcam_%@_%llu.%@", isVideo ? @"video" : @"image", ver, ext];
    NSString *destPath = [kHomeSharedDir stringByAppendingPathComponent:fileName];
    NSURL *destURL = [NSURL fileURLWithPath:destPath];

    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtURL:destURL error:nil];

    BOOL scoped = [url startAccessingSecurityScopedResource];
    BOOL copied = [fm copyItemAtURL:url toURL:destURL error:error];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!copied) return NO;

    chmod(destPath.fileSystemRepresentation, 0644);
    [self cleanupOldMediaExcept:fileName];

    self.cfg[@"mediaFileName"] = fileName;
    self.cfg[@"mediaVersion"] = @(ver);
    self.cfg[@"sourceType"] = isVideo ? @1 : @2;
    self.cfg[@"enabled"] = @YES;
    [self saveAndBroadcast];
    return YES;
}

- (BOOL)setStreamURL:(NSString *)urlStr {
    NSString *trimmed = [urlStr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSURL *u = [NSURL URLWithString:trimmed];
    if (trimmed.length == 0 || !u || u.scheme.length == 0 || u.host.length == 0) return NO;

    self.cfg[@"streamURL"] = trimmed;
    self.cfg[@"sourceType"] = @3;
    self.cfg[@"mediaVersion"] = @(VCAMHomeNowMs());
    self.cfg[@"enabled"] = @YES;
    [self saveAndBroadcast];
    return YES;
}

- (void)clearSource {
    self.cfg[@"enabled"] = @NO;
    self.cfg[@"sourceType"] = @0;
    self.cfg[@"mediaFileName"] = @"";
    self.cfg[@"streamURL"] = @"";
    self.cfg[@"mediaVersion"] = @(VCAMHomeNowMs());
    [self cleanupOldMediaExcept:nil];
    [self saveAndBroadcast];
}

- (void)resetTransform {
    self.cfg[@"scaleMode"] = @0;
    self.cfg[@"rotationMode"] = @0;
    self.cfg[@"mirrorMode"] = @0;
    self.cfg[@"zoom"] = @1.0;
    self.cfg[@"offsetX"] = @0.0;
    self.cfg[@"offsetY"] = @0.0;
    [self saveAndBroadcast];
}

- (NSString *)loc:(NSString *)key {
    static NSDictionary<NSString *, NSArray<NSString *> *> *t = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        t = @{
            @"title":          @[ @"VCAM", @"VCAM" ],
            @"enable":         @[ @"Bật Camera ảo (Toàn máy)", @"Virtual Camera (All Apps)" ],
            @"float_toggle":   @[ @"Hiện nút tròn VCAM trên màn hình", @"Show Floating VCAM Button" ],
            @"global_footer":  @[ @"Khi bật nút tròn VCAM, nút luôn hiển thị trên cả Màn hình chính và mọi ứng dụng. Camera ảo áp dụng chung cho Camera iPhone, Zalo, TikTok, Messenger, Safari...", @"When enabled, the VCAM button stays visible on Home Screen & all apps. Virtual Camera applies globally to Camera, Safari, and all apps." ],
            @"source_sec":     @[ @"Nguồn phát ảo", @"Virtual Source" ],
            @"adv_sec":        @[ @"Tùy chỉnh nâng cao", @"Advanced Controls" ],
            @"mode_iphone":    @[ @"iPhone", @"iPhone" ],
            @"mode_wifi":      @[ @"Wi-Fi", @"Wi-Fi" ],
            @"mode_online":    @[ @"Online", @"Online" ],
            @"pick_video":     @[ @"Chọn Video từ Thư viện", @"Pick Video from Photos" ],
            @"pick_image":     @[ @"Chọn Ảnh tĩnh từ Thư viện", @"Pick Image from Photos" ],
            @"enter_stream":   @[ @"Nhập URL Stream (HLS / MP4)", @"Enter Stream URL (HLS / MP4)" ],
            @"clear_src":      @[ @"Xóa nguồn & Tắt VCAM", @"Clear Source & Disable" ],
            @"wifi_enable":    @[ @"Bật máy chủ Web (Wi-Fi LAN)", @"Enable Wi-Fi Web Server" ],
            @"wifi_addr":      @[ @"Mở trên trình duyệt PC", @"Open in PC Browser" ],
            @"wifi_wait":      @[ @"Chưa bật Wi-Fi LAN", @"Wi-Fi LAN not active" ],
            @"dev_id":         @[ @"Mã máy (Device ID)", @"Device ID" ],
            @"dev_id_msg":     @[ @"Mã máy duy nhất dùng chung cho toàn bộ ứng dụng trên iPhone này. Nhập đúng mã này trên Web để truy cập.", @"Single Device ID shared across all apps on this iPhone. Enter this ID on the Web panel." ],
            @"cloud_status":   @[ @"Trạng thái đồng bộ", @"Sync Status" ],
            @"cloud_wait":     @[ @"Đang chờ SpringBoard Hub (Respring nếu mới cài)", @"Waiting for SpringBoard Hub (Respring if just installed)" ],
            @"cloud_url":      @[ @"URL Server Cloudflare", @"Cloudflare Server URL" ],
            @"cloud_url_msg":  @[ @"Nhập địa chỉ Cloudflare Worker của bạn.", @"Enter your Cloudflare Worker URL." ],
            @"zoom":           @[ @"Thu phóng (Zoom)", @"Zoom" ],
            @"scale":          @[ @"Chế độ khung hình", @"Scale Mode" ],
            @"rot":            @[ @"Xoay khung hình", @"Rotation" ],
            @"mirror":         @[ @"Lật ảnh (Mirror)", @"Mirror / Flip" ],
            @"reset":          @[ @"Đặt lại tâm & góc xoay", @"Reset Center & Rotation" ],
            @"s_fill":         @[ @"Cắt vừa", @"Fill" ],
            @"s_fit":          @[ @"Vừa khung", @"Fit" ],
            @"s_stretch":      @[ @"Kéo giãn", @"Stretch" ],
            @"auto":           @[ @"Tự động", @"Auto" ],
            @"off":            @[ @"Tắt", @"Off" ],
            @"m_h":            @[ @"Ngang", @"H-Flip" ],
            @"m_v":            @[ @"Dọc", @"V-Flip" ],
            @"no_src":         @[ @"Chưa chọn nguồn", @"No source selected" ],
            @"copied":         @[ @"Đã sao chép!", @"Copied!" ],
            @"cancel":         @[ @"Hủy", @"Cancel" ],
            @"save":           @[ @"Lưu", @"Save" ],
            @"ok":             @[ @"Đồng ý", @"OK" ],
            @"err_title":      @[ @"Lỗi", @"Error" ],
            @"stream_title":   @[ @"Nhập URL Stream", @"Enter Stream URL" ],
            @"stream_err":     @[ @"URL không hợp lệ (cần bắt đầu bằng http:// hoặc https://).", @"Invalid URL (must start with http:// or https://)." ],
            @"open_web":       @[ @"Web", @"Web" ],
        };
    });
    NSArray<NSString *> *pair = t[key];
    if (!pair) return key;
    NSInteger lang = [self.cfg[@"language"] integerValue];
    return pair[lang == 0 ? 0 : 1];
}

@end

#pragma mark - Home Screen Root View Controller

@interface VCAMHomeViewController : UITableViewController <PHPickerViewControllerDelegate>
- (void)presentMediaPickerForVideo:(BOOL)isVideo;
@end

@implementation VCAMHomeViewController {
    BOOL _pickingVideo;
    NSTimer *_pollTimer;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self configureNavBar];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleStoreChanged)
                                                 name:kHomeStoreDidChangeNote
                                               object:nil];

    __weak typeof(self) weakSelf = self;
    _pollTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [[VCAMHomeStore shared] refreshLiveHubStatus:^{
            if (s.tableView.window) {
                [s.tableView reloadData];
            }
        }];
    }];
    [[VCAMHomeStore shared] refreshLiveHubStatus:^{
        [weakSelf.tableView reloadData];
    }];
}

- (void)dealloc {
    [_pollTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)configureNavBar {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    self.title = [st loc:@"title"];
    NSInteger lang = [st.cfg[@"language"] integerValue];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:(lang == 0 ? @"VI → EN" : @"EN → VI")
                                                                             style:UIBarButtonItemStylePlain
                                                                            target:self
                                                                            action:@selector(toggleLanguage)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:[st loc:@"open_web"]
                                                                              style:UIBarButtonItemStylePlain
                                                                             target:self
                                                                             action:@selector(openCloudWeb)];
}

- (void)handleStoreChanged {
    [self configureNavBar];
    [self.tableView reloadData];
}

- (void)toggleLanguage {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    NSInteger lang = [st.cfg[@"language"] integerValue];
    st.cfg[@"language"] = (lang == 0) ? @1 : @0;
    [st saveAndBroadcast];
}

- (void)openCloudWeb {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    NSString *urlStr = st.cfg[@"cloudServerURL"] ?: kHomeDefaultCloudURL;
    NSURL *u = [NSURL URLWithString:urlStr];
    if (u) {
        [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:nil];
    }
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    BOOL enabled = [[VCAMHomeStore shared].cfg[@"enabled"] boolValue];
    return enabled ? 3 : 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSDictionary *cfg = [VCAMHomeStore shared].cfg;
    NSInteger mode = [cfg[@"deliveryMode"] integerValue];
    if (section == 0) return 2;
    if (section == 1) {
        if (mode == 0) return 5; // iPhone: seg + video + image + stream + clear
        if (mode == 1) return [cfg[@"webServerEnabled"] boolValue] ? 4 : 3;
        return 4; // Online: seg + Device ID + Cloud status + clear
    }
    return (mode == 2) ? 6 : 5;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    if (section == 1) return [st loc:@"source_sec"];
    if (section == 2) return [st loc:@"adv_sec"];
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return [[VCAMHomeStore shared] loc:@"global_footer"];
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    NSDictionary *cfg = st.cfg;
    NSDictionary *hub = st.liveHubStatus;

    // Section 0: Power (Global) + Floating Button Toggle
    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            BOOL en = [cfg[@"enabled"] boolValue];
            NSInteger srcType = [cfg[@"sourceType"] integerValue];
            NSString *fileName = cfg[@"mediaFileName"] ?: @"";
            NSString *streamURL = cfg[@"streamURL"] ?: @"";
            BOOL hasSrc = (srcType == 3 && streamURL.length > 0) || ((srcType == 1 || srcType == 2) && fileName.length > 0);
            BOOL active = en && hasSrc;

            cell.textLabel.text = [st loc:@"enable"];
            cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
            cell.imageView.image = [UIImage systemImageNamed:(active ? @"video.fill" : @"video.slash.fill")];
            cell.imageView.tintColor = active ? [UIColor systemGreenColor] : (en ? [UIColor systemOrangeColor] : [UIColor secondaryLabelColor]);

            NSString *srcText = [st loc:@"no_src"];
            if ((srcType == 1 || srcType == 2) && fileName.length > 0) srcText = fileName;
            else if (srcType == 3 && streamURL.length > 0) srcText = streamURL;

            NSInteger tw = [hub[@"targetWidth"] integerValue];
            NSInteger th = [hub[@"targetHeight"] integerValue];
            NSString *resPart = (tw > 0 && th > 0) ? [NSString stringWithFormat:@" • %ld×%ld", (long)tw, (long)th] : @"";
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%@", srcText, resPart];
            cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
            cell.detailTextLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

            UISwitch *sw = [[UISwitch alloc] init];
            sw.on = en;
            [sw addTarget:self action:@selector(onEnableChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = sw;
            return cell;
        }

        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        BOOL showBtn = [cfg[@"floatingButtonEnabled"] boolValue];
        cell.textLabel.text = [st loc:@"float_toggle"];
        cell.textLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        cell.imageView.image = [UIImage systemImageNamed:@"circle.circle.fill"];
        cell.imageView.tintColor = showBtn ? [UIColor systemBlueColor] : [UIColor secondaryLabelColor];

        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = showBtn;
        [sw addTarget:self action:@selector(onFloatingBtnChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        return cell;
    }

    // Section 1: Source Mode & Actions
    if (indexPath.section == 1) {
        if (indexPath.row == 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[
                [st loc:@"mode_iphone"], [st loc:@"mode_wifi"], [st loc:@"mode_online"]
            ]];
            NSInteger mode = [cfg[@"deliveryMode"] integerValue];
            seg.selectedSegmentIndex = (mode >= 0 && mode < 3) ? mode : 2;
            [seg addTarget:self action:@selector(onModeChanged:) forControlEvents:UIControlEventValueChanged];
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

        NSInteger mode = [cfg[@"deliveryMode"] integerValue];
        if (mode == 0) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            if (indexPath.row == 1) {
                cell.textLabel.text = [st loc:@"pick_video"];
                cell.imageView.image = [UIImage systemImageNamed:@"film"];
                cell.imageView.tintColor = [UIColor systemBlueColor];
            } else if (indexPath.row == 2) {
                cell.textLabel.text = [st loc:@"pick_image"];
                cell.imageView.image = [UIImage systemImageNamed:@"photo"];
                cell.imageView.tintColor = [UIColor systemTealColor];
            } else if (indexPath.row == 3) {
                cell.textLabel.text = [st loc:@"enter_stream"];
                cell.imageView.image = [UIImage systemImageNamed:@"dot.radiowaves.left.and.right"];
                cell.imageView.tintColor = [UIColor systemIndigoColor];
            } else {
                cell.textLabel.text = [st loc:@"clear_src"];
                cell.textLabel.textColor = [UIColor systemRedColor];
                cell.imageView.image = [UIImage systemImageNamed:@"trash"];
                cell.imageView.tintColor = [UIColor systemRedColor];
                cell.accessoryType = UITableViewCellAccessoryNone;
            }
            return cell;
        }

        if (mode == 1) {
            BOOL wifiOn = [cfg[@"webServerEnabled"] boolValue];
            if (indexPath.row == 1) {
                UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
                cell.textLabel.text = [st loc:@"wifi_enable"];
                cell.imageView.image = [UIImage systemImageNamed:@"wifi"];
                cell.imageView.tintColor = wifiOn ? [UIColor systemGreenColor] : [UIColor systemBlueColor];
                UISwitch *sw = [[UISwitch alloc] init];
                sw.on = wifiOn;
                [sw addTarget:self action:@selector(onWifiSwitchChanged:) forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = sw;
                return cell;
            }
            if (wifiOn && indexPath.row == 2) {
                UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
                NSString *srvURL = [hub[@"serverURL"] isKindOfClass:[NSString class]] ? hub[@"serverURL"] : @"";
                cell.textLabel.text = [st loc:@"wifi_addr"];
                cell.detailTextLabel.text = srvURL.length > 0 ? srvURL : [st loc:@"wifi_wait"];
                cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightSemibold];
                cell.detailTextLabel.textColor = srvURL.length > 0 ? [UIColor systemBlueColor] : [UIColor systemOrangeColor];
                cell.imageView.image = [UIImage systemImageNamed:@"doc.on.doc"];
                cell.imageView.tintColor = [UIColor systemBlueColor];
                return cell;
            }
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
            cell.textLabel.text = [st loc:@"clear_src"];
            cell.textLabel.textColor = [UIColor systemRedColor];
            cell.imageView.image = [UIImage systemImageNamed:@"trash"];
            cell.imageView.tintColor = [UIColor systemRedColor];
            return cell;
        }

        // Mode 2: Online
        if (indexPath.row == 1) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            cell.textLabel.text = [st loc:@"dev_id"];
            cell.detailTextLabel.text = cfg[@"cloudDeviceId"] ?: @"SE2-0001";
            cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:17 weight:UIFontWeightBold];
            cell.detailTextLabel.textColor = [UIColor systemGreenColor];
            cell.imageView.image = [UIImage systemImageNamed:@"iphone"];
            cell.imageView.tintColor = [UIColor systemTealColor];
            return cell;
        }
        if (indexPath.row == 2) {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            NSString *stTxt = [hub[@"cloudStatusText"] isKindOfClass:[NSString class]] ? hub[@"cloudStatusText"] : @"";
            NSInteger cloudSt = [hub[@"cloudStatus"] integerValue];
            cell.textLabel.text = [st loc:@"cloud_status"];
            cell.detailTextLabel.text = stTxt.length > 0 ? stTxt : [st loc:@"cloud_wait"];
            UIColor *col = [UIColor systemOrangeColor];
            if (cloudSt == 3) col = [UIColor systemGreenColor];
            else if (cloudSt == 2 || cloudSt == 4) col = [UIColor systemBlueColor];
            cell.detailTextLabel.textColor = col;
            cell.imageView.image = [UIImage systemImageNamed:@"icloud.fill"];
            cell.imageView.tintColor = col;
            return cell;
        }
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.textLabel.text = [st loc:@"clear_src"];
        cell.textLabel.textColor = [UIColor systemRedColor];
        cell.imageView.image = [UIImage systemImageNamed:@"trash"];
        cell.imageView.tintColor = [UIColor systemRedColor];
        return cell;
    }

    // Section 2: Advanced Controls (Visible ONLY when enabled)
    if (indexPath.row == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        double z = [cfg[@"zoom"] doubleValue];
        if (z < 0.5) z = 1.0;

        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = [NSString stringWithFormat:@"%@: %.0f%%", [st loc:@"zoom"], z * 100.0];
        lbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
        lbl.translatesAutoresizingMaskIntoConstraints = NO;

        UISlider *slider = [[UISlider alloc] init];
        slider.minimumValue = 0.5f;
        slider.maximumValue = 3.0f;
        slider.value = (float)z;
        slider.continuous = NO;
        [slider addTarget:self action:@selector(onZoomChanged:) forControlEvents:UIControlEventValueChanged];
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
        cell.textLabel.text = [st loc:@"reset"];
        cell.textLabel.textColor = [UIColor systemBlueColor];
        cell.imageView.image = [UIImage systemImageNamed:@"arrow.counterclockwise"];
        cell.imageView.tintColor = [UIColor systemBlueColor];
        return cell;
    }

    if (indexPath.row == 5) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.textLabel.text = [st loc:@"cloud_url"];
        cell.detailTextLabel.text = cfg[@"cloudServerURL"] ?: kHomeDefaultCloudURL;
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
    NSInteger sel = 0;
    SEL action = NULL;

    if (indexPath.row == 1) {
        title = [st loc:@"scale"];
        items = @[ [st loc:@"s_fill"], [st loc:@"s_fit"], [st loc:@"s_stretch"] ];
        sel = [cfg[@"scaleMode"] integerValue];
        action = @selector(onScaleChanged:);
    } else if (indexPath.row == 2) {
        title = [st loc:@"rot"];
        items = @[ [st loc:@"auto"], @"0°", @"90°", @"180°", @"270°" ];
        sel = [cfg[@"rotationMode"] integerValue];
        action = @selector(onRotChanged:);
    } else {
        title = [st loc:@"mirror"];
        items = @[ [st loc:@"auto"], [st loc:@"off"], [st loc:@"m_h"], [st loc:@"m_v"] ];
        sel = [cfg[@"mirrorMode"] integerValue];
        action = @selector(onMirrorChanged:);
    }

    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;

    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:items];
    seg.selectedSegmentIndex = (sel >= 0 && sel < (NSInteger)items.count) ? sel : 0;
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

#pragma mark - Actions & Table Delegate

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    VCAMHomeStore *st = [VCAMHomeStore shared];

    if (indexPath.section == 2) {
        if (indexPath.row == 4) [st resetTransform];
        else if (indexPath.row == 5) [self promptCloudServerURL];
        return;
    }

    if (indexPath.section != 1 || indexPath.row == 0) return;
    NSInteger mode = [st.cfg[@"deliveryMode"] integerValue];

    if (mode == 0) {
        if (indexPath.row == 1) [self presentMediaPickerForVideo:YES];
        else if (indexPath.row == 2) [self presentMediaPickerForVideo:NO];
        else if (indexPath.row == 3) [self promptStreamURL];
        else if (indexPath.row == 4) [st clearSource];
        return;
    }

    if (mode == 1) {
        BOOL wifiOn = [st.cfg[@"webServerEnabled"] boolValue];
        if (wifiOn && indexPath.row == 2) {
            NSString *srvURL = [st.liveHubStatus[@"serverURL"] isKindOfClass:[NSString class]] ? st.liveHubStatus[@"serverURL"] : @"";
            if (srvURL.length > 0) {
                [UIPasteboard generalPasteboard].string = srvURL;
                [self showAlert:[st loc:@"copied"] message:srvURL];
            }
            return;
        }
        if ((wifiOn && indexPath.row == 3) || (!wifiOn && indexPath.row == 2)) {
            [st clearSource];
        }
        return;
    }

    // Online mode
    if (indexPath.row == 1) [self promptDeviceId];
    else if (indexPath.row == 3) [st clearSource];
}

- (void)onEnableChanged:(UISwitch *)sw {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    st.cfg[@"enabled"] = @(sw.on);
    [st saveAndBroadcast];
}

- (void)onFloatingBtnChanged:(UISwitch *)sw {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    st.cfg[@"floatingButtonEnabled"] = @(sw.on);
    [st saveAndBroadcast];
}

- (void)onModeChanged:(UISegmentedControl *)seg {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    st.cfg[@"deliveryMode"] = @(seg.selectedSegmentIndex);
    [st saveAndBroadcast];
}

- (void)onWifiSwitchChanged:(UISwitch *)sw {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    st.cfg[@"webServerEnabled"] = @(sw.on);
    [st saveAndBroadcast];
}

- (void)onZoomChanged:(UISlider *)sl {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    st.cfg[@"zoom"] = @((double)sl.value);
    [st saveAndBroadcast];
}

- (void)onScaleChanged:(UISegmentedControl *)seg {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    st.cfg[@"scaleMode"] = @(seg.selectedSegmentIndex);
    [st saveAndBroadcast];
}

- (void)onRotChanged:(UISegmentedControl *)seg {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    st.cfg[@"rotationMode"] = @(seg.selectedSegmentIndex);
    [st saveAndBroadcast];
}

- (void)onMirrorChanged:(UISegmentedControl *)seg {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    st.cfg[@"mirrorMode"] = @(seg.selectedSegmentIndex);
    [st saveAndBroadcast];
}

- (void)promptDeviceId {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    NSString *curId = st.cfg[@"cloudDeviceId"] ?: @"SE2-0001";
    [UIPasteboard generalPasteboard].string = curId;

    UIAlertController *a = [UIAlertController alertControllerWithTitle:[st loc:@"dev_id"]
                                                               message:[st loc:@"dev_id_msg"]
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = curId;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [a addAction:[UIAlertAction actionWithTitle:[st loc:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:[st loc:@"save"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        NSString *raw = [a.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
        NSMutableString *clean = [NSMutableString string];
        NSCharacterSet *ok = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"];
        for (NSUInteger i = 0; i < raw.length && clean.length < 32; i++) {
            unichar ch = [raw characterAtIndex:i];
            if ([ok characterIsMember:ch]) [clean appendFormat:@"%C", ch];
        }
        if (clean.length > 0) {
            st.cfg[@"cloudDeviceId"] = clean;
            [st saveAndBroadcast];
        }
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)promptCloudServerURL {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[st loc:@"cloud_url"]
                                                               message:[st loc:@"cloud_url_msg"]
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = st.cfg[@"cloudServerURL"] ?: kHomeDefaultCloudURL;
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [a addAction:[UIAlertAction actionWithTitle:[st loc:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:[st loc:@"save"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        NSString *u = [a.textFields.firstObject.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
        while ([u hasSuffix:@"/"]) u = [u substringToIndex:u.length - 1];
        st.cfg[@"cloudServerURL"] = u.length > 0 ? u : kHomeDefaultCloudURL;
        [st saveAndBroadcast];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)promptStreamURL {
    VCAMHomeStore *st = [VCAMHomeStore shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[st loc:@"stream_title"]
                                                               message:nil
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://example.com/live.m3u8";
        tf.text = st.cfg[@"streamURL"] ?: @"";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [a addAction:[UIAlertAction actionWithTitle:[st loc:@"cancel"] style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:[st loc:@"save"] style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
        NSString *u = a.textFields.firstObject.text ?: @"";
        if (![st setStreamURL:u]) {
            [weakSelf showAlert:[st loc:@"err_title"] message:[st loc:@"stream_err"]];
        }
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)presentMediaPickerForVideo:(BOOL)isVideo {
    _pickingVideo = isVideo;
    PHPickerConfiguration *cfg = [[PHPickerConfiguration alloc] init];
    cfg.selectionLimit = 1;
    cfg.filter = isVideo ? [PHPickerFilter videosFilter] : [PHPickerFilter imagesFilter];
    cfg.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:cfg];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    PHPickerResult *res = results.firstObject;
    if (!res) return;

    NSItemProvider *prov = res.itemProvider;
    BOOL isVideo = _pickingVideo;
    NSString *typeId = isVideo ? UTTypeMovie.identifier : UTTypeImage.identifier;
    if (isVideo && ![prov hasItemConformingToTypeIdentifier:typeId]) {
        typeId = UTTypeVideo.identifier;
    }

    __weak typeof(self) weakSelf = self;
    [prov loadFileRepresentationForTypeIdentifier:typeId completionHandler:^(NSURL *url, NSError *err) {
        if (url && !err) {
            NSError *impErr = nil;
            BOOL ok = [[VCAMHomeStore shared] importMediaFromURL:url isVideo:isVideo error:&impErr];
            if (!ok) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf showAlert:[[VCAMHomeStore shared] loc:@"err_title"] message:impErr.localizedDescription ?: @"Import failed"];
                });
            }
        }
    }];
}

- (void)showAlert:(NSString *)title message:(NSString *)msg {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:[[VCAMHomeStore shared] loc:@"ok"] style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

@end

#pragma mark - App Delegate (Supports vcam://pick-video & vcam://pick-image)

@interface VCAMHomeAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) VCAMHomeViewController *rootPanel;
@end

@implementation VCAMHomeAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.rootPanel = [[VCAMHomeViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:self.rootPanel];
    nav.navigationBar.prefersLargeTitles = NO;
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    return YES;
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    NSString *host = url.host.lowercaseString ?: @"";
    if ([host isEqualToString:@"pick-video"]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self.rootPanel presentMediaPickerForVideo:YES];
        });
        return YES;
    }
    if ([host isEqualToString:@"pick-image"]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self.rootPanel presentMediaPickerForVideo:NO];
        });
        return YES;
    }
    return YES;
}

@end

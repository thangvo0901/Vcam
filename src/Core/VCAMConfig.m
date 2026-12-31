#import "VCAMConfig.h"
#import <UIKit/UIKit.h>
#import <os/lock.h>

NSNotificationName const VCAMConfigDidChangeNotification = @"com.vcam.notification.configDidChange";
NSNotificationName const VCAMMediaSourceDidChangeNotification = @"com.vcam.notification.mediaSourceDidChange";

static NSString *const kVCAMKeyEnabled            = @"com.vcam.cfg.enabled";
static NSString *const kVCAMKeySourceType         = @"com.vcam.cfg.sourceType";
static NSString *const kVCAMKeyMediaFileName      = @"com.vcam.cfg.mediaFileName";
static NSString *const kVCAMKeyStreamURL          = @"com.vcam.cfg.streamURL";
static NSString *const kVCAMKeyScaleMode          = @"com.vcam.cfg.scaleMode";
static NSString *const kVCAMKeyRotationMode       = @"com.vcam.cfg.rotationMode";
static NSString *const kVCAMKeyMirrorMode         = @"com.vcam.cfg.mirrorMode";
static NSString *const kVCAMKeyZoom               = @"com.vcam.cfg.zoom";
static NSString *const kVCAMKeyOffsetX            = @"com.vcam.cfg.offsetX";
static NSString *const kVCAMKeyOffsetY            = @"com.vcam.cfg.offsetY";
static NSString *const kVCAMKeyDeliveryMode       = @"com.vcam.cfg.deliveryMode";
static NSString *const kVCAMKeyWebServerEnabled   = @"com.vcam.cfg.webServerEnabled";
static NSString *const kVCAMKeyCloudSyncEnabled   = @"com.vcam.cfg.cloudSyncEnabled";
static NSString *const kVCAMKeyCloudServerURL     = @"com.vcam.cfg.cloudServerURL";
static NSString *const kVCAMKeyCloudDeviceId      = @"com.vcam.cfg.cloudDeviceId";
static NSString *const kVCAMKeyLanguage           = @"com.vcam.cfg.language";
static NSString *const kVCAMDefaultCloudServerURL = @"https://vcam-cloud-relay.thangvo0901.workers.dev";
static NSString *const kVCAMKeyButtonPosX         = @"com.vcam.cfg.buttonPosX";
static NSString *const kVCAMKeyButtonPosY         = @"com.vcam.cfg.buttonPosY";

@implementation VCAMConfig {
    os_unfair_lock _lock;
    BOOL _enabled;
    VCAMSourceType _sourceType;
    NSString *_mediaFileName;
    NSString *_streamURLString;
    VCAMScaleMode _scaleMode;
    VCAMRotationMode _rotationMode;
    VCAMMirrorMode _mirrorMode;
    CGFloat _zoom;
    CGFloat _offsetX;
    CGFloat _offsetY;
    VCAMDeliveryMode _deliveryMode;
    BOOL _webServerEnabled;
    BOOL _cloudSyncEnabled;
    NSString *_cloudServerURL;
    NSString *_cloudDeviceId;
    VCAMLanguage _language;
    CGPoint _floatingButtonPosition;
    NSString *_storageDir;
}

+ (instancetype)shared {
    static VCAMConfig *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCAMConfig alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _storageDir = [self resolveStorageDirectory];
        [self loadFromDefaults];
    }
    return self;
}

- (NSString *)resolveStorageDirectory {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = paths.firstObject ?: NSTemporaryDirectory();
    NSString *dir = [base stringByAppendingPathComponent:@"VCAM"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return dir;
}

- (NSString *)storageDirectoryPath {
    return _storageDir;
}

- (void)loadFromDefaults {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    os_unfair_lock_lock(&_lock);
    _enabled = [defaults boolForKey:kVCAMKeyEnabled];
    _sourceType = (VCAMSourceType)[defaults integerForKey:kVCAMKeySourceType];
    _mediaFileName = [[defaults stringForKey:kVCAMKeyMediaFileName] copy];
    _streamURLString = [[defaults stringForKey:kVCAMKeyStreamURL] copy];
    _scaleMode = (VCAMScaleMode)[defaults integerForKey:kVCAMKeyScaleMode];
    _rotationMode = (VCAMRotationMode)[defaults integerForKey:kVCAMKeyRotationMode];
    _mirrorMode = (VCAMMirrorMode)[defaults integerForKey:kVCAMKeyMirrorMode];

    if ([defaults objectForKey:kVCAMKeyZoom] != nil) {
        CGFloat z = (CGFloat)[defaults doubleForKey:kVCAMKeyZoom];
        _zoom = MIN(MAX(z, 0.5), 3.0);
    } else {
        _zoom = 1.0;
    }
    _offsetX = MIN(MAX((CGFloat)[defaults doubleForKey:kVCAMKeyOffsetX], -0.85), 0.85);
    _offsetY = MIN(MAX((CGFloat)[defaults doubleForKey:kVCAMKeyOffsetY], -0.85), 0.85);

    if ([defaults objectForKey:kVCAMKeyDeliveryMode] == nil) {
        _deliveryMode = VCAMDeliveryModeOnline; // Default to Online (Cloudflare Workers + R2)
    } else {
        _deliveryMode = (VCAMDeliveryMode)[defaults integerForKey:kVCAMKeyDeliveryMode];
    }

    _webServerEnabled = [defaults boolForKey:kVCAMKeyWebServerEnabled];

    if ([defaults objectForKey:kVCAMKeyCloudSyncEnabled] == nil) {
        _cloudSyncEnabled = YES;
    } else {
        _cloudSyncEnabled = [defaults boolForKey:kVCAMKeyCloudSyncEnabled];
    }

    NSString *savedCloudURL = [defaults stringForKey:kVCAMKeyCloudServerURL];
    _cloudServerURL = (savedCloudURL.length > 0) ? [savedCloudURL copy] : kVCAMDefaultCloudServerURL;
    NSString *savedDevId = [defaults stringForKey:kVCAMKeyCloudDeviceId];
    if (savedDevId.length > 0) {
        _cloudDeviceId = [savedDevId copy];
    } else {
        // Generate a friendly unique short device code (e.g., SE2-4F8A)
        uint32_t rnd = arc4random_uniform(0xFFFF);
        _cloudDeviceId = [NSString stringWithFormat:@"SE2-%04X", rnd];
        [defaults setObject:_cloudDeviceId forKey:kVCAMKeyCloudDeviceId];
    }

    if ([defaults objectForKey:kVCAMKeyButtonPosX] != nil && [defaults objectForKey:kVCAMKeyButtonPosY] != nil) {
        _floatingButtonPosition = CGPointMake((CGFloat)[defaults doubleForKey:kVCAMKeyButtonPosX],
                                              (CGFloat)[defaults doubleForKey:kVCAMKeyButtonPosY]);
    } else {
        _floatingButtonPosition = CGPointMake(-1.0, -1.0);
    }

    if ([defaults objectForKey:kVCAMKeyLanguage] == nil) {
        NSString *preferred = NSLocale.preferredLanguages.firstObject ?: @"en";
        _language = [preferred.lowercaseString hasPrefix:@"vi"] ? VCAMLanguageVietnamese : VCAMLanguageEnglish;
    } else {
        _language = (VCAMLanguage)[defaults integerForKey:kVCAMKeyLanguage];
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)notifyConfigChanged:(BOOL)mediaChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (mediaChanged) {
            [[NSNotificationCenter defaultCenter] postNotificationName:VCAMMediaSourceDidChangeNotification object:self];
        }
        [[NSNotificationCenter defaultCenter] postNotificationName:VCAMConfigDidChangeNotification object:self];
    });
}

#pragma mark - Thread-Safe Properties

- (BOOL)enabled {
    os_unfair_lock_lock(&_lock);
    BOOL val = _enabled;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setEnabled:(BOOL)enabled {
    os_unfair_lock_lock(&_lock);
    if (_enabled == enabled) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _enabled = enabled;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kVCAMKeyEnabled];
    [self notifyConfigChanged:NO];
}

- (VCAMSourceType)sourceType {
    os_unfair_lock_lock(&_lock);
    VCAMSourceType val = _sourceType;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setSourceType:(VCAMSourceType)sourceType {
    os_unfair_lock_lock(&_lock);
    _sourceType = sourceType;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setInteger:sourceType forKey:kVCAMKeySourceType];
    [self notifyConfigChanged:YES];
}

- (nullable NSString *)mediaPath {
    os_unfair_lock_lock(&_lock);
    NSString *fileName = [_mediaFileName copy];
    os_unfair_lock_unlock(&_lock);
    if (fileName.length == 0) {
        return nil;
    }
    return [_storageDir stringByAppendingPathComponent:fileName];
}

- (void)setMediaPath:(nullable NSString *)mediaPath {
    NSString *fileName = mediaPath.lastPathComponent;
    os_unfair_lock_lock(&_lock);
    _mediaFileName = [fileName copy];
    os_unfair_lock_unlock(&_lock);

    if (fileName.length > 0) {
        [[NSUserDefaults standardUserDefaults] setObject:fileName forKey:kVCAMKeyMediaFileName];
    } else {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:kVCAMKeyMediaFileName];
    }
    [self notifyConfigChanged:YES];
}

- (nullable NSString *)streamURLString {
    os_unfair_lock_lock(&_lock);
    NSString *val = [_streamURLString copy];
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setStreamURLString:(nullable NSString *)streamURLString {
    os_unfair_lock_lock(&_lock);
    _streamURLString = [streamURLString copy];
    os_unfair_lock_unlock(&_lock);

    if (streamURLString.length > 0) {
        [[NSUserDefaults standardUserDefaults] setObject:streamURLString forKey:kVCAMKeyStreamURL];
    } else {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:kVCAMKeyStreamURL];
    }
    [self notifyConfigChanged:YES];
}

- (VCAMScaleMode)scaleMode {
    os_unfair_lock_lock(&_lock);
    VCAMScaleMode val = _scaleMode;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setScaleMode:(VCAMScaleMode)scaleMode {
    os_unfair_lock_lock(&_lock);
    _scaleMode = scaleMode;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setInteger:scaleMode forKey:kVCAMKeyScaleMode];
    [self notifyConfigChanged:NO];
}

- (VCAMRotationMode)rotationMode {
    os_unfair_lock_lock(&_lock);
    VCAMRotationMode val = _rotationMode;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setRotationMode:(VCAMRotationMode)rotationMode {
    os_unfair_lock_lock(&_lock);
    _rotationMode = rotationMode;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setInteger:rotationMode forKey:kVCAMKeyRotationMode];
    [self notifyConfigChanged:NO];
}

- (VCAMMirrorMode)mirrorMode {
    os_unfair_lock_lock(&_lock);
    VCAMMirrorMode val = _mirrorMode;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setMirrorMode:(VCAMMirrorMode)mirrorMode {
    os_unfair_lock_lock(&_lock);
    _mirrorMode = mirrorMode;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setInteger:mirrorMode forKey:kVCAMKeyMirrorMode];
    [self notifyConfigChanged:NO];
}

- (CGFloat)zoom {
    os_unfair_lock_lock(&_lock);
    CGFloat val = _zoom;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setZoom:(CGFloat)zoom {
    CGFloat clamped = MIN(MAX(zoom, 0.5), 3.0);
    os_unfair_lock_lock(&_lock);
    _zoom = clamped;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setDouble:(double)clamped forKey:kVCAMKeyZoom];
    [self notifyConfigChanged:NO];
}

- (CGFloat)offsetX {
    os_unfair_lock_lock(&_lock);
    CGFloat val = _offsetX;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setOffsetX:(CGFloat)offsetX {
    CGFloat clamped = MIN(MAX(offsetX, -0.85), 0.85);
    os_unfair_lock_lock(&_lock);
    _offsetX = clamped;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setDouble:(double)clamped forKey:kVCAMKeyOffsetX];
    [self notifyConfigChanged:NO];
}

- (CGFloat)offsetY {
    os_unfair_lock_lock(&_lock);
    CGFloat val = _offsetY;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setOffsetY:(CGFloat)offsetY {
    CGFloat clamped = MIN(MAX(offsetY, -0.85), 0.85);
    os_unfair_lock_lock(&_lock);
    _offsetY = clamped;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setDouble:(double)clamped forKey:kVCAMKeyOffsetY];
    [self notifyConfigChanged:NO];
}

- (void)resetTransform {
    os_unfair_lock_lock(&_lock);
    _scaleMode = VCAMScaleModeAspectFill;
    _rotationMode = VCAMRotationModeAuto;
    _mirrorMode = VCAMMirrorModeAuto;
    _zoom = 1.0;
    _offsetX = 0.0;
    _offsetY = 0.0;
    os_unfair_lock_unlock(&_lock);

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setInteger:VCAMScaleModeAspectFill forKey:kVCAMKeyScaleMode];
    [defaults setInteger:VCAMRotationModeAuto forKey:kVCAMKeyRotationMode];
    [defaults setInteger:VCAMMirrorModeAuto forKey:kVCAMKeyMirrorMode];
    [defaults setDouble:1.0 forKey:kVCAMKeyZoom];
    [defaults setDouble:0.0 forKey:kVCAMKeyOffsetX];
    [defaults setDouble:0.0 forKey:kVCAMKeyOffsetY];
    [self notifyConfigChanged:NO];
}

- (VCAMDeliveryMode)deliveryMode {
    os_unfair_lock_lock(&_lock);
    VCAMDeliveryMode val = _deliveryMode;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setDeliveryMode:(VCAMDeliveryMode)deliveryMode {
    os_unfair_lock_lock(&_lock);
    if (_deliveryMode == deliveryMode) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _deliveryMode = deliveryMode;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setInteger:deliveryMode forKey:kVCAMKeyDeliveryMode];
    [self notifyConfigChanged:NO];
}

- (BOOL)webServerEnabled {
    os_unfair_lock_lock(&_lock);
    BOOL val = _webServerEnabled;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setWebServerEnabled:(BOOL)webServerEnabled {
    os_unfair_lock_lock(&_lock);
    if (_webServerEnabled == webServerEnabled) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _webServerEnabled = webServerEnabled;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setBool:webServerEnabled forKey:kVCAMKeyWebServerEnabled];
    [self notifyConfigChanged:NO];
}

- (BOOL)cloudSyncEnabled {
    os_unfair_lock_lock(&_lock);
    BOOL val = _cloudSyncEnabled;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setCloudSyncEnabled:(BOOL)cloudSyncEnabled {
    os_unfair_lock_lock(&_lock);
    if (_cloudSyncEnabled == cloudSyncEnabled) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _cloudSyncEnabled = cloudSyncEnabled;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setBool:cloudSyncEnabled forKey:kVCAMKeyCloudSyncEnabled];
    [self notifyConfigChanged:NO];
}

- (nullable NSString *)cloudServerURL {
    os_unfair_lock_lock(&_lock);
    NSString *val = [_cloudServerURL copy];
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setCloudServerURL:(nullable NSString *)cloudServerURL {
    NSString *trimmed = [[cloudServerURL ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] copy];
    while ([trimmed hasSuffix:@"/"]) {
        trimmed = [trimmed substringToIndex:trimmed.length - 1];
    }
    os_unfair_lock_lock(&_lock);
    _cloudServerURL = trimmed.length > 0 ? trimmed : nil;
    os_unfair_lock_unlock(&_lock);

    if (trimmed.length > 0) {
        [[NSUserDefaults standardUserDefaults] setObject:trimmed forKey:kVCAMKeyCloudServerURL];
    } else {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:kVCAMKeyCloudServerURL];
    }
    [self notifyConfigChanged:NO];
}

- (NSString *)cloudDeviceId {
    os_unfair_lock_lock(&_lock);
    NSString *val = [_cloudDeviceId copy] ?: @"SE2-0001";
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setCloudDeviceId:(NSString *)cloudDeviceId {
    NSString *trimmed = [cloudDeviceId stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return;

    // Keep alphanumeric, '-' and '_' only for clean URL paths
    NSMutableString *clean = [NSMutableString string];
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"];
    for (NSUInteger i = 0; i < trimmed.length && clean.length < 32; i++) {
        unichar ch = [trimmed characterAtIndex:i];
        if ([allowed characterIsMember:ch]) {
            [clean appendFormat:@"%C", ch];
        }
    }
    if (clean.length == 0) return;

    os_unfair_lock_lock(&_lock);
    _cloudDeviceId = [clean copy];
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setObject:clean forKey:kVCAMKeyCloudDeviceId];
    [self notifyConfigChanged:NO];
}

- (CGPoint)floatingButtonPosition {
    os_unfair_lock_lock(&_lock);
    CGPoint p = _floatingButtonPosition;
    os_unfair_lock_unlock(&_lock);
    return p;
}

- (void)setFloatingButtonPosition:(CGPoint)pos {
    os_unfair_lock_lock(&_lock);
    _floatingButtonPosition = pos;
    os_unfair_lock_unlock(&_lock);

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setDouble:(double)pos.x forKey:kVCAMKeyButtonPosX];
    [defaults setDouble:(double)pos.y forKey:kVCAMKeyButtonPosY];
}

- (VCAMLanguage)language {
    os_unfair_lock_lock(&_lock);
    VCAMLanguage val = _language;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setLanguage:(VCAMLanguage)language {
    os_unfair_lock_lock(&_lock);
    _language = language;
    os_unfair_lock_unlock(&_lock);

    [[NSUserDefaults standardUserDefaults] setInteger:language forKey:kVCAMKeyLanguage];
    [self notifyConfigChanged:NO];
}

- (BOOL)isEffectivelyActive {
    os_unfair_lock_lock(&_lock);
    BOOL en = _enabled;
    VCAMSourceType type = _sourceType;
    NSString *fileName = [_mediaFileName copy];
    NSString *streamURL = [_streamURLString copy];
    os_unfair_lock_unlock(&_lock);

    if (!en) {
        return NO;
    }

    switch (type) {
        case VCAMSourceTypeVideo:
        case VCAMSourceTypeImage: {
            if (fileName.length == 0) return NO;
            NSString *fullPath = [_storageDir stringByAppendingPathComponent:fileName];
            return [[NSFileManager defaultManager] fileExistsAtPath:fullPath];
        }
        case VCAMSourceTypeStreamURL:
            return (streamURL.length > 0 && [NSURL URLWithString:streamURL] != nil);
        case VCAMSourceTypeNone:
        default:
            return NO;
    }
}

#pragma mark - Media Import & Cleanup

- (void)cleanupOldMediaExceptFileName:(nullable NSString *)keepFileName {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *contents = [fm contentsOfDirectoryAtPath:_storageDir error:nil];
    for (NSString *item in contents) {
        if (keepFileName && [item isEqualToString:keepFileName]) {
            continue;
        }
        [fm removeItemAtPath:[_storageDir stringByAppendingPathComponent:item] error:nil];
    }
}

- (BOOL)importVideoFromURL:(NSURL *)sourceURL error:(NSError **)error {
    if (!sourceURL) return NO;

    NSString *ext = sourceURL.pathExtension.lowercaseString;
    if (ext.length == 0) {
        ext = @"mov";
    }
    NSString *fileName = [NSString stringWithFormat:@"vcam_video_%lld.%@", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0), ext];
    NSString *destPath = [_storageDir stringByAppendingPathComponent:fileName];
    NSURL *destURL = [NSURL fileURLWithPath:destPath];

    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtURL:destURL error:nil];

    BOOL securityScoped = [sourceURL startAccessingSecurityScopedResource];
    BOOL copied = [fm copyItemAtURL:sourceURL toURL:destURL error:error];
    if (securityScoped) {
        [sourceURL stopAccessingSecurityScopedResource];
    }
    if (!copied) {
        return NO;
    }

    os_unfair_lock_lock(&_lock);
    _mediaFileName = fileName;
    _sourceType = VCAMSourceTypeVideo;
    _enabled = YES;
    os_unfair_lock_unlock(&_lock);

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:fileName forKey:kVCAMKeyMediaFileName];
    [defaults setInteger:VCAMSourceTypeVideo forKey:kVCAMKeySourceType];
    [defaults setBool:YES forKey:kVCAMKeyEnabled];

    [self cleanupOldMediaExceptFileName:fileName];
    [self notifyConfigChanged:YES];
    return YES;
}

- (BOOL)importImageFromURL:(NSURL *)sourceURL error:(NSError **)error {
    if (!sourceURL) return NO;

    NSString *ext = sourceURL.pathExtension.lowercaseString;
    if (ext.length == 0) {
        ext = @"jpg";
    }
    BOOL securityScoped = [sourceURL startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:sourceURL options:0 error:error];
    if (securityScoped) {
        [sourceURL stopAccessingSecurityScopedResource];
    }
    if (!data) {
        return NO;
    }
    return [self importImageData:data fileExtension:ext error:error];
}

- (BOOL)importImageData:(NSData *)imageData fileExtension:(NSString *)ext error:(NSError **)error {
    if (imageData.length == 0) return NO;

    NSString *safeExt = (ext.length > 0) ? ext.lowercaseString : @"jpg";
    NSString *fileName = [NSString stringWithFormat:@"vcam_image_%lld.%@", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0), safeExt];
    NSString *destPath = [_storageDir stringByAppendingPathComponent:fileName];

    BOOL written = [imageData writeToFile:destPath options:NSDataWritingAtomic error:error];
    if (!written) {
        return NO;
    }

    os_unfair_lock_lock(&_lock);
    _mediaFileName = fileName;
    _sourceType = VCAMSourceTypeImage;
    _enabled = YES;
    os_unfair_lock_unlock(&_lock);

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:fileName forKey:kVCAMKeyMediaFileName];
    [defaults setInteger:VCAMSourceTypeImage forKey:kVCAMKeySourceType];
    [defaults setBool:YES forKey:kVCAMKeyEnabled];

    [self cleanupOldMediaExceptFileName:fileName];
    [self notifyConfigChanged:YES];
    return YES;
}

- (BOOL)setActiveStreamURLString:(NSString *)urlString {
    NSString *trimmed = [urlString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSURL *url = [NSURL URLWithString:trimmed];
    if (trimmed.length == 0 || !url || url.scheme.length == 0 || url.host.length == 0) {
        return NO;
    }

    os_unfair_lock_lock(&_lock);
    _streamURLString = [trimmed copy];
    _sourceType = VCAMSourceTypeStreamURL;
    _enabled = YES;
    os_unfair_lock_unlock(&_lock);

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setObject:trimmed forKey:kVCAMKeyStreamURL];
    [defaults setInteger:VCAMSourceTypeStreamURL forKey:kVCAMKeySourceType];
    [defaults setBool:YES forKey:kVCAMKeyEnabled];

    [self notifyConfigChanged:YES];
    return YES;
}

- (void)clearSource {
    os_unfair_lock_lock(&_lock);
    _enabled = NO;
    _sourceType = VCAMSourceTypeNone;
    _mediaFileName = nil;
    _streamURLString = nil;
    os_unfair_lock_unlock(&_lock);

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:NO forKey:kVCAMKeyEnabled];
    [defaults setInteger:VCAMSourceTypeNone forKey:kVCAMKeySourceType];
    [defaults removeObjectForKey:kVCAMKeyMediaFileName];
    [defaults removeObjectForKey:kVCAMKeyStreamURL];

    [self cleanupOldMediaExceptFileName:nil];
    [self notifyConfigChanged:YES];
}

#pragma mark - Localization (VI / EN)

- (NSString *)localizedStringForKey:(NSString *)key {
    static NSDictionary<NSString *, NSArray<NSString *> *> *table = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Value format: @[ Vietnamese, English ]
        table = @{
            @"app_title":          @[ @"VCAM Điều Khiển", @"VCAM Control" ],
            @"close":              @[ @"Đóng", @"Close" ],
            @"cancel":             @[ @"Hủy", @"Cancel" ],
            @"confirm":            @[ @"Xác nhận", @"Confirm" ],
            @"ok":                 @[ @"Đồng ý", @"OK" ],
            @"status_section":     @[ @"Trạng thái trực tiếp", @"Live Status" ],
            @"source_section":     @[ @"Nguồn phát ảo", @"Virtual Source" ],
            @"transform_section":  @[ @"Xoay, Cắt & Lật hình", @"Transform & Orientation" ],
            @"interface_section":  @[ @"Giao diện & Tiện ích", @"Interface & Options" ],

            @"enable_vcam":        @[ @"Bật Camera ảo", @"Enable Virtual Camera" ],
            @"state_active":       @[ @"Đang hoạt động", @"Active" ],
            @"state_standby":      @[ @"Chờ chọn nguồn", @"No Source Selected" ],
            @"state_disabled":     @[ @"Đã tắt", @"Disabled" ],
            @"camera_front":       @[ @"Camera trước", @"Front Camera" ],
            @"camera_back":        @[ @"Camera sau", @"Back Camera" ],
            @"camera_unknown":     @[ @"Chưa mở camera", @"Camera Idle" ],
            @"resolution_label":   @[ @"Độ phân giải mục tiêu", @"Target Resolution" ],
            @"source_label":       @[ @"Nguồn hiện tại", @"Current Source" ],
            @"source_none":        @[ @"Chưa có", @"None" ],
            @"source_video":       @[ @"Video cục bộ", @"Local Video" ],
            @"source_image":       @[ @"Ảnh tĩnh", @"Static Image" ],
            @"source_stream":      @[ @"Luồng URL", @"Stream URL" ],

            @"pick_video":         @[ @"Chọn Video từ Thư viện", @"Pick Video from Photos" ],
            @"pick_image":         @[ @"Chọn Ảnh tĩnh từ Thư viện", @"Pick Image from Photos" ],
            @"enter_stream":       @[ @"Nhập URL Stream (HLS / MP4)", @"Enter Stream URL (HLS / MP4)" ],
            @"clear_source":       @[ @"Xóa nguồn & Tắt VCAM", @"Clear Source & Disable" ],

            @"stream_title":       @[ @"Nhập URL Stream", @"Enter Stream URL" ],
            @"stream_message":     @[ @"Hỗ trợ luồng HLS (.m3u8) hoặc video HTTP/HTTPS (.mp4, .mov).", @"Supports HLS (.m3u8) or HTTP/HTTPS video URLs (.mp4, .mov)." ],
            @"stream_placeholder": @[ @"https://example.com/live.m3u8", @"https://example.com/live.m3u8" ],
            @"stream_invalid":     @[ @"URL không hợp lệ. Vui lòng nhập URL đầy đủ có http:// hoặc https://.", @"Invalid URL. Please enter a full URL starting with http:// or https://." ],

            @"scale_mode":         @[ @"Chế độ khung hình", @"Scale / Crop Mode" ],
            @"scale_fill":         @[ @"Cắt vừa (Fill)", @"Fill" ],
            @"scale_fit":          @[ @"Vừa khung (Fit)", @"Fit" ],
            @"scale_stretch":      @[ @"Kéo giãn", @"Stretch" ],

            @"rotation_mode":      @[ @"Xoay khung hình", @"Rotation" ],
            @"rot_auto":           @[ @"Tự động", @"Auto" ],

            @"mirror_mode":        @[ @"Lật ảnh (Mirror)", @"Mirror / Flip" ],
            @"mirror_auto":        @[ @"Tự động", @"Auto" ],
            @"mirror_off":         @[ @"Tắt", @"Off" ],
            @"mirror_h":           @[ @"Ngang", @"H-Flip" ],
            @"mirror_v":           @[ @"Dọc", @"V-Flip" ],

            @"float_hint":         @[ @"Chạm nút camera (VCAM) để mở bảng điều khiển. Nhấn giữ nút camera để bật/tắt nhanh. Kéo nút để di chuyển tự do tới vị trí bất kỳ trên màn hình.", @"Tap the VCAM button to open controls. Long-press it to quick-toggle ON/OFF. Drag it freely anywhere on screen." ],
            @"language_label":     @[ @"Ngôn ngữ", @"Language" ],

            @"import_error_title": @[ @"Lỗi tải tệp", @"Import Error" ],
            @"import_error_msg":   @[ @"Không thể nhập tệp media đã chọn.", @"Failed to import the selected media file." ],
            @"quick_toggled_on":   @[ @"VCAM: Đã bật", @"VCAM: Enabled" ],
            @"quick_toggled_off":  @[ @"VCAM: Đã tắt", @"VCAM: Disabled" ],

            @"web_section":        @[ @"Điều khiển từ PC qua Web (Wi-Fi / USB)", @"PC Web Control (Wi-Fi / USB)" ],
            @"web_enable":         @[ @"Bật máy chủ Web (Wi-Fi LAN)", @"Enable Web Server (Wi-Fi LAN)" ],
            @"web_address":        @[ @"Mở trên trình duyệt PC", @"Open in PC Browser" ],
            @"web_not_connected":  @[ @"Chưa kết nối Wi-Fi LAN", @"Not Connected to Wi-Fi LAN" ],
            @"web_copied":         @[ @"Đã sao chép!", @"Copied!" ],
            @"web_hint":           @[ @"Kết nối PC và iPhone cùng mạng Wi-Fi, sau đó nhập địa chỉ trên vào trình duyệt PC để kéo thả ảnh/video trực tiếp.", @"Connect PC and iPhone to the same Wi-Fi, then open the URL above in your PC browser to drag & drop media." ],

            @"mode_iphone":        @[ @"iPhone", @"iPhone" ],
            @"mode_wifi":          @[ @"Wi-Fi", @"Wi-Fi" ],
            @"mode_online":        @[ @"Online", @"Online" ],
            @"cloud_enable":       @[ @"Bật đồng bộ Online (Cloudflare)", @"Enable Online Sync (Cloudflare)" ],
            @"cloud_server_label": @[ @"URL Server Cloudflare", @"Cloudflare Server URL" ],
            @"cloud_server_empty": @[ @"Chạm để nhập https://...workers.dev", @"Tap to enter https://...workers.dev" ],
            @"cloud_server_msg":   @[ @"Nhập địa chỉ Cloudflare Worker của bạn (ví dụ: https://vcam-cloud-relay.xxx.workers.dev).", @"Enter your Cloudflare Worker URL (e.g., https://vcam-cloud-relay.xxx.workers.dev)." ],
            @"cloud_device_label": @[ @"Mã máy (Device ID)", @"Device ID" ],
            @"cloud_device_msg":   @[ @"Đặt mã riêng cho từng khách (ví dụ: khach1, khach2, khach3). Nhập đúng mã này trên Web để điều khiển máy này.", @"Set a unique ID per customer (e.g., khach1, khach2, khach3). Enter this ID on the Web panel to control this device." ],
            @"cloud_status_label": @[ @"Trạng thái đồng bộ", @"Sync Status" ],
            @"cloud_hint":         @[ @"Mặc định chạy qua Cloudflare Online (không cần Wi-Fi, không cần cáp USB, 0% xung đột 3uTools). Mở URL Server trên trình duyệt PC, nhập đúng Mã máy để gửi ảnh/video xuống iPhone qua 3G/4G.", @"Online mode uses Cloudflare Workers + R2 (works over 3G/4G, zero USB/3uTools conflicts). Open your Server URL on PC, enter this Device ID, and push media instantly." ],
            @"cloud_st_off":       @[ @"Đang tắt đồng bộ Online", @"Online sync disabled" ],
            @"cloud_st_no_url":    @[ @"Chưa nhập URL Server Cloudflare", @"Cloudflare Server URL not set" ],
            @"cloud_st_waiting":   @[ @"Đang kết nối Cloudflare...", @"Connecting to Cloudflare..." ],
            @"cloud_st_synced":    @[ @"Đã kết nối • Sẵn sàng nhận từ Web", @"Connected • Ready for Web push" ],
            @"cloud_st_downloading":@[ @"Đang tải tệp mới từ Cloud...", @"Downloading new media from Cloud..." ],
            @"cloud_st_error":     @[ @"Lỗi kết nối máy chủ", @"Server connection error" ],
            @"done":               @[ @"Xong", @"Done" ],
            @"advanced_section":   @[ @"Tùy chỉnh nâng cao", @"Advanced Controls" ],
            @"zoom_label":         @[ @"Thu phóng (Zoom)", @"Manual Zoom" ],
            @"reset_transform":    @[ @"Đặt lại tâm & góc xoay", @"Reset Position & Rotation" ],
        };
    });

    NSArray<NSString *> *pair = table[key];
    if (!pair) {
        return key;
    }
    NSUInteger idx = (self.language == VCAMLanguageVietnamese) ? 0 : 1;
    return pair[idx];
}

@end

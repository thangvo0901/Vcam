#import "VCAMConfig.h"
#import <UIKit/UIKit.h>
#import <os/lock.h>
#import <sys/stat.h>
#import <unistd.h>

NSString *const VCAMDarwinConfigChangedNotification = @"com.vcam.darwin.configChanged";
NSString *const VCAMSharedStorageDirectory          = @"/var/mobile/Media/VCAM";
NSString *const VCAMSharedConfigFilePath            = @"/var/mobile/Media/VCAM/config.json";

NSNotificationName const VCAMConfigDidChangeNotification      = @"com.vcam.notification.configDidChange";
NSNotificationName const VCAMMediaSourceDidChangeNotification = @"com.vcam.notification.mediaSourceDidChange";

static NSString *const kVCAMKeyEnabled               = @"com.vcam.cfg.enabled";
static NSString *const kVCAMKeyFloatingButtonEnabled = @"com.vcam.cfg.floatingButtonEnabled";
static NSString *const kVCAMKeySourceType            = @"com.vcam.cfg.sourceType";
static NSString *const kVCAMKeyMediaFileName         = @"com.vcam.cfg.mediaFileName";
static NSString *const kVCAMKeyMediaVersion          = @"com.vcam.cfg.mediaVersion";
static NSString *const kVCAMKeyStreamURL             = @"com.vcam.cfg.streamURL";
static NSString *const kVCAMKeyScaleMode             = @"com.vcam.cfg.scaleMode";
static NSString *const kVCAMKeyRotationMode          = @"com.vcam.cfg.rotationMode";
static NSString *const kVCAMKeyMirrorMode            = @"com.vcam.cfg.mirrorMode";
static NSString *const kVCAMKeyZoom                  = @"com.vcam.cfg.zoom";
static NSString *const kVCAMKeyOffsetX               = @"com.vcam.cfg.offsetX";
static NSString *const kVCAMKeyOffsetY               = @"com.vcam.cfg.offsetY";
static NSString *const kVCAMKeyDeliveryMode          = @"com.vcam.cfg.deliveryMode";
static NSString *const kVCAMKeyWebServerEnabled      = @"com.vcam.cfg.webServerEnabled";
static NSString *const kVCAMKeyCloudSyncEnabled      = @"com.vcam.cfg.cloudSyncEnabled";
static NSString *const kVCAMKeyCloudServerURL        = @"com.vcam.cfg.cloudServerURL";
static NSString *const kVCAMKeyCloudDeviceId         = @"com.vcam.cfg.cloudDeviceId";
static NSString *const kVCAMKeyLanguage              = @"com.vcam.cfg.language";
static NSString *const kVCAMDefaultCloudServerURL    = @"https://vcam-cloud-relay.thangvo0901.workers.dev";
static NSString *const kVCAMKeyButtonPosX            = @"com.vcam.cfg.buttonPosX";
static NSString *const kVCAMKeyButtonPosY            = @"com.vcam.cfg.buttonPosY";

static uint64_t VCAMCurrentTimestampMs(void) {
    return (uint64_t)([[NSDate date] timeIntervalSince1970] * 1000.0);
}

static void VCAMDarwinConfigCallback(CFNotificationCenterRef center,
                                     void *observer,
                                     CFNotificationName name,
                                     const void *object,
                                     CFDictionaryRef userInfo) {
    VCAMConfig *cfg = (__bridge VCAMConfig *)observer;
    if (cfg && cfg.processRole == VCAMProcessRoleSpringBoard) {
        [cfg reloadFromSharedConfigIfNewer];
    }
}

@implementation VCAMConfig {
    os_unfair_lock _lock;
    VCAMProcessRole _processRole;
    BOOL _enabled;
    BOOL _floatingButtonEnabled;
    VCAMSourceType _sourceType;
    NSString *_mediaFileName;
    NSString *_resolvedMediaPathOverride; // Used by ClientApp when media is directly readable or cached
    uint64_t _mediaVersion;
    uint64_t _configUpdatedAt;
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

        NSString *bid = [NSBundle mainBundle].bundleIdentifier ?: @"";
        if ([bid isEqualToString:@"com.apple.springboard"]) {
            _processRole = VCAMProcessRoleSpringBoard;
        } else if ([bid isEqualToString:@"com.vcam.app"]) {
            _processRole = VCAMProcessRoleStandaloneApp;
        } else {
            _processRole = VCAMProcessRoleClientApp;
        }

        _storageDir = [self resolveStorageDirectory];
        [self loadInitialState];

        if (_processRole == VCAMProcessRoleSpringBoard) {
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                (__bridge const void *)self,
                VCAMDarwinConfigCallback,
                (__bridge CFStringRef)VCAMDarwinConfigChangedNotification,
                NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
        }
    }
    return self;
}

- (VCAMProcessRole)processRole {
    return _processRole;
}

- (NSString *)resolveStorageDirectory {
    NSFileManager *fm = [NSFileManager defaultManager];

    if (_processRole == VCAMProcessRoleSpringBoard || _processRole == VCAMProcessRoleStandaloneApp) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:VCAMSharedStorageDirectory isDirectory:&isDir] || !isDir) {
            [fm createDirectoryAtPath:VCAMSharedStorageDirectory
          withIntermediateDirectories:YES
                           attributes:@{ NSFilePosixPermissions: @(0755) }
                                error:nil];
        }
        chmod(VCAMSharedStorageDirectory.fileSystemRepresentation, 0755);
        if ([fm isWritableFileAtPath:VCAMSharedStorageDirectory]) {
            return VCAMSharedStorageDirectory;
        }
    }

    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = paths.firstObject ?: NSTemporaryDirectory();
    NSString *dir = [base stringByAppendingPathComponent:@"VCAM"];
    if (![fm fileExistsAtPath:dir]) {
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return dir;
}

- (NSString *)storageDirectoryPath {
    return _storageDir;
}

- (void)loadInitialState {
    // 1. Start with clean defaults
    os_unfair_lock_lock(&_lock);
    _enabled = NO;
    _floatingButtonEnabled = YES; // Always show floating VCAM button by default when enabled
    _sourceType = VCAMSourceTypeNone;
    _mediaFileName = nil;
    _resolvedMediaPathOverride = nil;
    _mediaVersion = 0;
    _configUpdatedAt = 0;
    _streamURLString = nil;
    _scaleMode = VCAMScaleModeAspectFill;
    _rotationMode = VCAMRotationModeAuto;
    _mirrorMode = VCAMMirrorModeAuto;
    _zoom = 1.0;
    _offsetX = 0.0;
    _offsetY = 0.0;
    _deliveryMode = VCAMDeliveryModeOnline;
    _webServerEnabled = NO;
    _cloudSyncEnabled = YES;
    _cloudServerURL = kVCAMDefaultCloudServerURL;
    _floatingButtonPosition = CGPointMake(-1.0, -1.0);
    NSString *preferred = NSLocale.preferredLanguages.firstObject ?: @"en";
    _language = [preferred.lowercaseString hasPrefix:@"vi"] ? VCAMLanguageVietnamese : VCAMLanguageEnglish;
    os_unfair_lock_unlock(&_lock);

    // 2. For SpringBoard / StandaloneApp, load from shared config.json if present; else migrate NSUserDefaults
    if (_processRole == VCAMProcessRoleSpringBoard || _processRole == VCAMProcessRoleStandaloneApp) {
        BOOL loadedShared = [self loadFromSharedJSONFileInternal:YES];
        if (!loadedShared) {
            [self loadFromLocalDefaults];
            // Ensure single permanent Device ID for this iPhone
            os_unfair_lock_lock(&_lock);
            if (_cloudDeviceId.length == 0) {
                uint32_t rnd = arc4random_uniform(0xFFFF);
                _cloudDeviceId = [NSString stringWithFormat:@"SE2-%04X", rnd];
            }
            os_unfair_lock_unlock(&_lock);
            [self persistSharedConfigAndBroadcast:NO];
        }
    } else {
        // ClientApp: try direct read of shared config.json immediately (0ms for Camera.app etc.)
        [self loadFromSharedJSONFileInternal:NO];
    }
}

- (void)loadFromLocalDefaults {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    os_unfair_lock_lock(&_lock);
    _enabled = [defaults boolForKey:kVCAMKeyEnabled];
    if ([defaults objectForKey:kVCAMKeyFloatingButtonEnabled] != nil) {
        _floatingButtonEnabled = [defaults boolForKey:kVCAMKeyFloatingButtonEnabled];
    } else {
        _floatingButtonEnabled = YES;
    }
    _sourceType = (VCAMSourceType)[defaults integerForKey:kVCAMKeySourceType];
    _mediaFileName = [[defaults stringForKey:kVCAMKeyMediaFileName] copy];
    _mediaVersion = (uint64_t)[[defaults objectForKey:kVCAMKeyMediaVersion] unsignedLongLongValue];
    _streamURLString = [[defaults stringForKey:kVCAMKeyStreamURL] copy];
    _scaleMode = (VCAMScaleMode)[defaults integerForKey:kVCAMKeyScaleMode];
    _rotationMode = (VCAMRotationMode)[defaults integerForKey:kVCAMKeyRotationMode];
    _mirrorMode = (VCAMMirrorMode)[defaults integerForKey:kVCAMKeyMirrorMode];
    if ([defaults objectForKey:kVCAMKeyZoom] != nil) {
        _zoom = MIN(MAX((CGFloat)[defaults doubleForKey:kVCAMKeyZoom], 0.5), 3.0);
    }
    _offsetX = MIN(MAX((CGFloat)[defaults doubleForKey:kVCAMKeyOffsetX], -0.85), 0.85);
    _offsetY = MIN(MAX((CGFloat)[defaults doubleForKey:kVCAMKeyOffsetY], -0.85), 0.85);
    if ([defaults objectForKey:kVCAMKeyDeliveryMode] != nil) {
        _deliveryMode = (VCAMDeliveryMode)[defaults integerForKey:kVCAMKeyDeliveryMode];
    }
    _webServerEnabled = [defaults boolForKey:kVCAMKeyWebServerEnabled];
    if ([defaults objectForKey:kVCAMKeyCloudSyncEnabled] != nil) {
        _cloudSyncEnabled = [defaults boolForKey:kVCAMKeyCloudSyncEnabled];
    }
    NSString *savedURL = [defaults stringForKey:kVCAMKeyCloudServerURL];
    if (savedURL.length > 0) _cloudServerURL = [savedURL copy];
    NSString *savedDevId = [defaults stringForKey:kVCAMKeyCloudDeviceId];
    if (savedDevId.length > 0) _cloudDeviceId = [savedDevId copy];
    if ([defaults objectForKey:kVCAMKeyButtonPosX] != nil && [defaults objectForKey:kVCAMKeyButtonPosY] != nil) {
        _floatingButtonPosition = CGPointMake((CGFloat)[defaults doubleForKey:kVCAMKeyButtonPosX],
                                              (CGFloat)[defaults doubleForKey:kVCAMKeyButtonPosY]);
    }
    if ([defaults objectForKey:kVCAMKeyLanguage] != nil) {
        _language = (VCAMLanguage)[defaults integerForKey:kVCAMKeyLanguage];
    }
    os_unfair_lock_unlock(&_lock);
}

- (BOOL)loadFromSharedJSONFileInternal:(BOOL)isMaster {
    NSData *data = [NSData dataWithContentsOfFile:VCAMSharedConfigFilePath];
    if (data.length == 0) {
        return NO;
    }
    NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![dict isKindOfClass:[NSDictionary class]]) {
        return NO;
    }

    NSString *directMediaPath = nil;
    NSString *fileName = [dict[@"mediaFileName"] isKindOfClass:[NSString class]] ? dict[@"mediaFileName"] : nil;
    if (!isMaster && fileName.length > 0) {
        NSString *candidate = [VCAMSharedStorageDirectory stringByAppendingPathComponent:fileName];
        if (access(candidate.fileSystemRepresentation, R_OK) == 0) {
            directMediaPath = candidate;
        }
    }

    [self applyDictionaryInternal:dict resolvedMediaPath:directMediaPath notify:NO];
    return YES;
}

- (void)reloadFromSharedConfigIfNewer {
    NSData *data = [NSData dataWithContentsOfFile:VCAMSharedConfigFilePath];
    if (data.length == 0) return;
    NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![dict isKindOfClass:[NSDictionary class]]) return;

    uint64_t diskUpdatedAt = [dict[@"updatedAt"] unsignedLongLongValue];
    os_unfair_lock_lock(&_lock);
    uint64_t curUpdatedAt = _configUpdatedAt;
    os_unfair_lock_unlock(&_lock);

    if (diskUpdatedAt > 0 && diskUpdatedAt <= curUpdatedAt) {
        return; // Already up to date (prevents Darwin echo loop)
    }

    [self applyDictionaryInternal:dict resolvedMediaPath:nil notify:YES];
}

- (void)applyGlobalSnapshot:(NSDictionary *)snapshot resolvedMediaPath:(nullable NSString *)resolvedMediaPath {
    if (![snapshot isKindOfClass:[NSDictionary class]]) return;
    [self applyDictionaryInternal:snapshot resolvedMediaPath:resolvedMediaPath notify:YES];
}

- (void)applyDictionaryInternal:(NSDictionary *)dict
              resolvedMediaPath:(nullable NSString *)resolvedMediaPath
                         notify:(BOOL)shouldNotify {
    BOOL mediaChanged = NO;
    BOOL anythingChanged = NO;

    os_unfair_lock_lock(&_lock);
    BOOL newEnabled = dict[@"enabled"] != nil ? [dict[@"enabled"] boolValue] : _enabled;
    BOOL newFloating = dict[@"floatingButtonEnabled"] != nil ? [dict[@"floatingButtonEnabled"] boolValue] : _floatingButtonEnabled;
    VCAMSourceType newType = dict[@"sourceType"] != nil ? (VCAMSourceType)[dict[@"sourceType"] integerValue] : _sourceType;

    NSString *newFileName = _mediaFileName;
    if (dict[@"mediaFileName"] != nil) {
        NSString *s = [dict[@"mediaFileName"] isKindOfClass:[NSString class]] ? dict[@"mediaFileName"] : @"";
        newFileName = s.length > 0 ? [s copy] : nil;
    }

    uint64_t newMediaVer = dict[@"mediaVersion"] != nil ? [dict[@"mediaVersion"] unsignedLongLongValue] : _mediaVersion;

    NSString *newStream = _streamURLString;
    if (dict[@"streamURL"] != nil) {
        NSString *s = [dict[@"streamURL"] isKindOfClass:[NSString class]] ? dict[@"streamURL"] : @"";
        newStream = s.length > 0 ? [s copy] : nil;
    }

    VCAMScaleMode newScale = dict[@"scaleMode"] != nil ? (VCAMScaleMode)[dict[@"scaleMode"] integerValue] : _scaleMode;
    VCAMRotationMode newRot = dict[@"rotationMode"] != nil ? (VCAMRotationMode)[dict[@"rotationMode"] integerValue] : _rotationMode;
    VCAMMirrorMode newMir = dict[@"mirrorMode"] != nil ? (VCAMMirrorMode)[dict[@"mirrorMode"] integerValue] : _mirrorMode;
    CGFloat newZoom = dict[@"zoom"] != nil ? MIN(MAX((CGFloat)[dict[@"zoom"] doubleValue], 0.5), 3.0) : _zoom;
    CGFloat newOffX = dict[@"offsetX"] != nil ? MIN(MAX((CGFloat)[dict[@"offsetX"] doubleValue], -0.85), 0.85) : _offsetX;
    CGFloat newOffY = dict[@"offsetY"] != nil ? MIN(MAX((CGFloat)[dict[@"offsetY"] doubleValue], -0.85), 0.85) : _offsetY;

    VCAMDeliveryMode newDelivery = dict[@"deliveryMode"] != nil ? (VCAMDeliveryMode)[dict[@"deliveryMode"] integerValue] : _deliveryMode;
    BOOL newWeb = dict[@"webServerEnabled"] != nil ? [dict[@"webServerEnabled"] boolValue] : _webServerEnabled;
    BOOL newCloud = dict[@"cloudSyncEnabled"] != nil ? [dict[@"cloudSyncEnabled"] boolValue] : _cloudSyncEnabled;

    NSString *newCloudURL = _cloudServerURL;
    if ([dict[@"cloudServerURL"] isKindOfClass:[NSString class]]) {
        NSString *u = dict[@"cloudServerURL"];
        newCloudURL = u.length > 0 ? [u copy] : kVCAMDefaultCloudServerURL;
    }
    NSString *newDevId = _cloudDeviceId;
    if ([dict[@"cloudDeviceId"] isKindOfClass:[NSString class]]) {
        NSString *d = dict[@"cloudDeviceId"];
        if (d.length > 0) newDevId = [d copy];
    }
    VCAMLanguage newLang = dict[@"language"] != nil ? (VCAMLanguage)[dict[@"language"] integerValue] : _language;

    CGPoint newBtnPos = _floatingButtonPosition;
    if (dict[@"buttonPosX"] != nil && dict[@"buttonPosY"] != nil) {
        newBtnPos = CGPointMake((CGFloat)[dict[@"buttonPosX"] doubleValue], (CGFloat)[dict[@"buttonPosY"] doubleValue]);
    }

    uint64_t newUpdatedAt = dict[@"updatedAt"] != nil ? [dict[@"updatedAt"] unsignedLongLongValue] : _configUpdatedAt;

    BOOL sameFile = (_mediaFileName == newFileName) || [_mediaFileName isEqualToString:newFileName];
    BOOL sameStream = (_streamURLString == newStream) || [_streamURLString isEqualToString:newStream];
    BOOL sameResolved = (_resolvedMediaPathOverride == resolvedMediaPath) || [_resolvedMediaPathOverride isEqualToString:resolvedMediaPath];

    if (_sourceType != newType || !sameFile || _mediaVersion != newMediaVer || !sameStream ||
        (resolvedMediaPath != nil && !sameResolved)) {
        mediaChanged = YES;
        anythingChanged = YES;
    }

    if (_enabled != newEnabled || _floatingButtonEnabled != newFloating ||
        _scaleMode != newScale || _rotationMode != newRot || _mirrorMode != newMir ||
        fabs(_zoom - newZoom) > 0.0005 || fabs(_offsetX - newOffX) > 0.0005 || fabs(_offsetY - newOffY) > 0.0005 ||
        _deliveryMode != newDelivery || _webServerEnabled != newWeb || _cloudSyncEnabled != newCloud ||
        _language != newLang ||
        !([_cloudServerURL ?: @"" isEqualToString:newCloudURL ?: @""]) ||
        !([_cloudDeviceId ?: @"" isEqualToString:newDevId ?: @""]) ||
        fabs(_floatingButtonPosition.x - newBtnPos.x) > 0.5 || fabs(_floatingButtonPosition.y - newBtnPos.y) > 0.5) {
        anythingChanged = YES;
    }

    _enabled = newEnabled;
    _floatingButtonEnabled = newFloating;
    _sourceType = newType;
    _mediaFileName = newFileName;
    if (resolvedMediaPath != nil || newType == VCAMSourceTypeNone || newType == VCAMSourceTypeStreamURL) {
        _resolvedMediaPathOverride = [resolvedMediaPath copy];
    }
    _mediaVersion = newMediaVer;
    _streamURLString = newStream;
    _scaleMode = newScale;
    _rotationMode = newRot;
    _mirrorMode = newMir;
    _zoom = newZoom;
    _offsetX = newOffX;
    _offsetY = newOffY;
    _deliveryMode = newDelivery;
    _webServerEnabled = newWeb;
    _cloudSyncEnabled = newCloud;
    _cloudServerURL = newCloudURL;
    _cloudDeviceId = newDevId;
    _language = newLang;
    _floatingButtonPosition = newBtnPos;
    if (newUpdatedAt > _configUpdatedAt) {
        _configUpdatedAt = newUpdatedAt;
    }
    os_unfair_lock_unlock(&_lock);

    if (shouldNotify && (anythingChanged || mediaChanged)) {
        [self notifyLocalObservers:mediaChanged];
    }
}

- (NSDictionary *)exportGlobalDictionary {
    os_unfair_lock_lock(&_lock);
    NSDictionary *dict = @{
        @"enabled": @(_enabled),
        @"floatingButtonEnabled": @(_floatingButtonEnabled),
        @"sourceType": @(_sourceType),
        @"mediaFileName": _mediaFileName ?: @"",
        @"mediaVersion": @(_mediaVersion),
        @"streamURL": _streamURLString ?: @"",
        @"scaleMode": @(_scaleMode),
        @"rotationMode": @(_rotationMode),
        @"mirrorMode": @(_mirrorMode),
        @"zoom": @((double)_zoom),
        @"offsetX": @((double)_offsetX),
        @"offsetY": @((double)_offsetY),
        @"deliveryMode": @(_deliveryMode),
        @"webServerEnabled": @(_webServerEnabled),
        @"cloudSyncEnabled": @(_cloudSyncEnabled),
        @"cloudServerURL": _cloudServerURL ?: kVCAMDefaultCloudServerURL,
        @"cloudDeviceId": _cloudDeviceId ?: @"SE2-0001",
        @"language": @(_language),
        @"buttonPosX": @((double)_floatingButtonPosition.x),
        @"buttonPosY": @((double)_floatingButtonPosition.y),
        @"updatedAt": @(_configUpdatedAt),
    };
    os_unfair_lock_unlock(&_lock);
    return dict;
}

- (void)persistSharedConfigAndBroadcast:(BOOL)broadcast {
    if (_processRole == VCAMProcessRoleClientApp) {
        return; // Client apps never overwrite global master config
    }

    uint64_t nowMs = VCAMCurrentTimestampMs();
    os_unfair_lock_lock(&_lock);
    if (nowMs <= _configUpdatedAt) nowMs = _configUpdatedAt + 1;
    _configUpdatedAt = nowMs;
    os_unfair_lock_unlock(&_lock);

    NSDictionary *dict = [self exportGlobalDictionary];
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (data.length > 0) {
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:VCAMSharedStorageDirectory]) {
            [fm createDirectoryAtPath:VCAMSharedStorageDirectory
          withIntermediateDirectories:YES
                           attributes:@{ NSFilePosixPermissions: @(0755) }
                                error:nil];
        }
        [data writeToFile:VCAMSharedConfigFilePath options:NSDataWritingAtomic error:nil];
        chmod(VCAMSharedConfigFilePath.fileSystemRepresentation, 0644);
    }

    // Also mirror key settings to local NSUserDefaults as backup
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setBool:[dict[@"enabled"] boolValue] forKey:kVCAMKeyEnabled];
    [defaults setBool:[dict[@"floatingButtonEnabled"] boolValue] forKey:kVCAMKeyFloatingButtonEnabled];
    [defaults setInteger:[dict[@"sourceType"] integerValue] forKey:kVCAMKeySourceType];
    [defaults setObject:dict[@"mediaFileName"] forKey:kVCAMKeyMediaFileName];
    [defaults setObject:dict[@"mediaVersion"] forKey:kVCAMKeyMediaVersion];
    [defaults setObject:dict[@"streamURL"] forKey:kVCAMKeyStreamURL];
    [defaults setInteger:[dict[@"scaleMode"] integerValue] forKey:kVCAMKeyScaleMode];
    [defaults setInteger:[dict[@"rotationMode"] integerValue] forKey:kVCAMKeyRotationMode];
    [defaults setInteger:[dict[@"mirrorMode"] integerValue] forKey:kVCAMKeyMirrorMode];
    [defaults setDouble:[dict[@"zoom"] doubleValue] forKey:kVCAMKeyZoom];
    [defaults setDouble:[dict[@"offsetX"] doubleValue] forKey:kVCAMKeyOffsetX];
    [defaults setDouble:[dict[@"offsetY"] doubleValue] forKey:kVCAMKeyOffsetY];
    [defaults setInteger:[dict[@"deliveryMode"] integerValue] forKey:kVCAMKeyDeliveryMode];
    [defaults setBool:[dict[@"webServerEnabled"] boolValue] forKey:kVCAMKeyWebServerEnabled];
    [defaults setBool:[dict[@"cloudSyncEnabled"] boolValue] forKey:kVCAMKeyCloudSyncEnabled];
    [defaults setObject:dict[@"cloudServerURL"] forKey:kVCAMKeyCloudServerURL];
    [defaults setObject:dict[@"cloudDeviceId"] forKey:kVCAMKeyCloudDeviceId];
    [defaults setInteger:[dict[@"language"] integerValue] forKey:kVCAMKeyLanguage];
    [defaults setDouble:[dict[@"buttonPosX"] doubleValue] forKey:kVCAMKeyButtonPosX];
    [defaults setDouble:[dict[@"buttonPosY"] doubleValue] forKey:kVCAMKeyButtonPosY];

    if (broadcast) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)VCAMDarwinConfigChangedNotification,
            NULL,
            NULL,
            true);
    }
}

- (void)notifyLocalObservers:(BOOL)mediaChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (mediaChanged) {
            [[NSNotificationCenter defaultCenter] postNotificationName:VCAMMediaSourceDidChangeNotification object:self];
        }
        [[NSNotificationCenter defaultCenter] postNotificationName:VCAMConfigDidChangeNotification object:self];
    });
}

- (void)notifyConfigChanged:(BOOL)mediaChanged {
    [self persistSharedConfigAndBroadcast:YES];
    [self notifyLocalObservers:mediaChanged];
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
    [self notifyConfigChanged:NO];
}

- (BOOL)floatingButtonEnabled {
    os_unfair_lock_lock(&_lock);
    BOOL val = _floatingButtonEnabled;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (void)setFloatingButtonEnabled:(BOOL)floatingButtonEnabled {
    os_unfair_lock_lock(&_lock);
    if (_floatingButtonEnabled == floatingButtonEnabled) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _floatingButtonEnabled = floatingButtonEnabled;
    os_unfair_lock_unlock(&_lock);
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
    [self notifyConfigChanged:YES];
}

- (nullable NSString *)mediaFileName {
    os_unfair_lock_lock(&_lock);
    NSString *fileName = [_mediaFileName copy];
    os_unfair_lock_unlock(&_lock);
    return fileName;
}

- (void)setMediaFileName:(nullable NSString *)mediaFileName {
    os_unfair_lock_lock(&_lock);
    _mediaFileName = [mediaFileName copy];
    os_unfair_lock_unlock(&_lock);
    [self notifyConfigChanged:YES];
}

- (uint64_t)mediaVersion {
    os_unfair_lock_lock(&_lock);
    uint64_t v = _mediaVersion;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)setMediaVersion:(uint64_t)mediaVersion {
    os_unfair_lock_lock(&_lock);
    _mediaVersion = mediaVersion;
    os_unfair_lock_unlock(&_lock);
    [self notifyConfigChanged:YES];
}

- (nullable NSString *)mediaPath {
    os_unfair_lock_lock(&_lock);
    NSString *overridePath = [_resolvedMediaPathOverride copy];
    NSString *fileName = [_mediaFileName copy];
    os_unfair_lock_unlock(&_lock);

    if (overridePath.length > 0) {
        return overridePath;
    }
    if (fileName.length == 0) {
        return nil;
    }
    return [_storageDir stringByAppendingPathComponent:fileName];
}

- (void)setMediaPath:(nullable NSString *)mediaPath {
    NSString *fileName = mediaPath.lastPathComponent;
    os_unfair_lock_lock(&_lock);
    _mediaFileName = [fileName copy];
    _resolvedMediaPathOverride = nil;
    _mediaVersion = VCAMCurrentTimestampMs();
    os_unfair_lock_unlock(&_lock);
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
    [self persistSharedConfigAndBroadcast:NO];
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
    [self notifyConfigChanged:NO];
}

- (BOOL)isEffectivelyActive {
    os_unfair_lock_lock(&_lock);
    BOOL en = _enabled;
    VCAMSourceType type = _sourceType;
    NSString *overridePath = [_resolvedMediaPathOverride copy];
    NSString *fileName = [_mediaFileName copy];
    NSString *streamURL = [_streamURLString copy];
    os_unfair_lock_unlock(&_lock);

    if (!en) {
        return NO;
    }

    switch (type) {
        case VCAMSourceTypeVideo:
        case VCAMSourceTypeImage: {
            NSString *fullPath = overridePath.length > 0
                ? overridePath
                : (fileName.length > 0 ? [_storageDir stringByAppendingPathComponent:fileName] : nil);
            if (fullPath.length == 0) return NO;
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
        if ([item isEqualToString:@"config.json"]) {
            continue;
        }
        if (keepFileName && [item isEqualToString:keepFileName]) {
            continue;
        }
        [fm removeItemAtPath:[_storageDir stringByAppendingPathComponent:item] error:nil];
    }
}

- (BOOL)importVideoFromURL:(NSURL *)sourceURL error:(NSError **)error {
    if (!sourceURL) return NO;

    NSString *ext = sourceURL.pathExtension.lowercaseString;
    if (ext.length == 0) ext = @"mov";

    uint64_t ver = VCAMCurrentTimestampMs();
    NSString *fileName = [NSString stringWithFormat:@"vcam_video_%llu.%@", ver, ext];
    NSString *destPath = [_storageDir stringByAppendingPathComponent:fileName];
    NSURL *destURL = [NSURL fileURLWithPath:destPath];

    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtURL:destURL error:nil];

    BOOL securityScoped = [sourceURL startAccessingSecurityScopedResource];
    BOOL copied = [fm copyItemAtURL:sourceURL toURL:destURL error:error];
    if (securityScoped) {
        [sourceURL stopAccessingSecurityScopedResource];
    }
    if (!copied) return NO;

    chmod(destPath.fileSystemRepresentation, 0644);

    os_unfair_lock_lock(&_lock);
    _mediaFileName = fileName;
    _resolvedMediaPathOverride = nil;
    _mediaVersion = ver;
    _sourceType = VCAMSourceTypeVideo;
    _enabled = YES;
    os_unfair_lock_unlock(&_lock);

    [self cleanupOldMediaExceptFileName:fileName];
    [self notifyConfigChanged:YES];
    return YES;
}

- (BOOL)importImageFromURL:(NSURL *)sourceURL error:(NSError **)error {
    if (!sourceURL) return NO;

    NSString *ext = sourceURL.pathExtension.lowercaseString;
    if (ext.length == 0) ext = @"jpg";

    BOOL securityScoped = [sourceURL startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:sourceURL options:0 error:error];
    if (securityScoped) {
        [sourceURL stopAccessingSecurityScopedResource];
    }
    if (!data) return NO;
    return [self importImageData:data fileExtension:ext error:error];
}

- (BOOL)importImageData:(NSData *)imageData fileExtension:(NSString *)ext error:(NSError **)error {
    if (imageData.length == 0) return NO;

    NSString *safeExt = (ext.length > 0) ? ext.lowercaseString : @"jpg";
    uint64_t ver = VCAMCurrentTimestampMs();
    NSString *fileName = [NSString stringWithFormat:@"vcam_image_%llu.%@", ver, safeExt];
    NSString *destPath = [_storageDir stringByAppendingPathComponent:fileName];

    BOOL written = [imageData writeToFile:destPath options:NSDataWritingAtomic error:error];
    if (!written) return NO;

    chmod(destPath.fileSystemRepresentation, 0644);

    os_unfair_lock_lock(&_lock);
    _mediaFileName = fileName;
    _resolvedMediaPathOverride = nil;
    _mediaVersion = ver;
    _sourceType = VCAMSourceTypeImage;
    _enabled = YES;
    os_unfair_lock_unlock(&_lock);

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
    _mediaVersion = VCAMCurrentTimestampMs();
    _enabled = YES;
    os_unfair_lock_unlock(&_lock);

    [self notifyConfigChanged:YES];
    return YES;
}

- (void)clearSource {
    os_unfair_lock_lock(&_lock);
    _enabled = NO;
    _sourceType = VCAMSourceTypeNone;
    _mediaFileName = nil;
    _resolvedMediaPathOverride = nil;
    _mediaVersion = VCAMCurrentTimestampMs();
    _streamURLString = nil;
    os_unfair_lock_unlock(&_lock);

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
            @"app_title":              @[ @"VCAM Điều Khiển", @"VCAM Control" ],
            @"close":                  @[ @"Đóng", @"Close" ],
            @"cancel":                 @[ @"Hủy", @"Cancel" ],
            @"confirm":                @[ @"Xác nhận", @"Confirm" ],
            @"ok":                     @[ @"Đồng ý", @"OK" ],
            @"status_section":         @[ @"Trạng thái trực tiếp", @"Live Status" ],
            @"source_section":         @[ @"Nguồn phát ảo", @"Virtual Source" ],
            @"transform_section":      @[ @"Xoay, Cắt & Lật hình", @"Transform & Orientation" ],
            @"interface_section":      @[ @"Giao diện & Tiện ích", @"Interface & Options" ],

            @"enable_vcam":            @[ @"Bật Camera ảo", @"Enable Virtual Camera" ],
            @"floating_button_toggle": @[ @"Hiện nút tròn VCAM trên màn hình", @"Show Floating VCAM Button" ],
            @"open_vcam_app":          @[ @"Mở ứng dụng VCAM", @"Open VCAM App" ],
            @"global_mode_desc":       @[ @"Áp dụng chung cho Camera & tất cả ứng dụng", @"Applies globally to Camera & all apps" ],
            @"state_active":           @[ @"Đang hoạt động", @"Active" ],
            @"state_standby":          @[ @"Chờ chọn nguồn", @"No Source Selected" ],
            @"state_disabled":         @[ @"Đã tắt", @"Disabled" ],
            @"camera_front":           @[ @"Camera trước", @"Front Camera" ],
            @"camera_back":            @[ @"Camera sau", @"Back Camera" ],
            @"camera_unknown":         @[ @"Chưa mở camera", @"Camera Idle" ],
            @"resolution_label":       @[ @"Độ phân giải mục tiêu", @"Target Resolution" ],
            @"source_label":           @[ @"Nguồn hiện tại", @"Current Source" ],
            @"source_none":            @[ @"Chưa có", @"None" ],
            @"source_video":           @[ @"Video cục bộ", @"Local Video" ],
            @"source_image":           @[ @"Ảnh tĩnh", @"Static Image" ],
            @"source_stream":          @[ @"Luồng URL", @"Stream URL" ],

            @"pick_video":             @[ @"Chọn Video từ Thư viện", @"Pick Video from Photos" ],
            @"pick_image":             @[ @"Chọn Ảnh tĩnh từ Thư viện", @"Pick Image from Photos" ],
            @"enter_stream":           @[ @"Nhập URL Stream (HLS / MP4)", @"Enter Stream URL (HLS / MP4)" ],
            @"clear_source":           @[ @"Xóa nguồn & Tắt VCAM", @"Clear Source & Disable" ],

            @"stream_title":           @[ @"Nhập URL Stream", @"Enter Stream URL" ],
            @"stream_message":         @[ @"Hỗ trợ luồng HLS (.m3u8) hoặc video HTTP/HTTPS (.mp4, .mov).", @"Supports HLS (.m3u8) or HTTP/HTTPS video URLs (.mp4, .mov)." ],
            @"stream_placeholder":     @[ @"https://example.com/live.m3u8", @"https://example.com/live.m3u8" ],
            @"stream_invalid":         @[ @"URL không hợp lệ. Vui lòng nhập URL đầy đủ có http:// hoặc https://.", @"Invalid URL. Please enter a full URL starting with http:// or https://." ],

            @"scale_mode":             @[ @"Chế độ khung hình", @"Scale / Crop Mode" ],
            @"scale_fill":             @[ @"Cắt vừa (Fill)", @"Fill" ],
            @"scale_fit":              @[ @"Vừa khung (Fit)", @"Fit" ],
            @"scale_stretch":          @[ @"Kéo giãn", @"Stretch" ],

            @"rotation_mode":          @[ @"Xoay khung hình", @"Rotation" ],
            @"rot_auto":               @[ @"Tự động", @"Auto" ],

            @"mirror_mode":            @[ @"Lật ảnh (Mirror)", @"Mirror / Flip" ],
            @"mirror_auto":            @[ @"Tự động", @"Auto" ],
            @"mirror_off":             @[ @"Tắt", @"Off" ],
            @"mirror_h":               @[ @"Ngang", @"H-Flip" ],
            @"mirror_v":               @[ @"Dọc", @"V-Flip" ],

            @"float_hint":             @[ @"Chạm nút tròn VCAM để mở bảng điều khiển. Nhấn giữ để bật/tắt nhanh. Kéo tự do tới vị trí bất kỳ trên toàn màn hình.", @"Tap the VCAM button to open controls. Long-press to quick-toggle ON/OFF. Drag freely anywhere on screen." ],
            @"language_label":         @[ @"Ngôn ngữ", @"Language" ],

            @"import_error_title":     @[ @"Lỗi tải tệp", @"Import Error" ],
            @"import_error_msg":       @[ @"Không thể nhập tệp media đã chọn.", @"Failed to import the selected media file." ],
            @"quick_toggled_on":       @[ @"VCAM: Đã bật (Toàn máy)", @"VCAM: Enabled (Global)" ],
            @"quick_toggled_off":      @[ @"VCAM: Đã tắt", @"VCAM: Disabled" ],

            @"web_section":            @[ @"Điều khiển từ PC qua Web (Wi-Fi / USB)", @"PC Web Control (Wi-Fi / USB)" ],
            @"web_enable":             @[ @"Bật máy chủ Web (Wi-Fi LAN)", @"Enable Web Server (Wi-Fi LAN)" ],
            @"web_address":            @[ @"Mở trên trình duyệt PC", @"Open in PC Browser" ],
            @"web_not_connected":      @[ @"Chưa kết nối Wi-Fi LAN", @"Not Connected to Wi-Fi LAN" ],
            @"web_copied":             @[ @"Đã sao chép!", @"Copied!" ],
            @"web_hint":               @[ @"Kết nối PC và iPhone cùng mạng Wi-Fi, sau đó nhập địa chỉ trên vào trình duyệt PC để kéo thả ảnh/video trực tiếp.", @"Connect PC and iPhone to the same Wi-Fi, then open the URL above in your PC browser to drag & drop media." ],

            @"mode_iphone":            @[ @"iPhone", @"iPhone" ],
            @"mode_wifi":              @[ @"Wi-Fi", @"Wi-Fi" ],
            @"mode_online":            @[ @"Online", @"Online" ],
            @"cloud_enable":           @[ @"Bật đồng bộ Online (Cloudflare)", @"Enable Online Sync (Cloudflare)" ],
            @"cloud_server_label":     @[ @"URL Server Cloudflare", @"Cloudflare Server URL" ],
            @"cloud_server_empty":     @[ @"Chạm để nhập https://...workers.dev", @"Tap to enter https://...workers.dev" ],
            @"cloud_server_msg":       @[ @"Nhập địa chỉ Cloudflare Worker của bạn (ví dụ: https://vcam-cloud-relay.xxx.workers.dev).", @"Enter your Cloudflare Worker URL (e.g., https://vcam-cloud-relay.xxx.workers.dev)." ],
            @"cloud_device_label":     @[ @"Mã máy (Device ID)", @"Device ID" ],
            @"cloud_device_msg":       @[ @"Mã máy duy nhất dùng chung cho toàn bộ ứng dụng trên iPhone này. Nhập đúng mã này trên Web để điều khiển.", @"Single unique Device ID shared across all apps on this iPhone. Enter this code on the Web panel." ],
            @"cloud_status_label":     @[ @"Trạng thái đồng bộ", @"Sync Status" ],
            @"cloud_hint":             @[ @"Đồng bộ toàn máy qua Cloudflare Online (hoạt động trên Camera & mọi ứng dụng, dùng được 3G/4G/Wi-Fi).", @"System-wide Online sync via Cloudflare (works on Camera & all apps over 3G/4G/Wi-Fi)." ],
            @"cloud_st_off":           @[ @"Đang tắt đồng bộ Online", @"Online sync disabled" ],
            @"cloud_st_no_url":        @[ @"Chưa nhập URL Server Cloudflare", @"Cloudflare Server URL not set" ],
            @"cloud_st_waiting":       @[ @"Đang kết nối Cloudflare...", @"Connecting to Cloudflare..." ],
            @"cloud_st_synced":        @[ @"Đã kết nối • Sẵn sàng nhận từ Web", @"Connected • Ready for Web push" ],
            @"cloud_st_downloading":   @[ @"Đang tải tệp mới từ Cloud...", @"Downloading new media from Cloud..." ],
            @"cloud_st_error":         @[ @"Lỗi kết nối máy chủ", @"Server connection error" ],
            @"done":                   @[ @"Xong", @"Done" ],
            @"advanced_section":       @[ @"Tùy chỉnh nâng cao", @"Advanced Controls" ],
            @"zoom_label":             @[ @"Thu phóng (Zoom)", @"Manual Zoom" ],
            @"reset_transform":        @[ @"Đặt lại tâm & góc xoay", @"Reset Position & Rotation" ],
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

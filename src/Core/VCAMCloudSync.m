#import "VCAMCloudSync.h"
#import "VCAMConfig.h"
#import "VCAMSessionState.h"
#import <UIKit/UIKit.h>
#import <os/lock.h>

NSNotificationName const VCAMCloudSyncStateDidChangeNotification = @"com.vcam.notification.cloudSyncStateDidChange";

static NSString *const kVCAMKeyLastCloudMediaVer  = @"com.vcam.cloud.lastMediaVersion";
static NSString *const kVCAMKeyLastCloudConfigVer = @"com.vcam.cloud.lastConfigVersion";
static NSString *const kVCAMKeyLastCloudTargetKey = @"com.vcam.cloud.lastTargetKey";

@implementation VCAMCloudSync {
    os_unfair_lock _lock;
    NSURLSession *_session;
    dispatch_source_t _pollTimer;
    dispatch_queue_t _syncQueue;
    BOOL _inBackground;
    BOOL _pollInFlight;
    BOOL _downloadInFlight;
    VCAMCloudSyncStatus _status;
    NSString *_lastErrorDetail;
    long long _lastMediaVersion;
    long long _lastConfigVersion;
    NSString *_lastTargetKey;
}

+ (instancetype)shared {
    static VCAMCloudSync *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCAMCloudSync alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _syncQueue = dispatch_queue_create("com.vcam.cloudsync.queue", DISPATCH_QUEUE_SERIAL);

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 12.0;
        cfg.timeoutIntervalForResource = 180.0;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        _session = [NSURLSession sessionWithConfiguration:cfg];

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        _lastMediaVersion = [[defaults objectForKey:kVCAMKeyLastCloudMediaVer] longLongValue];
        _lastConfigVersion = [[defaults objectForKey:kVCAMKeyLastCloudConfigVer] longLongValue];
        _lastTargetKey = [[defaults stringForKey:kVCAMKeyLastCloudTargetKey] copy] ?: @"";
        _status = VCAMCloudSyncStatusDisabled;

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(handleConfigChanged:) name:VCAMConfigDidChangeNotification object:nil];
        [nc addObserver:self selector:@selector(handleDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [nc addObserver:self selector:@selector(handleWillEnterForeground:) name:UIApplicationWillEnterForegroundNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self stopTimerOnQueue];
}

- (VCAMCloudSyncStatus)status {
    os_unfair_lock_lock(&_lock);
    VCAMCloudSyncStatus s = _status;
    os_unfair_lock_unlock(&_lock);
    return s;
}

- (NSString *)statusText {
    os_unfair_lock_lock(&_lock);
    VCAMCloudSyncStatus s = _status;
    NSString *err = [_lastErrorDetail copy];
    os_unfair_lock_unlock(&_lock);

    switch (s) {
        case VCAMCloudSyncStatusDisabled:    return VCAMLoc(@"cloud_st_off");
        case VCAMCloudSyncStatusNoServerURL: return VCAMLoc(@"cloud_st_no_url");
        case VCAMCloudSyncStatusConnecting:  return VCAMLoc(@"cloud_st_waiting");
        case VCAMCloudSyncStatusConnected:   return VCAMLoc(@"cloud_st_synced");
        case VCAMCloudSyncStatusDownloading: return VCAMLoc(@"cloud_st_downloading");
        case VCAMCloudSyncStatusError:
            return err.length > 0 ? [NSString stringWithFormat:@"%@ (%@)", VCAMLoc(@"cloud_st_error"), err] : VCAMLoc(@"cloud_st_error");
    }
    return @"";
}

- (void)setStatus:(VCAMCloudSyncStatus)status errorDetail:(nullable NSString *)detail {
    os_unfair_lock_lock(&_lock);
    BOOL changed = (_status != status) || (detail != nil && ![detail isEqualToString:_lastErrorDetail]);
    _status = status;
    _lastErrorDetail = [detail copy];
    os_unfair_lock_unlock(&_lock);

    if (changed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] postNotificationName:VCAMCloudSyncStateDidChangeNotification object:self];
        });
    }
}

#pragma mark - Lifecycle & Timer

- (void)handleConfigChanged:(NSNotification *)note {
    [self syncWithConfig];
}

- (void)handleDidEnterBackground:(NSNotification *)note {
    if ([VCAMConfig shared].processRole == VCAMProcessRoleSpringBoard) {
        return; // SpringBoard Master Hub keeps Cloudflare Online sync active 24/7
    }
    dispatch_async(_syncQueue, ^{
        self->_inBackground = YES;
        [self stopTimerOnQueue];
    });
}

- (void)handleWillEnterForeground:(NSNotification *)note {
    dispatch_async(_syncQueue, ^{
        self->_inBackground = NO;
        [self evaluateAndSyncOnQueue:NO];
    });
}

- (void)syncWithConfig {
    dispatch_async(_syncQueue, ^{
        [self evaluateAndSyncOnQueue:NO];
    });
}

- (void)syncNowWithForceReload:(BOOL)forceReload {
    dispatch_async(_syncQueue, ^{
        if (forceReload) {
            self->_lastMediaVersion = 0;
            self->_lastConfigVersion = 0;
        }
        [self evaluateAndSyncOnQueue:YES];
    });
}

- (void)stopTimerOnQueue {
    if (_pollTimer) {
        dispatch_source_cancel(_pollTimer);
        _pollTimer = nil;
    }
}

- (void)startTimerOnQueue {
    if (_pollTimer) return;
    _pollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _syncQueue);
    dispatch_source_set_timer(_pollTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                              (uint64_t)(3.0 * NSEC_PER_SEC),
                              (uint64_t)(0.5 * NSEC_PER_SEC));
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_pollTimer, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (s) [s pollServerOnQueue];
    });
    dispatch_resume(_pollTimer);
}

- (void)evaluateAndSyncOnQueue:(BOOL)triggerImmediate {
    VCAMConfig *cfg = [VCAMConfig shared];
    if (_inBackground || cfg.deliveryMode != VCAMDeliveryModeOnline || !cfg.cloudSyncEnabled) {
        [self stopTimerOnQueue];
        [self setStatus:VCAMCloudSyncStatusDisabled errorDetail:nil];
        return;
    }

    NSString *serverURL = cfg.cloudServerURL;
    if (serverURL.length == 0 || ![serverURL.lowercaseString hasPrefix:@"http"]) {
        [self stopTimerOnQueue];
        [self setStatus:VCAMCloudSyncStatusNoServerURL errorDetail:nil];
        return;
    }

    NSString *targetKey = [NSString stringWithFormat:@"%@|%@", serverURL, cfg.cloudDeviceId];
    if (![targetKey isEqualToString:_lastTargetKey]) {
        _lastTargetKey = targetKey;
        _lastMediaVersion = 0;
        _lastConfigVersion = 0;
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setObject:targetKey forKey:kVCAMKeyLastCloudTargetKey];
        [defaults setObject:@0 forKey:kVCAMKeyLastCloudMediaVer];
        [defaults setObject:@0 forKey:kVCAMKeyLastCloudConfigVer];
        triggerImmediate = YES;
    }

    if (self.status == VCAMCloudSyncStatusDisabled || self.status == VCAMCloudSyncStatusNoServerURL) {
        [self setStatus:VCAMCloudSyncStatusConnecting errorDetail:nil];
    }

    BOOL wasStopped = (_pollTimer == nil);
    [self startTimerOnQueue];
    if (wasStopped || triggerImmediate) {
        [self pollServerOnQueue];
    }
}

#pragma mark - Cloudflare Worker Polling & Media Download

- (void)pollServerOnQueue {
    if (_inBackground || _pollInFlight || _downloadInFlight) return;

    VCAMConfig *cfg = [VCAMConfig shared];
    if (cfg.deliveryMode != VCAMDeliveryModeOnline || !cfg.cloudSyncEnabled) return;

    NSString *baseURL = cfg.cloudServerURL;
    NSString *devId = cfg.cloudDeviceId;
    if (baseURL.length == 0 || devId.length == 0) return;

    VCAMSessionState *st = [VCAMSessionState shared];
    NSString *cam = @"idle";
    if (st.cameraPosition == AVCaptureDevicePositionFront) cam = @"front";
    else if (st.cameraPosition == AVCaptureDevicePositionBack) cam = @"back";

    CGSize res = st.targetResolution;
    NSString *fmt = [VCAMSessionState stringForPixelFormat:st.targetPixelFormat];
    NSString *urlStr = [NSString stringWithFormat:@"%@/api/device/%@/state?hb=1&cam=%@&w=%ld&h=%ld&fmt=%@",
                        baseURL, devId, cam, (long)res.width, (long)res.height, fmt];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return;

    _pollInFlight = YES;
    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [_session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        dispatch_async(s->_syncQueue, ^{
            s->_pollInFlight = NO;
            if (error || !data) {
                [s setStatus:VCAMCloudSyncStatusError errorDetail:error.localizedDescription];
                return;
            }
            NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
            if (http && http.statusCode != 200) {
                [s setStatus:VCAMCloudSyncStatusError errorDetail:[NSString stringWithFormat:@"HTTP %ld", (long)http.statusCode]];
                return;
            }

            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![json isKindOfClass:[NSDictionary class]] || ![json[@"ok"] boolValue]) {
                [s setStatus:VCAMCloudSyncStatusError errorDetail:@"Invalid JSON"];
                return;
            }

            NSDictionary *state = json[@"state"];
            if (![state isKindOfClass:[NSDictionary class]]) {
                [s setStatus:VCAMCloudSyncStatusConnected errorDetail:nil];
                return;
            }

            [s applyRemoteStateOnQueue:state baseURL:baseURL deviceId:devId];
        });
    }];
    [task resume];
}

- (void)applyRemoteStateOnQueue:(NSDictionary *)state baseURL:(NSString *)baseURL deviceId:(NSString *)devId {
    VCAMConfig *cfg = [VCAMConfig shared];
    long long remoteCfgVer = [state[@"configVersion"] longLongValue];
    long long remoteMediaVer = [state[@"mediaVersion"] longLongValue];
    NSInteger remoteSourceType = [state[@"sourceType"] integerValue];

    // 1. Apply transform / zoom / pan / enable / stream / clear config updates
    if (remoteCfgVer > _lastConfigVersion) {
        if (state[@"scaleMode"])    cfg.scaleMode = (VCAMScaleMode)[state[@"scaleMode"] integerValue];
        if (state[@"rotationMode"]) cfg.rotationMode = (VCAMRotationMode)[state[@"rotationMode"] integerValue];
        if (state[@"mirrorMode"])   cfg.mirrorMode = (VCAMMirrorMode)[state[@"mirrorMode"] integerValue];
        if (state[@"zoom"] != nil)    cfg.zoom = (CGFloat)[state[@"zoom"] doubleValue];
        if (state[@"offsetX"] != nil) cfg.offsetX = (CGFloat)[state[@"offsetX"] doubleValue];
        if (state[@"offsetY"] != nil) cfg.offsetY = (CGFloat)[state[@"offsetY"] doubleValue];

        if (remoteSourceType == VCAMSourceTypeNone) {
            [cfg clearSource];
        } else if (remoteSourceType == VCAMSourceTypeStreamURL) {
            NSString *streamURL = [state[@"streamURL"] isKindOfClass:[NSString class]] ? state[@"streamURL"] : nil;
            if (streamURL.length > 0) {
                [cfg setActiveStreamURLString:streamURL];
            }
        }

        if (state[@"enabled"] != nil) {
            cfg.enabled = [state[@"enabled"] boolValue];
        }

        _lastConfigVersion = remoteCfgVer;
        [[NSUserDefaults standardUserDefaults] setObject:@(remoteCfgVer) forKey:kVCAMKeyLastCloudConfigVer];
    }

    // 2. Download new video/image from Cloudflare R2 if mediaVersion advanced
    BOOL hasMedia = [state[@"hasMedia"] boolValue];
    if (hasMedia && remoteMediaVer > _lastMediaVersion &&
        (remoteSourceType == VCAMSourceTypeVideo || remoteSourceType == VCAMSourceTypeImage)) {
        NSString *ext = [state[@"mediaExt"] isKindOfClass:[NSString class]] ? state[@"mediaExt"] : (remoteSourceType == VCAMSourceTypeImage ? @"jpg" : @"mp4");
        BOOL isVideo = (remoteSourceType == VCAMSourceTypeVideo);
        [self downloadMediaOnQueueFromBaseURL:baseURL
                                     deviceId:devId
                                 mediaVersion:remoteMediaVer
                                      isVideo:isVideo
                                    extension:ext];
        return;
    }

    [self setStatus:VCAMCloudSyncStatusConnected errorDetail:nil];
}

- (void)downloadMediaOnQueueFromBaseURL:(NSString *)baseURL
                               deviceId:(NSString *)devId
                           mediaVersion:(long long)mediaVersion
                                isVideo:(BOOL)isVideo
                              extension:(NSString *)ext {
    NSString *urlStr = [NSString stringWithFormat:@"%@/api/device/%@/media?v=%lld", baseURL, devId, mediaVersion];
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return;

    _downloadInFlight = YES;
    [self setStatus:VCAMCloudSyncStatusDownloading errorDetail:nil];

    __weak typeof(self) weakSelf = self;
    NSURLSessionDownloadTask *dl = [_session downloadTaskWithURL:url completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;

        // Move temp file immediately before Apple deletes `location` upon handler return
        NSString *safeExt = (ext.length > 0) ? ext : (isVideo ? @"mp4" : @"jpg");
        NSString *stagedPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"vcam_cloud_%lld.%@", mediaVersion, safeExt]];
        NSURL *stagedURL = [NSURL fileURLWithPath:stagedPath];
        BOOL stagedOK = NO;

        if (!error && location) {
            NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
            if (!http || http.statusCode == 200) {
                NSFileManager *fm = [NSFileManager defaultManager];
                [fm removeItemAtURL:stagedURL error:nil];
                stagedOK = [fm moveItemAtURL:location toURL:stagedURL error:nil];
            }
        }

        dispatch_async(s->_syncQueue, ^{
            s->_downloadInFlight = NO;
            if (!stagedOK) {
                [s setStatus:VCAMCloudSyncStatusError errorDetail:error.localizedDescription ?: @"Download failed"];
                return;
            }

            NSError *importErr = nil;
            BOOL imported = isVideo
                ? [[VCAMConfig shared] importVideoFromURL:stagedURL error:&importErr]
                : [[VCAMConfig shared] importImageFromURL:stagedURL error:&importErr];
            [[NSFileManager defaultManager] removeItemAtURL:stagedURL error:nil];

            if (imported) {
                s->_lastMediaVersion = mediaVersion;
                [[NSUserDefaults standardUserDefaults] setObject:@(mediaVersion) forKey:kVCAMKeyLastCloudMediaVer];
                [s setStatus:VCAMCloudSyncStatusConnected errorDetail:nil];
            } else {
                [s setStatus:VCAMCloudSyncStatusError errorDetail:importErr.localizedDescription ?: @"Import failed"];
            }
        });
    }];
    [dl resume];
}

@end

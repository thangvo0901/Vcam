#import "VCAMGlobalClientSync.h"
#import "VCAMConfig.h"
#import "VCAMSessionState.h"
#import <UIKit/UIKit.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>

static const uint16_t kVCAMLocalHubPort = 8899;

static void VCAMClientDarwinCallback(CFNotificationCenterRef center,
                                     void *observer,
                                     CFNotificationName name,
                                     const void *object,
                                     CFDictionaryRef userInfo) {
    VCAMGlobalClientSync *sync = (__bridge VCAMGlobalClientSync *)observer;
    if (sync) {
        [sync syncNow];
    }
}

static int VCAMConnectLocalHub(uint16_t port, int timeoutSec) {
    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) return -1;

    int yes = 1;
    setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));

    struct timeval tv;
    tv.tv_sec = timeoutSec;
    tv.tv_usec = 0;
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);

    if (connect(sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(sock);
        return -1;
    }
    return sock;
}

static BOOL VCAMLoopbackSendAll(int sock, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t rem = len;
    while (rem > 0) {
        ssize_t n = send(sock, p, rem, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (n == 0) return NO;
        p += n;
        rem -= (size_t)n;
    }
    return YES;
}

static NSData *_Nullable VCAMLoopbackHTTPRequest(NSString *method,
                                                 NSString *path,
                                                 NSData *_Nullable body,
                                                 NSInteger *outStatusCode) {
    if (outStatusCode) *outStatusCode = 0;
    int sock = VCAMConnectLocalHub(kVCAMLocalHubPort, 2);
    if (sock < 0) return nil;

    NSUInteger bodyLen = body ? body.length : 0;
    NSString *req = [NSString stringWithFormat:
        @"%@ %@ HTTP/1.1\r\n"
         "Host: 127.0.0.1\r\n"
         "Content-Type: application/json\r\n"
         "Content-Length: %lu\r\n"
         "Connection: close\r\n\r\n",
        method, path, (unsigned long)bodyLen];
    NSData *reqData = [req dataUsingEncoding:NSUTF8StringEncoding];
    if (!VCAMLoopbackSendAll(sock, reqData.bytes, reqData.length)) {
        close(sock);
        return nil;
    }
    if (bodyLen > 0 && !VCAMLoopbackSendAll(sock, body.bytes, bodyLen)) {
        close(sock);
        return nil;
    }

    NSMutableData *raw = [NSMutableData dataWithCapacity:4096];
    uint8_t buf[8192];
    while (raw.length < 512 * 1024) {
        ssize_t n = recv(sock, buf, sizeof(buf), 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        [raw appendBytes:buf length:(NSUInteger)n];
    }
    close(sock);

    NSData *delim = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange r = [raw rangeOfData:delim options:0 range:NSMakeRange(0, raw.length)];
    if (r.location == NSNotFound) return nil;

    NSString *headerStr = [[NSString alloc] initWithData:[raw subdataWithRange:NSMakeRange(0, r.location)] encoding:NSUTF8StringEncoding];
    NSArray<NSString *> *firstLine = [[headerStr componentsSeparatedByString:@"\r\n"].firstObject componentsSeparatedByString:@" "];
    if (firstLine.count >= 2 && outStatusCode) {
        *outStatusCode = [firstLine[1] integerValue];
    }

    NSUInteger bodyOffset = r.location + r.length;
    if (bodyOffset >= raw.length) return [NSData data];
    return [raw subdataWithRange:NSMakeRange(bodyOffset, raw.length - bodyOffset)];
}

static BOOL VCAMLoopbackDownloadMediaToPath(NSString *destPath) {
    int sock = VCAMConnectLocalHub(kVCAMLocalHubPort, 15);
    if (sock < 0) return NO;

    const char *req = "GET /api/media HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    if (!VCAMLoopbackSendAll(sock, req, strlen(req))) {
        close(sock);
        return NO;
    }

    NSMutableData *headerBuf = [NSMutableData dataWithCapacity:2048];
    NSData *delim = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange delimRange = NSMakeRange(NSNotFound, 0);
    uint8_t chunk[32768];

    while (headerBuf.length < 16384) {
        ssize_t n = recv(sock, chunk, sizeof(chunk), 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(sock);
            return NO;
        }
        if (n == 0) break;
        [headerBuf appendBytes:chunk length:(NSUInteger)n];
        delimRange = [headerBuf rangeOfData:delim options:0 range:NSMakeRange(0, headerBuf.length)];
        if (delimRange.location != NSNotFound) break;
    }

    if (delimRange.location == NSNotFound) {
        close(sock);
        return NO;
    }

    NSString *headerStr = [[NSString alloc] initWithData:[headerBuf subdataWithRange:NSMakeRange(0, delimRange.location)] encoding:NSUTF8StringEncoding];
    NSArray<NSString *> *firstLine = [[headerStr componentsSeparatedByString:@"\r\n"].firstObject componentsSeparatedByString:@" "];
    NSInteger statusCode = (firstLine.count >= 2) ? [firstLine[1] integerValue] : 0;
    if (statusCode != 200) {
        close(sock);
        return NO;
    }

    NSString *tmpPath = [destPath stringByAppendingString:@".tmp"];
    int fd = open(tmpPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        close(sock);
        return NO;
    }

    NSUInteger initOff = delimRange.location + delimRange.length;
    uint64_t totalWritten = 0;
    BOOL ok = YES;

    if (initOff < headerBuf.length) {
        const uint8_t *p = (const uint8_t *)headerBuf.bytes + initOff;
        size_t rem = headerBuf.length - initOff;
        while (rem > 0) {
            ssize_t w = write(fd, p, rem);
            if (w < 0) {
                if (errno == EINTR) continue;
                ok = NO;
                break;
            }
            p += w;
            rem -= (size_t)w;
            totalWritten += (uint64_t)w;
        }
    }

    while (ok) {
        ssize_t n = recv(sock, chunk, sizeof(chunk), 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = NO;
            break;
        }
        if (n == 0) break;
        const uint8_t *p = chunk;
        size_t rem = (size_t)n;
        while (rem > 0) {
            ssize_t w = write(fd, p, rem);
            if (w < 0) {
                if (errno == EINTR) continue;
                ok = NO;
                break;
            }
            p += w;
            rem -= (size_t)w;
            totalWritten += (uint64_t)w;
        }
    }

    close(fd);
    close(sock);

    if (!ok || totalWritten == 0) {
        unlink(tmpPath.fileSystemRepresentation);
        return NO;
    }

    unlink(destPath.fileSystemRepresentation);
    if (rename(tmpPath.fileSystemRepresentation, destPath.fileSystemRepresentation) != 0) {
        unlink(tmpPath.fileSystemRepresentation);
        return NO;
    }
    return YES;
}

@implementation VCAMGlobalClientSync {
    dispatch_queue_t _syncQueue;
    dispatch_source_t _timer;
    BOOL _started;
    BOOL _syncInFlight;
    uint64_t _cachedMediaVersion;
    NSString *_cachedLocalMediaPath;
}

+ (instancetype)shared {
    static VCAMGlobalClientSync *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCAMGlobalClientSync alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _syncQueue = dispatch_queue_create("com.vcam.globalclientsync", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)start {
    if ([VCAMConfig shared].processRole != VCAMProcessRoleClientApp) {
        return;
    }
    if (_started) return;
    _started = YES;

    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self,
        VCAMClientDarwinCallback,
        (__bridge CFStringRef)VCAMDarwinConfigChangedNotification,
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleBecomeActive:)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];

    // Lightweight periodic timer (3s) when camera is running for telemetry & fallback sync
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _syncQueue);
    dispatch_source_set_timer(_timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                              (uint64_t)(3.0 * NSEC_PER_SEC),
                              (uint64_t)(0.5 * NSEC_PER_SEC));
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_timer, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        if ([VCAMSessionState shared].cameraRunning) {
            [s syncOnQueue];
            [s pushTelemetryOnQueue];
        }
    });
    dispatch_resume(_timer);

    [self syncNow];
}

- (void)handleBecomeActive:(NSNotification *)note {
    [self syncNow];
}

- (void)syncNow {
    if ([VCAMConfig shared].processRole != VCAMProcessRoleClientApp) return;
    dispatch_async(_syncQueue, ^{
        [self syncOnQueue];
    });
}

- (void)pushTelemetryNow {
    if ([VCAMConfig shared].processRole != VCAMProcessRoleClientApp) return;
    dispatch_async(_syncQueue, ^{
        [self pushTelemetryOnQueue];
    });
}

- (void)cleanupOldCachedMediaExcept:(nullable NSString *)keepName {
    NSString *dir = [VCAMConfig shared].storageDirectoryPath;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *item in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if (keepName && [item isEqualToString:keepName]) continue;
        [fm removeItemAtPath:[dir stringByAppendingPathComponent:item] error:nil];
    }
}

- (void)syncOnQueue {
    if (_syncInFlight) return;
    _syncInFlight = YES;

    @autoreleasepool {
        VCAMConfig *cfg = [VCAMConfig shared];

        // Channel 1: Direct shared file read (0ms for Camera.app & non-sandboxed processes)
        NSData *directData = [NSData dataWithContentsOfFile:VCAMSharedConfigFilePath];
        if (directData.length > 0) {
            NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:directData options:0 error:nil];
            if ([dict isKindOfClass:[NSDictionary class]]) {
                VCAMSourceType srcType = (VCAMSourceType)[dict[@"sourceType"] integerValue];
                NSString *fileName = [dict[@"mediaFileName"] isKindOfClass:[NSString class]] ? dict[@"mediaFileName"] : @"";
                if (srcType == VCAMSourceTypeVideo || srcType == VCAMSourceTypeImage) {
                    NSString *sharedFile = fileName.length > 0 ? [VCAMSharedStorageDirectory stringByAppendingPathComponent:fileName] : nil;
                    if (sharedFile && access(sharedFile.fileSystemRepresentation, R_OK) == 0) {
                        [cfg applyGlobalSnapshot:dict resolvedMediaPath:sharedFile];
                        _syncInFlight = NO;
                        return;
                    }
                } else {
                    [cfg applyGlobalSnapshot:dict resolvedMediaPath:nil];
                    _syncInFlight = NO;
                    return;
                }
            }
        }

        // Channel 2: POSIX loopback socket to SpringBoard Master Hub (127.0.0.1:8899)
        NSInteger status = 0;
        NSData *resp = VCAMLoopbackHTTPRequest(@"GET", @"/api/status", nil, &status);
        if (status != 200 || resp.length == 0) {
            _syncInFlight = NO;
            return;
        }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:resp options:0 error:nil];
        NSDictionary *st = ([json isKindOfClass:[NSDictionary class]] && [json[@"status"] isKindOfClass:[NSDictionary class]])
            ? json[@"status"] : nil;
        if (!st) {
            _syncInFlight = NO;
            return;
        }

        VCAMSourceType srcType = (VCAMSourceType)[st[@"sourceType"] integerValue];
        NSString *fileName = [st[@"mediaFileName"] isKindOfClass:[NSString class]] ? st[@"mediaFileName"] : @"";
        uint64_t mediaVer = [st[@"mediaVersion"] unsignedLongLongValue];
        NSString *resolvedPath = nil;

        if ((srcType == VCAMSourceTypeVideo || srcType == VCAMSourceTypeImage) && fileName.length > 0) {
            NSString *localPath = [cfg.storageDirectoryPath stringByAppendingPathComponent:fileName];
            BOOL alreadyCached = (_cachedMediaVersion == mediaVer &&
                                  [_cachedLocalMediaPath isEqualToString:localPath] &&
                                  [[NSFileManager defaultManager] fileExistsAtPath:localPath]);
            if (alreadyCached) {
                resolvedPath = localPath;
            } else if (VCAMLoopbackDownloadMediaToPath(localPath)) {
                _cachedMediaVersion = mediaVer;
                _cachedLocalMediaPath = localPath;
                resolvedPath = localPath;
                [self cleanupOldCachedMediaExcept:fileName];
            } else if ([[NSFileManager defaultManager] fileExistsAtPath:localPath]) {
                resolvedPath = localPath;
            }
        } else {
            _cachedMediaVersion = 0;
            _cachedLocalMediaPath = nil;
        }

        [cfg applyGlobalSnapshot:st resolvedMediaPath:resolvedPath];
    }

    _syncInFlight = NO;
}

- (void)pushTelemetryOnQueue {
    VCAMSessionState *st = [VCAMSessionState shared];
    if (!st.cameraRunning) return;

    NSString *cam = @"idle";
    if (st.cameraPosition == AVCaptureDevicePositionFront) cam = @"front";
    else if (st.cameraPosition == AVCaptureDevicePositionBack) cam = @"back";

    CGSize res = st.targetResolution;
    NSDictionary *payload = @{
        @"cameraPosition": cam,
        @"cameraRunning": @(st.cameraRunning),
        @"targetWidth": @((NSInteger)res.width),
        @"targetHeight": @((NSInteger)res.height),
        @"pixelFormat": @(st.targetPixelFormat),
    };
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!body) return;

    NSInteger code = 0;
    (void)VCAMLoopbackHTTPRequest(@"POST", @"/api/telemetry", body, &code);
}

@end

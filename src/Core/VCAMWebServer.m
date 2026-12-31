#import "VCAMWebServer.h"
#import "VCAMConfig.h"
#import "VCAMSessionState.h"
#import "VCAMCloudSync.h"
#import <UIKit/UIKit.h>
#import <os/lock.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>

NSNotificationName const VCAMWebServerStateDidChangeNotification = @"com.vcam.notification.webServerStateDidChange";

static const uint16_t kVCAMWebPortStart = 8899;
static const uint16_t kVCAMWebPortEnd   = 8919;
static const size_t   kVCAMMaxHeaderBytes = 16 * 1024;
static const size_t   kVCAMMaxJSONBodyBytes = 64 * 1024;
static const uint64_t kVCAMMaxUploadBytes = 256ULL * 1024ULL * 1024ULL; // 256 MB cap

static BOOL VCAMWriteAll(int fd, const void *buf, size_t len) {
    const uint8_t *ptr = (const uint8_t *)buf;
    size_t remaining = len;
    while (remaining > 0) {
        ssize_t n = write(fd, ptr, remaining);
        if (n < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (n == 0) return NO;
        ptr += n;
        remaining -= (size_t)n;
    }
    return YES;
}

static BOOL VCAMSendAll(int sock, const void *buf, size_t len) {
    const uint8_t *ptr = (const uint8_t *)buf;
    size_t remaining = len;
    while (remaining > 0) {
        ssize_t n = send(sock, ptr, remaining, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return NO;
        }
        if (n == 0) return NO;
        ptr += n;
        remaining -= (size_t)n;
    }
    return YES;
}

static NSString *VCAMSanitizeExtension(NSString *ext, BOOL isVideo) {
    NSCharacterSet *allowed = [NSCharacterSet alphanumericCharacterSet];
    NSString *lower = ext.lowercaseString ?: @"";
    NSMutableString *clean = [NSMutableString string];
    for (NSUInteger i = 0; i < lower.length && clean.length < 8; i++) {
        unichar ch = [lower characterAtIndex:i];
        if ([allowed characterIsMember:ch]) {
            [clean appendFormat:@"%C", ch];
        }
    }
    if (clean.length == 0) {
        return isVideo ? @"mp4" : @"jpg";
    }
    return clean;
}

static NSDictionary<NSString *, NSString *> *VCAMParseQueryString(NSString *query) {
    NSMutableDictionary<NSString *, NSString *> *params = [NSMutableDictionary dictionary];
    if (query.length == 0) return params;
    for (NSString *pair in [query componentsSeparatedByString:@"&"]) {
        NSRange eq = [pair rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *k = [[pair substringToIndex:eq.location] stringByRemovingPercentEncoding] ?: @"";
        NSString *v = [[pair substringFromIndex:eq.location + 1] stringByRemovingPercentEncoding] ?: @"";
        if (k.length > 0) {
            params[k] = v;
        }
    }
    return params;
}

@implementation VCAMWebServer {
    os_unfair_lock _lock;
    int _listenSocket;
    uint16_t _port;
    BOOL _running;
    BOOL _boundToLAN;
    dispatch_queue_t _acceptQueue;
    dispatch_queue_t _workerQueue;
}

+ (instancetype)shared {
    static VCAMWebServer *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCAMWebServer alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _listenSocket = -1;
        _acceptQueue = dispatch_queue_create("com.vcam.webserver.accept", DISPATCH_QUEUE_SERIAL);
        _workerQueue = dispatch_queue_create("com.vcam.webserver.worker", DISPATCH_QUEUE_CONCURRENT);

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleConfigDidChange:)
                                                     name:VCAMConfigDidChangeNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAppDidEnterBackground:)
                                                     name:UIApplicationDidEnterBackgroundNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAppWillEnterForeground:)
                                                     name:UIApplicationWillEnterForegroundNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self stopServer];
}

#pragma mark - State & IP Resolution

- (BOOL)isRunning {
    os_unfair_lock_lock(&_lock);
    BOOL val = _running;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (uint16_t)port {
    os_unfair_lock_lock(&_lock);
    uint16_t val = _port;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (nullable NSString *)serverURLString {
    os_unfair_lock_lock(&_lock);
    BOOL running = _running;
    BOOL lan = _boundToLAN;
    uint16_t p = _port;
    os_unfair_lock_unlock(&_lock);
    if (!running || !lan || p == 0) return nil;
    NSString *ip = [VCAMWebServer localLANIPAddress];
    if (ip.length == 0) {
        return [NSString stringWithFormat:@"http://127.0.0.1:%u (USB)", p];
    }
    return [NSString stringWithFormat:@"http://%@:%u", ip, p];
}

+ (nullable NSString *)localLANIPAddress {
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) != 0 || !interfaces) {
        return nil;
    }

    NSString *wifiIP = nil;
    NSString *fallbackIP = nil;

    for (struct ifaddrs *cursor = interfaces; cursor != NULL; cursor = cursor->ifa_next) {
        if (!cursor->ifa_addr || cursor->ifa_addr->sa_family != AF_INET) continue;
        unsigned int flags = cursor->ifa_flags;
        if ((flags & IFF_UP) == 0 || (flags & IFF_LOOPBACK) != 0) continue;

        char ipBuf[INET_ADDRSTRLEN] = {0};
        struct sockaddr_in *sin = (struct sockaddr_in *)cursor->ifa_addr;
        if (!inet_ntop(AF_INET, &sin->sin_addr, ipBuf, sizeof(ipBuf))) continue;

        NSString *ip = [NSString stringWithUTF8String:ipBuf];
        if (!ip || [ip hasPrefix:@"127."] || [ip hasPrefix:@"169.254."]) continue;

        NSString *ifName = cursor->ifa_name ? [NSString stringWithUTF8String:cursor->ifa_name] : @"";
        if ([ifName isEqualToString:@"en0"]) {
            wifiIP = ip;
            break;
        } else if (!fallbackIP && ([ifName hasPrefix:@"en"] || [ifName hasPrefix:@"bridge"])) {
            fallbackIP = ip;
        }
    }

    freeifaddrs(interfaces);
    return wifiIP ?: fallbackIP;
}

#pragma mark - Lifecycle

- (void)postStateChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:VCAMWebServerStateDidChangeNotification object:self];
    });
}

- (void)syncWithConfig {
    VCAMConfig *cfg = [VCAMConfig shared];
    BOOL isSpringBoard = (cfg.processRole == VCAMProcessRoleSpringBoard);
    BOOL wantLAN = (cfg.deliveryMode == VCAMDeliveryModeWiFi && cfg.webServerEnabled);

    if (isSpringBoard) {
        // SpringBoard Master Hub stays alive 24/7 on port 8899:
        // - Wi-Fi mode: 0.0.0.0 (LAN + USB + Loopback)
        // - Online / iPhone mode: 127.0.0.1 (Loopback-only for sandboxed ClientApps & VCAM.app)
        os_unfair_lock_lock(&_lock);
        BOOL runningNow = _running;
        BOOL currentlyLAN = _boundToLAN;
        os_unfair_lock_unlock(&_lock);

        if (runningNow && currentlyLAN == wantLAN) {
            return;
        }
        if (runningNow) {
            [self stopServer];
        }
        [self startServerWithLAN:wantLAN];
        return;
    }

    if (wantLAN) {
        [self startServerWithLAN:YES];
    } else {
        [self stopServer];
    }
}

- (void)handleConfigDidChange:(NSNotification *)note {
    [self syncWithConfig];
}

- (void)handleAppDidEnterBackground:(NSNotification *)note {
    if ([VCAMConfig shared].processRole == VCAMProcessRoleSpringBoard) {
        return; // SpringBoard Master Hub stays alive 24/7
    }
    [self stopServer];
}

- (void)handleAppWillEnterForeground:(NSNotification *)note {
    [self syncWithConfig];
}

- (BOOL)startServer {
    VCAMConfig *cfg = [VCAMConfig shared];
    BOOL wantLAN = (cfg.deliveryMode == VCAMDeliveryModeWiFi && cfg.webServerEnabled);
    return [self startServerWithLAN:wantLAN];
}

- (BOOL)startServerWithLAN:(BOOL)bindLAN {
    os_unfair_lock_lock(&_lock);
    if (_running && _listenSocket >= 0) {
        os_unfair_lock_unlock(&_lock);
        return YES;
    }

    int sock = -1;
    uint16_t boundPort = 0;

    for (uint16_t candidate = kVCAMWebPortStart; candidate <= kVCAMWebPortEnd; candidate++) {
        int s = socket(AF_INET, SOCK_STREAM, 0);
        if (s < 0) continue;

        int yes = 1;
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));

        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_len = sizeof(addr);
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(bindLAN ? INADDR_ANY : INADDR_LOOPBACK);
        addr.sin_port = htons(candidate);

        if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) == 0 && listen(s, 16) == 0) {
            sock = s;
            boundPort = candidate;
            break;
        }
        close(s);
    }

    if (sock < 0) {
        os_unfair_lock_unlock(&_lock);
        [self postStateChanged];
        return NO;
    }

    _listenSocket = sock;
    _port = boundPort;
    _running = YES;
    _boundToLAN = bindLAN;
    os_unfair_lock_unlock(&_lock);

    [self postStateChanged];

    int capturedSock = sock;
    __weak typeof(self) weakSelf = self;
    dispatch_async(_acceptQueue, ^{
        while (YES) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isRunning) break;

            struct sockaddr_in clientAddr;
            socklen_t clientLen = sizeof(clientAddr);
            int clientSock = accept(capturedSock, (struct sockaddr *)&clientAddr, &clientLen);
            if (clientSock < 0) {
                if (errno == EINTR) continue;
                break; // Listening socket closed
            }

            int nosig = 1;
            setsockopt(clientSock, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));

            struct timeval tv;
            tv.tv_sec = 20;
            tv.tv_usec = 0;
            setsockopt(clientSock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
            setsockopt(clientSock, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

            dispatch_async(strongSelf->_workerQueue, ^{
                @autoreleasepool {
                    [strongSelf handleClientSocket:clientSock];
                }
                close(clientSock);
            });
        }
    });

    return YES;
}

- (void)stopServer {
    os_unfair_lock_lock(&_lock);
    BOOL wasRunning = _running;
    int s = _listenSocket;
    _listenSocket = -1;
    _running = NO;
    _port = 0;
    os_unfair_lock_unlock(&_lock);

    if (s >= 0) {
        shutdown(s, SHUT_RDWR);
        close(s);
    }
    if (wasRunning) {
        [self postStateChanged];
    }
}

#pragma mark - HTTP Request Handling

- (void)sendResponseOnSocket:(int)sock
                  statusCode:(NSInteger)statusCode
                  statusText:(NSString *)statusText
                 contentType:(NSString *)contentType
                        body:(nullable NSData *)body {
    NSUInteger bodyLen = body ? body.length : 0;
    NSString *header = [NSString stringWithFormat:
        @"HTTP/1.1 %ld %@\r\n"
         "Content-Type: %@\r\n"
         "Content-Length: %lu\r\n"
         "Cache-Control: no-store\r\n"
         "Access-Control-Allow-Origin: *\r\n"
         "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
         "Access-Control-Allow-Headers: Content-Type, X-VCAM-Type, X-VCAM-Ext\r\n"
         "Connection: close\r\n"
         "\r\n",
        (long)statusCode, statusText, contentType, (unsigned long)bodyLen];

    NSData *headerData = [header dataUsingEncoding:NSUTF8StringEncoding];
    if (!VCAMSendAll(sock, headerData.bytes, headerData.length)) {
        return;
    }
    if (bodyLen > 0) {
        VCAMSendAll(sock, body.bytes, bodyLen);
    }
}

- (void)sendJSON:(NSDictionary *)dict statusCode:(NSInteger)code onSocket:(int)sock {
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil] ?: [NSData data];
    NSString *statusText = (code == 200) ? @"OK" : ((code == 400) ? @"Bad Request" : @"Error");
    [self sendResponseOnSocket:sock
                    statusCode:code
                    statusText:statusText
                   contentType:@"application/json; charset=utf-8"
                          body:data];
}

- (NSDictionary *)currentStatusDictionary {
    VCAMConfig *cfg = [VCAMConfig shared];
    VCAMSessionState *state = [VCAMSessionState shared];

    NSString *camStr = @"idle";
    if (state.cameraPosition == AVCaptureDevicePositionFront) camStr = @"front";
    else if (state.cameraPosition == AVCaptureDevicePositionBack) camStr = @"back";

    NSString *sourceName = @"";
    if (cfg.sourceType == VCAMSourceTypeVideo || cfg.sourceType == VCAMSourceTypeImage) {
        sourceName = cfg.mediaPath.lastPathComponent ?: @"";
    } else if (cfg.sourceType == VCAMSourceTypeStreamURL) {
        sourceName = cfg.streamURLString ?: @"";
    }

    CGSize res = state.targetResolution;
    VCAMCloudSync *cloud = [VCAMCloudSync shared];
    return @{
        @"enabled": @(cfg.enabled),
        @"floatingButtonEnabled": @(cfg.floatingButtonEnabled),
        @"active": @(cfg.isEffectivelyActive),
        @"sourceType": @(cfg.sourceType),
        @"sourceName": sourceName,
        @"mediaFileName": cfg.mediaFileName ?: @"",
        @"mediaVersion": @(cfg.mediaVersion),
        @"streamURL": cfg.streamURLString ?: @"",
        @"scaleMode": @(cfg.scaleMode),
        @"rotationMode": @(cfg.rotationMode),
        @"mirrorMode": @(cfg.mirrorMode),
        @"zoom": @(cfg.zoom),
        @"offsetX": @(cfg.offsetX),
        @"offsetY": @(cfg.offsetY),
        @"deliveryMode": @(cfg.deliveryMode),
        @"webServerEnabled": @(cfg.webServerEnabled),
        @"cloudSyncEnabled": @(cfg.cloudSyncEnabled),
        @"cloudServerURL": cfg.cloudServerURL ?: @"",
        @"cloudDeviceId": cfg.cloudDeviceId ?: @"",
        @"cloudStatus": @(cloud.status),
        @"cloudStatusText": cloud.statusText ?: @"",
        @"language": @(cfg.language),
        @"cameraPosition": camStr,
        @"cameraRunning": @(state.cameraRunning),
        @"targetWidth": @((NSInteger)res.width),
        @"targetHeight": @((NSInteger)res.height),
        @"pixelFormat": [VCAMSessionState stringForPixelFormat:state.targetPixelFormat],
        @"serverURL": self.serverURLString ?: @"",
    };
}

- (void)handleClientSocket:(int)sock {
    NSMutableData *headerBuf = [NSMutableData dataWithCapacity:4096];
    uint8_t chunk[4096];
    NSData *delim = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange delimRange = NSMakeRange(NSNotFound, 0);

    while (headerBuf.length < kVCAMMaxHeaderBytes) {
        ssize_t n = recv(sock, chunk, sizeof(chunk), 0);
        if (n <= 0) return;
        [headerBuf appendBytes:chunk length:(NSUInteger)n];
        delimRange = [headerBuf rangeOfData:delim options:0 range:NSMakeRange(0, headerBuf.length)];
        if (delimRange.location != NSNotFound) break;
    }

    if (delimRange.location == NSNotFound) {
        [self sendJSON:@{@"ok": @NO, @"error": @"Malformed HTTP header"} statusCode:400 onSocket:sock];
        return;
    }

    NSData *rawHeaderData = [headerBuf subdataWithRange:NSMakeRange(0, delimRange.location)];
    NSUInteger bodyStartOffset = delimRange.location + delimRange.length;
    NSData *initialBodyChunk = (bodyStartOffset < headerBuf.length)
        ? [headerBuf subdataWithRange:NSMakeRange(bodyStartOffset, headerBuf.length - bodyStartOffset)]
        : [NSData data];

    NSString *headerStr = [[NSString alloc] initWithData:rawHeaderData encoding:NSUTF8StringEncoding];
    NSArray<NSString *> *lines = [headerStr componentsSeparatedByString:@"\r\n"];
    if (lines.count == 0) return;

    NSArray<NSString *> *reqParts = [lines[0] componentsSeparatedByString:@" "];
    if (reqParts.count < 2) return;

    NSString *method = reqParts[0].uppercaseString;
    NSString *fullTarget = reqParts[1];

    NSString *path = fullTarget;
    NSString *queryStr = @"";
    NSRange qRange = [fullTarget rangeOfString:@"?"];
    if (qRange.location != NSNotFound) {
        path = [fullTarget substringToIndex:qRange.location];
        queryStr = [fullTarget substringFromIndex:qRange.location + 1];
    }
    NSDictionary<NSString *, NSString *> *query = VCAMParseQueryString(queryStr);

    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSRange colon = [lines[i] rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *k = [[lines[i] substringToIndex:colon.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]].lowercaseString;
        NSString *v = [[lines[i] substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (k.length > 0) headers[k] = v;
    }

    if ([method isEqualToString:@"OPTIONS"]) {
        [self sendResponseOnSocket:sock statusCode:204 statusText:@"No Content" contentType:@"text/plain" body:nil];
        return;
    }

    // Handle 100-continue if requested by client
    if ([headers[@"expect"].lowercaseString containsString:@"100-continue"]) {
        const char *cont = "HTTP/1.1 100 Continue\r\n\r\n";
        VCAMSendAll(sock, cont, strlen(cont));
    }

    uint64_t contentLength = (uint64_t)[headers[@"content-length"] longLongValue];

    // Routing
    if ([method isEqualToString:@"GET"] && ([path isEqualToString:@"/"] || [path isEqualToString:@"/index.html"])) {
        NSData *html = [[self embeddedWebUIHTML] dataUsingEncoding:NSUTF8StringEncoding];
        [self sendResponseOnSocket:sock statusCode:200 statusText:@"OK" contentType:@"text/html; charset=utf-8" body:html];
        return;
    }

    if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/status"]) {
        [self sendJSON:@{@"ok": @YES, @"status": [self currentStatusDictionary]} statusCode:200 onSocket:sock];
        return;
    }

    if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/media"]) {
        [self handleMediaDownloadOnSocket:sock];
        return;
    }

    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/telemetry"]) {
        NSData *body = [self readSmallBodyOnSocket:sock contentLength:contentLength initialChunk:initialBodyChunk];
        NSDictionary *json = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        if ([json isKindOfClass:[NSDictionary class]]) {
            VCAMSessionState *st = [VCAMSessionState shared];
            NSString *cam = [json[@"cameraPosition"] isKindOfClass:[NSString class]] ? json[@"cameraPosition"] : @"idle";
            if ([cam isEqualToString:@"front"]) st.cameraPosition = AVCaptureDevicePositionFront;
            else if ([cam isEqualToString:@"back"]) st.cameraPosition = AVCaptureDevicePositionBack;
            else st.cameraPosition = AVCaptureDevicePositionUnspecified;

            st.cameraRunning = [json[@"cameraRunning"] boolValue];
            NSInteger tw = [json[@"targetWidth"] integerValue];
            NSInteger th = [json[@"targetHeight"] integerValue];
            if (tw > 0 && th > 0) {
                st.targetResolution = CGSizeMake((CGFloat)tw, (CGFloat)th);
            }
            if (json[@"pixelFormat"] != nil) {
                st.targetPixelFormat = (OSType)[json[@"pixelFormat"] unsignedIntValue];
            }
        }
        [self sendJSON:@{@"ok": @YES} statusCode:200 onSocket:sock];
        return;
    }

    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/upload"]) {
        [self handleUploadOnSocket:sock
                             query:query
                           headers:headers
                     contentLength:contentLength
                  initialBodyChunk:initialBodyChunk];
        return;
    }

    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/config"]) {
        NSData *body = [self readSmallBodyOnSocket:sock contentLength:contentLength initialChunk:initialBodyChunk];
        NSDictionary *json = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        if (![json isKindOfClass:[NSDictionary class]]) {
            [self sendJSON:@{@"ok": @NO, @"error": @"Invalid JSON"} statusCode:400 onSocket:sock];
            return;
        }
        VCAMConfig *cfg = [VCAMConfig shared];
        if (json[@"enabled"] != nil)               cfg.enabled = [json[@"enabled"] boolValue];
        if (json[@"floatingButtonEnabled"] != nil) cfg.floatingButtonEnabled = [json[@"floatingButtonEnabled"] boolValue];
        if (json[@"scaleMode"] != nil)             cfg.scaleMode = (VCAMScaleMode)[json[@"scaleMode"] integerValue];
        if (json[@"rotationMode"] != nil)          cfg.rotationMode = (VCAMRotationMode)[json[@"rotationMode"] integerValue];
        if (json[@"mirrorMode"] != nil)            cfg.mirrorMode = (VCAMMirrorMode)[json[@"mirrorMode"] integerValue];
        if (json[@"zoom"] != nil)                  cfg.zoom = (CGFloat)[json[@"zoom"] doubleValue];
        if (json[@"offsetX"] != nil)               cfg.offsetX = (CGFloat)[json[@"offsetX"] doubleValue];
        if (json[@"offsetY"] != nil)               cfg.offsetY = (CGFloat)[json[@"offsetY"] doubleValue];
        if (json[@"language"] != nil)              cfg.language = (VCAMLanguage)[json[@"language"] integerValue];

        [self sendJSON:@{@"ok": @YES, @"status": [self currentStatusDictionary]} statusCode:200 onSocket:sock];
        return;
    }

    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/stream"]) {
        NSData *body = [self readSmallBodyOnSocket:sock contentLength:contentLength initialChunk:initialBodyChunk];
        NSDictionary *json = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        NSString *urlStr = [json isKindOfClass:[NSDictionary class]] ? json[@"url"] : nil;
        if (![urlStr isKindOfClass:[NSString class]] || ![[VCAMConfig shared] setActiveStreamURLString:urlStr]) {
            [self sendJSON:@{@"ok": @NO, @"error": @"Invalid stream URL"} statusCode:400 onSocket:sock];
            return;
        }
        [self sendJSON:@{@"ok": @YES, @"status": [self currentStatusDictionary]} statusCode:200 onSocket:sock];
        return;
    }

    if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/clear"]) {
        [[VCAMConfig shared] clearSource];
        [self sendJSON:@{@"ok": @YES, @"status": [self currentStatusDictionary]} statusCode:200 onSocket:sock];
        return;
    }

    [self sendJSON:@{@"ok": @NO, @"error": @"Not Found"} statusCode:404 onSocket:sock];
}

- (void)handleMediaDownloadOnSocket:(int)sock {
    VCAMConfig *cfg = [VCAMConfig shared];
    NSString *path = cfg.mediaPath;
    if (path.length == 0) {
        [self sendJSON:@{@"ok": @NO, @"error": @"No media"} statusCode:404 onSocket:sock];
        return;
    }

    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || st.st_size <= 0) {
        [self sendJSON:@{@"ok": @NO, @"error": @"File missing"} statusCode:404 onSocket:sock];
        return;
    }

    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) {
        [self sendJSON:@{@"ok": @NO, @"error": @"Cannot open file"} statusCode:500 onSocket:sock];
        return;
    }

    NSString *header = [NSString stringWithFormat:
        @"HTTP/1.1 200 OK\r\n"
         "Content-Type: application/octet-stream\r\n"
         "Content-Length: %lld\r\n"
         "Cache-Control: no-store\r\n"
         "Connection: close\r\n\r\n",
        (long long)st.st_size];
    NSData *headerData = [header dataUsingEncoding:NSUTF8StringEncoding];
    if (VCAMSendAll(sock, headerData.bytes, headerData.length)) {
        uint8_t buf[65536];
        while (YES) {
            ssize_t n = read(fd, buf, sizeof(buf));
            if (n < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (n == 0) break;
            if (!VCAMSendAll(sock, buf, (size_t)n)) break;
        }
    }
    close(fd);
}

- (nullable NSData *)readSmallBodyOnSocket:(int)sock contentLength:(uint64_t)contentLength initialChunk:(NSData *)initialChunk {
    if (contentLength > kVCAMMaxJSONBodyBytes) return nil;
    NSMutableData *buf = [NSMutableData dataWithCapacity:(NSUInteger)contentLength];
    if (initialChunk.length > 0) {
        NSUInteger toTake = (NSUInteger)MIN((uint64_t)initialChunk.length, contentLength);
        [buf appendBytes:initialChunk.bytes length:toTake];
    }
    uint8_t tmp[4096];
    while (buf.length < contentLength) {
        size_t need = (size_t)MIN((uint64_t)sizeof(tmp), contentLength - buf.length);
        ssize_t n = recv(sock, tmp, need, 0);
        if (n <= 0) return nil;
        [buf appendBytes:tmp length:(NSUInteger)n];
    }
    return buf;
}

- (void)handleUploadOnSocket:(int)sock
                       query:(NSDictionary<NSString *, NSString *> *)query
                     headers:(NSDictionary<NSString *, NSString *> *)headers
               contentLength:(uint64_t)contentLength
            initialBodyChunk:(NSData *)initialBodyChunk {
    if (contentLength == 0 || contentLength > kVCAMMaxUploadBytes) {
        [self sendJSON:@{@"ok": @NO, @"error": @"Invalid or too large file size"} statusCode:400 onSocket:sock];
        return;
    }

    NSString *typeStr = (query[@"type"] ?: headers[@"x-vcam-type"] ?: @"video").lowercaseString;
    BOOL isVideo = ![typeStr isEqualToString:@"image"];
    NSString *ext = VCAMSanitizeExtension(query[@"ext"] ?: headers[@"x-vcam-ext"] ?: @"", isVideo);

    NSString *tmpName = [NSString stringWithFormat:@"vcam_upload_%lld.%@", (long long)([[NSDate date] timeIntervalSince1970] * 1000.0), ext];
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:tmpName];

    int fd = open(tmpPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        [self sendJSON:@{@"ok": @NO, @"error": @"Cannot create temp file"} statusCode:500 onSocket:sock];
        return;
    }

    uint64_t writtenTotal = 0;
    BOOL writeOK = YES;

    if (initialBodyChunk.length > 0) {
        size_t toWrite = (size_t)MIN((uint64_t)initialBodyChunk.length, contentLength);
        writeOK = VCAMWriteAll(fd, initialBodyChunk.bytes, toWrite);
        writtenTotal += toWrite;
    }

    uint8_t *ioBuf = (uint8_t *)malloc(65536);
    if (!ioBuf) {
        close(fd);
        unlink(tmpPath.fileSystemRepresentation);
        [self sendJSON:@{@"ok": @NO, @"error": @"Out of memory"} statusCode:500 onSocket:sock];
        return;
    }

    while (writeOK && writtenTotal < contentLength) {
        size_t toRead = (size_t)MIN((uint64_t)65536, contentLength - writtenTotal);
        ssize_t n = recv(sock, ioBuf, toRead, 0);
        if (n <= 0) {
            writeOK = NO;
            break;
        }
        writeOK = VCAMWriteAll(fd, ioBuf, (size_t)n);
        writtenTotal += (uint64_t)n;
    }

    free(ioBuf);
    close(fd);

    if (!writeOK || writtenTotal != contentLength) {
        unlink(tmpPath.fileSystemRepresentation);
        [self sendJSON:@{@"ok": @NO, @"error": @"Upload interrupted"} statusCode:400 onSocket:sock];
        return;
    }

    NSURL *tmpURL = [NSURL fileURLWithPath:tmpPath];
    NSError *importErr = nil;
    BOOL imported = isVideo
        ? [[VCAMConfig shared] importVideoFromURL:tmpURL error:&importErr]
        : [[VCAMConfig shared] importImageFromURL:tmpURL error:&importErr];

    unlink(tmpPath.fileSystemRepresentation);

    if (!imported) {
        [self sendJSON:@{@"ok": @NO, @"error": importErr.localizedDescription ?: @"Import failed"} statusCode:500 onSocket:sock];
        return;
    }

    [self sendJSON:@{@"ok": @YES, @"status": [self currentStatusDictionary]} statusCode:200 onSocket:sock];
}

#pragma mark - Embedded Responsive Dark Web UI (Zero External Dependencies)

- (NSString *)embeddedWebUIHTML {
    return
@"<!DOCTYPE html><html lang=\"vi\"><head><meta charset=\"utf-8\">"
 "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
 "<title>VCAM LAN Control</title>"
 "<style>"
 ":root{--bg:#0b0f17;--card:#141b27;--line:#243044;--text:#eef2f7;--muted:#90a0b7;--accent:#3b82f6;--green:#22c55e;--orange:#f59e0b;--red:#ef4444;}"
 "*{box-sizing:border-box;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;}"
 "body{margin:0;background:var(--bg);color:var(--text);padding:20px 14px 48px;}"
 ".wrap{max-width:680px;margin:0 auto;}"
 ".top{display:flex;justify-content:space-between;align-items:center;margin-bottom:18px;}"
 ".brand{display:flex;align-items:center;gap:10px;font-size:20px;font-weight:700;}"
 ".dot{width:11px;height:11px;border-radius:50%;background:#64748b;box-shadow:0 0 8px rgba(0,0,0,.4);}"
 ".dot.on{background:var(--green);box-shadow:0 0 10px var(--green);}"
 ".dot.wait{background:var(--orange);}"
 ".card{background:var(--card);border:1px solid var(--line);border-radius:16px;padding:16px 18px;margin-bottom:14px;}"
 ".card h2{margin:0 0 12px;font-size:13px;text-transform:uppercase;letter-spacing:.6px;color:var(--muted);}"
 ".row{display:flex;justify-content:space-between;align-items:center;gap:12px;padding:8px 0;}"
 ".row+.row{border-top:1px solid rgba(255,255,255,.06);}"
 ".meta{font-size:13px;color:var(--muted);word-break:break-all;}"
 ".btn{border:1px solid var(--line);background:#1c2638;color:var(--text);padding:8px 14px;border-radius:10px;cursor:pointer;font-size:13px;font-weight:600;transition:.15s;}"
 ".btn:hover{border-color:var(--accent);background:#22304a;}"
 ".btn.primary{background:var(--accent);border-color:var(--accent);color:#fff;}"
 ".btn.primary:hover{filter:brightness(1.1);}"
 ".btn.danger{background:rgba(239,68,68,.14);border-color:rgba(239,68,68,.4);color:#fca5a5;}"
 ".btn.danger:hover{background:rgba(239,68,68,.26);}"
 ".drop{border:2px dashed #334563;border-radius:14px;padding:28px 16px;text-align:center;cursor:pointer;transition:.2s;background:rgba(59,130,246,.04);}"
 ".drop.over{border-color:var(--accent);background:rgba(59,130,246,.14);}"
 ".drop p{margin:6px 0 0;font-size:13px;color:var(--muted);}"
 ".prog-wrap{display:none;margin-top:12px;}"
 ".prog-bar{height:8px;background:#1f2937;border-radius:999px;overflow:hidden;}"
 ".prog-fill{height:100%;width:0%;background:linear-gradient(90deg,#3b82f6,#22c55e);transition:width .1s;}"
 ".prog-txt{font-size:12px;color:var(--muted);margin-top:6px;text-align:right;}"
 ".seg{display:flex;gap:6px;flex-wrap:wrap;}"
 ".seg button{flex:1;min-width:60px;padding:8px 10px;border-radius:9px;border:1px solid var(--line);background:#111826;color:var(--muted);cursor:pointer;font-size:13px;font-weight:600;}"
 ".seg button.active{background:var(--accent);border-color:var(--accent);color:#fff;}"
 ".inp-row{display:flex;gap:8px;margin-top:10px;}"
 "input[type=text]{flex:1;padding:10px 12px;border-radius:10px;border:1px solid var(--line);background:#0d1320;color:var(--text);font-size:14px;outline:none;}"
 "input[type=text]:focus{border-color:var(--accent);}"
 ".sw{position:relative;width:48px;height:28px;display:inline-block;}"
 ".sw input{opacity:0;width:0;height:0;}"
 ".sl{position:absolute;inset:0;background:#334155;border-radius:999px;cursor:pointer;transition:.2s;}"
 ".sl:before{content:'';position:absolute;width:22px;height:22px;left:3px;top:3px;background:#fff;border-radius:50%;transition:.2s;}"
 ".sw input:checked+.sl{background:var(--green);}"
 ".sw input:checked+.sl:before{transform:translateX(20px);}"
 ".toast{position:fixed;bottom:20px;left:50%;transform:translateX(-50%);background:#1e293b;border:1px solid #334155;color:#fff;padding:10px 18px;border-radius:999px;font-size:13px;font-weight:600;opacity:0;pointer-events:none;transition:.25s;z-index:99;}"
 ".toast.show{opacity:1;}"
 "</style></head><body><div class=\"wrap\">"
 "<div class=\"top\"><div class=\"brand\"><span id=\"dot\" class=\"dot\"></span><span>VCAM LAN</span></div>"
 "<button id=\"langBtn\" class=\"btn\" onclick=\"toggleLang()\">VI / EN</button></div>"

 "<div class=\"card\"><h2 data-t=\"status\">Trạng thái trực tiếp</h2>"
 "<div class=\"row\"><strong data-t=\"enable\">Bật Camera ảo</strong><label class=\"sw\"><input id=\"enSw\" type=\"checkbox\" onchange=\"setCfg({enabled:this.checked})\"><span class=\"sl\"></span></label></div>"
 "<div class=\"row\"><span id=\"stText\">...</span><span id=\"resText\" class=\"meta\">—</span></div>"
 "<div class=\"row\"><span class=\"meta\" id=\"srcText\">—</span><button class=\"btn danger\" data-t=\"clear\" onclick=\"clearSrc()\">Xóa nguồn</button></div></div>"

 "<div class=\"card\"><h2 data-t=\"uploadTitle\">Tải Video / Ảnh từ PC lên iPhone</h2>"
 "<div id=\"drop\" class=\"drop\" onclick=\"document.getElementById('fileIn').click()\">"
 "<strong data-t=\"dropMain\">Kéo thả tệp Video hoặc Ảnh vào đây (hoặc bấm để chọn)</strong>"
 "<p data-t=\"dropSub\">Hỗ trợ MP4, MOV, M4V, JPG, PNG, HEIC, WEBP (tự áp dụng ngay lập tức)</p>"
 "<input id=\"fileIn\" type=\"file\" accept=\"video/*,image/*,.mov,.mp4,.heic\" style=\"display:none\"></div>"
 "<div id=\"progWrap\" class=\"prog-wrap\"><div class=\"prog-bar\"><div id=\"progFill\" class=\"prog-fill\"></div></div><div id=\"progTxt\" class=\"prog-txt\">0%</div></div>"
 "<div class=\"inp-row\"><input id=\"streamIn\" type=\"text\" placeholder=\"https://example.com/live.m3u8\"><button class=\"btn primary\" data-t=\"applyStream\" onclick=\"applyStream()\">Dùng URL</button></div></div>"

 "<div class=\"card\"><h2 data-t=\"transform\">Xoay, Cắt & Lật hình</h2>"
 "<div style=\"margin-bottom:12px\"><div class=\"meta\" style=\"margin-bottom:6px\" data-t=\"scale\">Chế độ khung hình</div><div class=\"seg\" id=\"segScale\"></div></div>"
 "<div style=\"margin-bottom:12px\"><div class=\"meta\" style=\"margin-bottom:6px\" data-t=\"rot\">Xoay khung hình</div><div class=\"seg\" id=\"segRot\"></div></div>"
 "<div><div class=\"meta\" style=\"margin-bottom:6px\" data-t=\"mirror\">Lật ảnh (Mirror)</div><div class=\"seg\" id=\"segMir\"></div></div></div>"

 "</div><div id=\"toast\" class=\"toast\"></div>"
 "<script>"
 "let S={language:0};"
 "const T={"
 "vi:{status:'Trạng thái trực tiếp',enable:'Bật Camera ảo',clear:'Xóa nguồn',uploadTitle:'Tải Video / Ảnh từ PC lên iPhone',dropMain:'Kéo thả tệp Video hoặc Ảnh vào đây (hoặc bấm để chọn)',dropSub:'Hỗ trợ MP4, MOV, M4V, JPG, PNG, HEIC, WEBP (tự áp dụng ngay lập tức)',applyStream:'Dùng URL',transform:'Xoay, Cắt & Lật hình',scale:'Chế độ khung hình',rot:'Xoay khung hình',mirror:'Lật ảnh (Mirror)',scales:['Cắt vừa (Fill)','Vừa khung (Fit)','Kéo giãn'],rots:['Tự động','0°','90°','180°','270°'],mirs:['Tự động','Tắt','Ngang','Dọc'],active:'Đang hoạt động',wait:'Chờ chọn nguồn',off:'Đã tắt',front:'Cam trước',back:'Cam sau',idle:'Cam nghỉ',none:'Chưa có nguồn',uploading:'Đang gửi lên iPhone...',done:'Đã áp dụng lên Camera ảo!',err:'Lỗi: ',cleared:'Đã xóa nguồn'},"
 "en:{status:'Live Status',enable:'Enable Virtual Camera',clear:'Clear Source',uploadTitle:'Upload Video / Image from PC to iPhone',dropMain:'Drag & drop Video or Image here (or click to browse)',dropSub:'Supports MP4, MOV, M4V, JPG, PNG, HEIC, WEBP (applies immediately)',applyStream:'Use URL',transform:'Transform & Orientation',scale:'Scale / Crop Mode',rot:'Rotation',mirror:'Mirror / Flip',scales:['Fill','Fit','Stretch'],rots:['Auto','0°','90°','180°','270°'],mirs:['Auto','Off','H-Flip','V-Flip'],active:'Active',wait:'No Source',off:'Disabled',front:'Front Cam',back:'Back Cam',idle:'Idle',none:'No source selected',uploading:'Uploading to iPhone...',done:'Applied to Virtual Camera!',err:'Error: ',cleared:'Source cleared'}"
 "};"
 "const L=()=>S.language===1?T.en:T.vi;"
 "function toast(m){const e=document.getElementById('toast');e.textContent=m;e.classList.add('show');clearTimeout(e._t);e._t=setTimeout(()=>e.classList.remove('show'),2400);}"
 "function renderSeg(id,items,cur,key){const el=document.getElementById(id);el.innerHTML='';items.forEach((txt,i)=>{const b=document.createElement('button');b.textContent=txt;if(i===cur)b.className='active';b.onclick=()=>setCfg({[key]:i});el.appendChild(b);});}"
 "function render(){const l=L();document.querySelectorAll('[data-t]').forEach(e=>{const k=e.getAttribute('data-t');if(l[k])e.textContent=l[k];});"
 "document.getElementById('enSw').checked=!!S.enabled;"
 "const dot=document.getElementById('dot');dot.className='dot '+(S.active?'on':(S.enabled?'wait':''));"
 "const st=S.active?l.active:(S.enabled?l.wait:l.off);"
 "const cam=S.cameraPosition==='front'?l.front:(S.cameraPosition==='back'?l.back:l.idle);"
 "document.getElementById('stText').textContent=st+' • '+cam;"
 "document.getElementById('resText').textContent=(S.targetWidth>0)?(S.targetWidth+'×'+S.targetHeight+' ('+S.pixelFormat+')'):'—';"
 "document.getElementById('srcText').textContent=S.sourceName||l.none;"
 "if(document.activeElement!==document.getElementById('streamIn')&&S.streamURL)document.getElementById('streamIn').value=S.streamURL;"
 "renderSeg('segScale',l.scales,S.scaleMode||0,'scaleMode');"
 "renderSeg('segRot',l.rots,S.rotationMode||0,'rotationMode');"
 "renderSeg('segMir',l.mirs,S.mirrorMode||0,'mirrorMode');}"
 "async function fetchStatus(){try{const r=await fetch('/api/status');const d=await r.json();if(d.ok){S=d.status;render();}}catch(e){}}"
 "async function setCfg(p){try{const r=await fetch('/api/config',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(p)});const d=await r.json();if(d.ok){S=d.status;render();}}catch(e){toast(L().err+e);}}"
 "function toggleLang(){setCfg({language:S.language===1?0:1});}"
 "async function clearSrc(){const r=await fetch('/api/clear',{method:'POST'});const d=await r.json();if(d.ok){S=d.status;document.getElementById('streamIn').value='';render();toast(L().cleared);}}"
 "async function applyStream(){const url=document.getElementById('streamIn').value.trim();if(!url)return;const r=await fetch('/api/stream',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({url})});const d=await r.json();if(d.ok){S=d.status;render();toast(L().done);}else toast(L().err+(d.error||'Invalid URL'));}"
 "function uploadFile(file){if(!file)return;const ext=(file.name.split('.').pop()||'').toLowerCase();"
 "const isImg=file.type.startsWith('image/')||['jpg','jpeg','png','heic','heif','webp','bmp','gif'].includes(ext);"
 "const type=isImg?'image':'video';"
 "const pw=document.getElementById('progWrap'),pf=document.getElementById('progFill'),pt=document.getElementById('progTxt');"
 "pw.style.display='block';pf.style.width='0%';pt.textContent=L().uploading+' 0%';"
 "const xhr=new XMLHttpRequest();"
 "xhr.open('POST','/api/upload?type='+type+'&ext='+encodeURIComponent(ext));"
 "xhr.setRequestHeader('Content-Type','application/octet-stream');"
 "xhr.upload.onprogress=e=>{if(e.lengthComputable){const p=Math.round(e.loaded*100/e.total);pf.style.width=p+'%';pt.textContent=L().uploading+' '+p+'% ('+(e.loaded/1048576).toFixed(1)+'/'+(e.total/1048576).toFixed(1)+' MB)';}};"
 "xhr.onload=()=>{try{const d=JSON.parse(xhr.responseText);if(d.ok){S=d.status;render();toast(L().done);}else toast(L().err+(d.error||xhr.status));}catch(e){toast(L().err+xhr.status);}setTimeout(()=>pw.style.display='none',1200);};"
 "xhr.onerror=()=>{toast(L().err+'Network error');pw.style.display='none';};"
 "xhr.send(file);}"
 "const drop=document.getElementById('drop'),fi=document.getElementById('fileIn');"
 "fi.onchange=()=>{if(fi.files[0])uploadFile(fi.files[0]);fi.value='';};"
 "drop.ondragover=e=>{e.preventDefault();drop.classList.add('over');};"
 "drop.ondragleave=()=>drop.classList.remove('over');"
 "drop.ondrop=e=>{e.preventDefault();drop.classList.remove('over');if(e.dataTransfer.files[0])uploadFile(e.dataTransfer.files[0]);};"
 "fetchStatus();setInterval(fetchStatus,2500);"
 "</script></body></html>";
}

@end

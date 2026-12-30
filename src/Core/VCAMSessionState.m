#import "VCAMSessionState.h"
#import <os/lock.h>

@implementation VCAMSessionState {
    os_unfair_lock _lock;
    BOOL _cameraRunning;
    AVCaptureDevicePosition _cameraPosition;
    CGSize _targetResolution;
    OSType _targetPixelFormat;
    CGFloat _connectionRotationAngle;
    BOOL _connectionMirrored;
    NSTimeInterval _lastVideoDataOutputTimestamp;
    UIInterfaceOrientation _lastKnownInterfaceOrientation;
    NSHashTable<AVCaptureVideoPreviewLayer *> *_previewLayers;
    NSHashTable<AVCaptureSession *> *_sessions;
}

+ (instancetype)shared {
    static VCAMSessionState *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCAMSessionState alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _cameraPosition = AVCaptureDevicePositionUnspecified;
        _targetResolution = CGSizeZero;
        _targetPixelFormat = kCVPixelFormatType_32BGRA;
        _connectionRotationAngle = 90.0;
        _lastKnownInterfaceOrientation = UIInterfaceOrientationPortrait;
        _previewLayers = [NSHashTable weakObjectsHashTable];
        _sessions = [NSHashTable weakObjectsHashTable];
    }
    return self;
}

- (BOOL)cameraRunning {
    os_unfair_lock_lock(&_lock);
    BOOL v = _cameraRunning;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)setCameraRunning:(BOOL)cameraRunning {
    os_unfair_lock_lock(&_lock);
    _cameraRunning = cameraRunning;
    os_unfair_lock_unlock(&_lock);
}

- (AVCaptureDevicePosition)cameraPosition {
    os_unfair_lock_lock(&_lock);
    AVCaptureDevicePosition v = _cameraPosition;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)setCameraPosition:(AVCaptureDevicePosition)cameraPosition {
    os_unfair_lock_lock(&_lock);
    _cameraPosition = cameraPosition;
    os_unfair_lock_unlock(&_lock);
}

- (CGSize)targetResolution {
    os_unfair_lock_lock(&_lock);
    CGSize v = _targetResolution;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)setTargetResolution:(CGSize)targetResolution {
    os_unfair_lock_lock(&_lock);
    _targetResolution = targetResolution;
    os_unfair_lock_unlock(&_lock);
}

- (OSType)targetPixelFormat {
    os_unfair_lock_lock(&_lock);
    OSType v = _targetPixelFormat;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)setTargetPixelFormat:(OSType)targetPixelFormat {
    os_unfair_lock_lock(&_lock);
    _targetPixelFormat = targetPixelFormat;
    os_unfair_lock_unlock(&_lock);
}

- (CGFloat)connectionRotationAngle {
    os_unfair_lock_lock(&_lock);
    CGFloat v = _connectionRotationAngle;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)setConnectionRotationAngle:(CGFloat)connectionRotationAngle {
    os_unfair_lock_lock(&_lock);
    _connectionRotationAngle = connectionRotationAngle;
    os_unfair_lock_unlock(&_lock);
}

- (BOOL)connectionMirrored {
    os_unfair_lock_lock(&_lock);
    BOOL v = _connectionMirrored;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)setConnectionMirrored:(BOOL)connectionMirrored {
    os_unfair_lock_lock(&_lock);
    _connectionMirrored = connectionMirrored;
    os_unfair_lock_unlock(&_lock);
}

- (NSTimeInterval)lastVideoDataOutputTimestamp {
    os_unfair_lock_lock(&_lock);
    NSTimeInterval v = _lastVideoDataOutputTimestamp;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)setLastVideoDataOutputTimestamp:(NSTimeInterval)ts {
    os_unfair_lock_lock(&_lock);
    _lastVideoDataOutputTimestamp = ts;
    os_unfair_lock_unlock(&_lock);
}

- (UIInterfaceOrientation)lastKnownInterfaceOrientation {
    os_unfair_lock_lock(&_lock);
    UIInterfaceOrientation v = _lastKnownInterfaceOrientation;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)setLastKnownInterfaceOrientation:(UIInterfaceOrientation)orient {
    os_unfair_lock_lock(&_lock);
    _lastKnownInterfaceOrientation = orient;
    os_unfair_lock_unlock(&_lock);
}

- (void)registerPreviewLayer:(AVCaptureVideoPreviewLayer *)layer {
    if (!layer) return;
    os_unfair_lock_lock(&_lock);
    [_previewLayers addObject:layer];
    os_unfair_lock_unlock(&_lock);
}

- (NSArray<AVCaptureVideoPreviewLayer *> *)activePreviewLayers {
    os_unfair_lock_lock(&_lock);
    NSArray<AVCaptureVideoPreviewLayer *> *all = [_previewLayers allObjects];
    os_unfair_lock_unlock(&_lock);
    return all;
}

- (void)registerSession:(AVCaptureSession *)session {
    if (!session) return;
    os_unfair_lock_lock(&_lock);
    [_sessions addObject:session];
    os_unfair_lock_unlock(&_lock);
}

- (void)unregisterSession:(AVCaptureSession *)session {
    if (!session) return;
    os_unfair_lock_lock(&_lock);
    [_sessions removeObject:session];
    os_unfair_lock_unlock(&_lock);
}

- (void)refreshInterfaceOrientationOnMainThread {
    dispatch_block_t block = ^{
        UIInterfaceOrientation orientation = UIInterfaceOrientationPortrait;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (scene.activationState == UISceneActivationStateForegroundActive &&
                [scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                #pragma clang diagnostic push
                #pragma clang diagnostic ignored "-Wunguarded-availability-new"
                #pragma clang diagnostic ignored "-Wdeprecated-declarations"
                if ([ws respondsToSelector:@selector(effectiveGeometry)]) {
                    orientation = ws.effectiveGeometry.interfaceOrientation;
                } else {
                    orientation = ws.interfaceOrientation;
                }
                #pragma clang diagnostic pop
                break;
            }
        }
        if (orientation != UIInterfaceOrientationUnknown) {
            self.lastKnownInterfaceOrientation = orientation;
        }
    };

    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

+ (NSString *)stringForPixelFormat:(OSType)pixelFormat {
    if (pixelFormat == 0) return @"N/A";
    if (pixelFormat == kCVPixelFormatType_32BGRA) return @"BGRA";
    char chars[5];
    chars[0] = (char)((pixelFormat >> 24) & 0xFF);
    chars[1] = (char)((pixelFormat >> 16) & 0xFF);
    chars[2] = (char)((pixelFormat >> 8) & 0xFF);
    chars[3] = (char)(pixelFormat & 0xFF);
    chars[4] = '\0';
    return [NSString stringWithUTF8String:chars] ?: @"RAW";
}

@end

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import "VCAMConfig.h"
#import "VCAMSessionState.h"
#import "VCAMFrameProvider.h"
#import "VCAMGlobalClientSync.h"

// Forward declarations so the tweak compiles cleanly on iOS 16.x SDKs
// while invoking native iOS 17-26 APIs dynamically at runtime.
#ifndef __IPHONE_17_0
@interface AVCaptureConnection (VCAMiOS17Compat)
@property (nonatomic, readonly) CGFloat videoRotationAngle;
@end

@interface AVSampleBufferVideoRenderer : NSObject
@property (readonly) AVQueuedSampleBufferRenderingStatus status;
@property (readonly, getter=isReadyForMoreMediaData) BOOL readyForMoreMediaData;
- (void)enqueueSampleBuffer:(CMSampleBufferRef)sampleBuffer;
- (void)flush;
- (void)flushWithRemovalOfDisplayedImage:(BOOL)removeDisplayedImage completionHandler:(void (^ _Nullable)(void))handler;
@end

@interface AVSampleBufferDisplayLayer (VCAMiOS17Compat)
@property (nonatomic, readonly) AVSampleBufferVideoRenderer *sampleBufferRenderer;
@end
#endif

static os_unfair_lock gDelegateHookLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, NSValue *> *gOriginalVideoOutputIMPs = nil;

static const void *kVCAMOverlayLayerKey = &kVCAMOverlayLayerKey;
static const void *kVCAMDisplayLinkProxyKey = &kVCAMDisplayLinkProxyKey;

#pragma mark - Helpers

static CGFloat VCAMRotationAngleForConnection(AVCaptureConnection *connection) {
    if (!connection) return 90.0;
    if ([connection respondsToSelector:@selector(videoRotationAngle)]) {
        return connection.videoRotationAngle;
    }
    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Wdeprecated-declarations"
    switch (connection.videoOrientation) {
        case AVCaptureVideoOrientationPortrait:           return 90.0;
        case AVCaptureVideoOrientationPortraitUpsideDown: return 270.0;
        case AVCaptureVideoOrientationLandscapeLeft:      return 180.0;
        case AVCaptureVideoOrientationLandscapeRight:     return 0.0;
        default:                                          return 90.0;
    }
    #pragma clang diagnostic pop
}

static void VCAMEnqueueSampleOnDisplayLayer(AVSampleBufferDisplayLayer *displayLayer, CMSampleBufferRef sampleBuffer) {
    if (!displayLayer || !sampleBuffer) return;

    if ([displayLayer respondsToSelector:@selector(sampleBufferRenderer)]) {
        AVSampleBufferVideoRenderer *renderer = displayLayer.sampleBufferRenderer;
        if (renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
            [renderer flush];
        }
        if (renderer.isReadyForMoreMediaData) {
            [renderer enqueueSampleBuffer:sampleBuffer];
        }
        return;
    }

    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        [displayLayer flush];
    }
    if (displayLayer.isReadyForMoreMediaData) {
        [displayLayer enqueueSampleBuffer:sampleBuffer];
    }
    #pragma clang diagnostic pop
}

static void VCAMFlushDisplayLayer(AVSampleBufferDisplayLayer *displayLayer) {
    if (!displayLayer) return;
    if ([displayLayer respondsToSelector:@selector(sampleBufferRenderer)]) {
        [displayLayer.sampleBufferRenderer flushWithRemovalOfDisplayedImage:YES completionHandler:nil];
        return;
    }
    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [displayLayer flushAndRemoveImage];
    #pragma clang diagnostic pop
}

#pragma mark - Weak CADisplayLink Proxy (Zero Retain Cycles)

@interface VCAMPreviewDisplayLinkProxy : NSObject
@property (nonatomic, weak) AVCaptureVideoPreviewLayer *previewLayer;
@property (nonatomic, strong) CADisplayLink *displayLink;
- (instancetype)initWithPreviewLayer:(AVCaptureVideoPreviewLayer *)previewLayer;
- (void)invalidate;
@end

@implementation VCAMPreviewDisplayLinkProxy

- (instancetype)initWithPreviewLayer:(AVCaptureVideoPreviewLayer *)previewLayer {
    self = [super init];
    if (self) {
        _previewLayer = previewLayer;
        _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onTick:)];
        if ([_displayLink respondsToSelector:@selector(setPreferredFrameRateRange:)]) {
            _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(24, 60, 30);
        }
        [_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    return self;
}

- (void)invalidate {
    [_displayLink invalidate];
    _displayLink = nil;
}

- (void)dealloc {
    [self invalidate];
}

- (void)onTick:(CADisplayLink *)link {
    AVCaptureVideoPreviewLayer *preview = _previewLayer;
    if (!preview) {
        [self invalidate];
        return;
    }

    AVSampleBufferDisplayLayer *overlay = objc_getAssociatedObject(preview, kVCAMOverlayLayerKey);
    if (!overlay) {
        return;
    }

    BOOL active = [VCAMConfig shared].isEffectivelyActive && [VCAMSessionState shared].cameraRunning;
    if (!active) {
        if (!overlay.hidden) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            overlay.hidden = YES;
            VCAMFlushDisplayLayer(overlay);
            [CATransaction commit];
        }
        return;
    }

    // Keep overlay frame & gravity strictly matched to the host preview layer
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (!CGRectEqualToRect(overlay.frame, preview.bounds)) {
        overlay.frame = preview.bounds;
    }
    if (preview.videoGravity && ![overlay.videoGravity isEqualToString:preview.videoGravity]) {
        overlay.videoGravity = preview.videoGravity;
    }
    overlay.hidden = NO;
    [CATransaction commit];

    // Render frame sized to preview layer bounds (in pixels)
    CGFloat scale = preview.contentsScale;
    if (scale < 1.0) {
        scale = UITraitCollection.currentTraitCollection.displayScale;
    }
    if (scale < 1.0) {
        scale = 2.0;
    }
    CGSize targetSize = CGSizeMake(preview.bounds.size.width * scale, preview.bounds.size.height * scale);
    if (targetSize.width < 16 || targetSize.height < 16) {
        return;
    }

    AVCaptureDevicePosition camPos = [VCAMSessionState shared].cameraPosition;
    __weak AVSampleBufferDisplayLayer *weakOverlay = overlay;
    [[VCAMFrameProvider shared] renderPreviewSampleBufferAsyncForSize:targetSize
                                                       cameraPosition:camPos
                                                           completion:^(CMSampleBufferRef previewSample) {
        AVSampleBufferDisplayLayer *strongOverlay = weakOverlay;
        if (strongOverlay && previewSample) {
            VCAMEnqueueSampleOnDisplayLayer(strongOverlay, previewSample);
        }
    }];
}

@end

static void VCAMEnsureOverlayForPreviewLayer(AVCaptureVideoPreviewLayer *previewLayer) {
    if (!previewLayer) return;

    dispatch_block_t setupBlock = ^{
        AVSampleBufferDisplayLayer *overlay = objc_getAssociatedObject(previewLayer, kVCAMOverlayLayerKey);
        if (!overlay) {
            overlay = [[AVSampleBufferDisplayLayer alloc] init];
            overlay.frame = previewLayer.bounds;
            overlay.videoGravity = previewLayer.videoGravity ?: AVLayerVideoGravityResizeAspectFill;
            overlay.backgroundColor = [UIColor blackColor].CGColor;
            overlay.zPosition = 9999.0;
            overlay.hidden = ![VCAMConfig shared].isEffectivelyActive;

            objc_setAssociatedObject(previewLayer, kVCAMOverlayLayerKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [previewLayer addSublayer:overlay];

            VCAMPreviewDisplayLinkProxy *proxy = [[VCAMPreviewDisplayLinkProxy alloc] initWithPreviewLayer:previewLayer];
            objc_setAssociatedObject(previewLayer, kVCAMDisplayLinkProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [[VCAMSessionState shared] registerPreviewLayer:previewLayer];
        } else if (overlay.superlayer != previewLayer) {
            [previewLayer addSublayer:overlay];
        }
    };

    if ([NSThread isMainThread]) {
        setupBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), setupBlock);
    }
}

#pragma mark - Dynamic VideoDataOutput Delegate Swizzling

typedef void (*VCAMDidOutputSampleBufferIMP)(id, SEL, AVCaptureOutput *, CMSampleBufferRef, AVCaptureConnection *);

static IMP VCAMFindOriginalVideoIMPForClass(Class cls) {
    os_unfair_lock_lock(&gDelegateHookLock);
    Class cur = cls;
    IMP found = NULL;
    while (cur) {
        NSValue *val = gOriginalVideoOutputIMPs[NSStringFromClass(cur)];
        if (val) {
            found = (IMP)[val pointerValue];
            break;
        }
        cur = class_getSuperclass(cur);
    }
    os_unfair_lock_unlock(&gDelegateHookLock);
    return found;
}

static void VCAMSwizzledDidOutputSampleBuffer(id self, SEL _cmd, AVCaptureOutput *output, CMSampleBufferRef sampleBuffer, AVCaptureConnection *connection) {
    VCAMDidOutputSampleBufferIMP origIMP = (VCAMDidOutputSampleBufferIMP)VCAMFindOriginalVideoIMPForClass(object_getClass(self));
    if (!origIMP) {
        return;
    }

    // Only intercept video buffers (never touch audio buffers if delegate handles both!)
    if (![output isKindOfClass:[AVCaptureVideoDataOutput class]] || !sampleBuffer || ![VCAMConfig shared].isEffectivelyActive) {
        origIMP(self, _cmd, output, sampleBuffer, connection);
        return;
    }

    VCAMSessionState *state = [VCAMSessionState shared];
    state.lastVideoDataOutputTimestamp = CACurrentMediaTime();

    CGFloat angle = VCAMRotationAngleForConnection(connection);
    BOOL mirrored = connection ? connection.isVideoMirrored : NO;

    CMSampleBufferRef replacement = [[VCAMFrameProvider shared] copyReplacementSampleBufferMatching:sampleBuffer
                                                                                     cameraPosition:state.cameraPosition
                                                                            connectionRotationAngle:angle
                                                                                 connectionMirrored:mirrored];
    if (replacement) {
        origIMP(self, _cmd, output, replacement, connection);
        CFRelease(replacement);
    } else {
        origIMP(self, _cmd, output, sampleBuffer, connection);
    }
}

static void VCAMHookVideoDataOutputDelegate(id<AVCaptureVideoDataOutputSampleBufferDelegate> delegate) {
    if (!delegate) return;

    Class cls = object_getClass(delegate);
    SEL sel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    if (![delegate respondsToSelector:sel]) {
        return;
    }

    // Find the exact class in the hierarchy that actually defines this method
    Class targetClass = cls;
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;

    IMP currentIMP = method_getImplementation(method);
    if (currentIMP == (IMP)VCAMSwizzledDidOutputSampleBuffer) {
        return;
    }

    // Walk up until we find the owning class implementing this IMP
    while (targetClass) {
        Class superCls = class_getSuperclass(targetClass);
        Method superMethod = superCls ? class_getInstanceMethod(superCls, sel) : NULL;
        if (superMethod && method_getImplementation(superMethod) == currentIMP) {
            targetClass = superCls;
        } else {
            break;
        }
    }
    if (!targetClass) targetClass = cls;

    NSString *className = NSStringFromClass(targetClass);
    os_unfair_lock_lock(&gDelegateHookLock);
    if (!gOriginalVideoOutputIMPs) {
        gOriginalVideoOutputIMPs = [NSMutableDictionary dictionary];
    }
    if (!gOriginalVideoOutputIMPs[className]) {
        IMP orig = method_setImplementation(method, (IMP)VCAMSwizzledDidOutputSampleBuffer);
        if (orig && orig != (IMP)VCAMSwizzledDidOutputSampleBuffer) {
            gOriginalVideoOutputIMPs[className] = [NSValue valueWithPointer:(void *)orig];
        }
    }
    os_unfair_lock_unlock(&gDelegateHookLock);
}

#pragma mark - Logos Hooks

%group VCAMVideoHooksGroup

%hook AVCaptureSession

- (void)addInput:(AVCaptureInput *)input {
    %orig;
    if ([input isKindOfClass:[AVCaptureDeviceInput class]]) {
        AVCaptureDeviceInput *devInput = (AVCaptureDeviceInput *)input;
        if ([devInput.device hasMediaType:AVMediaTypeVideo]) {
            [VCAMSessionState shared].cameraPosition = devInput.device.position;
        }
    }
}

- (void)startRunning {
    // Refresh active video input position before starting
    for (AVCaptureInput *input in self.inputs) {
        if ([input isKindOfClass:[AVCaptureDeviceInput class]]) {
            AVCaptureDeviceInput *devInput = (AVCaptureDeviceInput *)input;
            if ([devInput.device hasMediaType:AVMediaTypeVideo]) {
                [VCAMSessionState shared].cameraPosition = devInput.device.position;
                break;
            }
        }
    }

    VCAMSessionState *state = [VCAMSessionState shared];
    state.cameraRunning = YES;
    [state registerSession:self];
    [state refreshInterfaceOrientationOnMainThread];
    [[VCAMGlobalClientSync shared] syncNow];
    [[VCAMGlobalClientSync shared] pushTelemetryNow];
    [[VCAMFrameProvider shared] resumePlayback];

    %orig;
}

- (void)stopRunning {
    %orig;
    VCAMSessionState *state = [VCAMSessionState shared];
    state.cameraRunning = NO;
    [state unregisterSession:self];
    [[VCAMFrameProvider shared] pausePlayback];
}

%end

%hook AVCaptureVideoDataOutput

- (void)setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)sampleBufferDelegate
                          queue:(dispatch_queue_t)sampleBufferCallbackQueue {
    if (sampleBufferDelegate) {
        VCAMHookVideoDataOutputDelegate(sampleBufferDelegate);
    }
    %orig;
}

%end

%hook AVCaptureVideoPreviewLayer

- (instancetype)initWithSession:(AVCaptureSession *)session {
    self = %orig;
    if (self) {
        VCAMEnsureOverlayForPreviewLayer(self);
    }
    return self;
}

- (instancetype)initWithSessionWithNoConnection:(AVCaptureSession *)session {
    self = %orig;
    if (self) {
        VCAMEnsureOverlayForPreviewLayer(self);
    }
    return self;
}

- (void)setSession:(AVCaptureSession *)session {
    %orig;
    if (session) {
        VCAMEnsureOverlayForPreviewLayer(self);
    }
}

- (void)layoutSublayers {
    %orig;
    AVSampleBufferDisplayLayer *overlay = objc_getAssociatedObject(self, kVCAMOverlayLayerKey);
    if (overlay) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        overlay.frame = self.bounds;
        if (self.videoGravity) {
            overlay.videoGravity = self.videoGravity;
        }
        [CATransaction commit];
    }
}

- (void)setVideoGravity:(AVLayerVideoGravity)videoGravity {
    %orig;
    AVSampleBufferDisplayLayer *overlay = objc_getAssociatedObject(self, kVCAMOverlayLayerKey);
    if (overlay && videoGravity) {
        overlay.videoGravity = videoGravity;
    }
}

%end

%end

#ifdef __cplusplus
extern "C" {
#endif

void VCAMInitVideoHooks(void) {
    %init(VCAMVideoHooksGroup);
}

#ifdef __cplusplus
}
#endif

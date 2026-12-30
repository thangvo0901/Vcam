#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface VCAMSessionState : NSObject

@property (class, readonly, strong) VCAMSessionState *shared;

@property (nonatomic, assign) BOOL cameraRunning;
@property (nonatomic, assign) AVCaptureDevicePosition cameraPosition;
@property (nonatomic, assign) CGSize targetResolution;
@property (nonatomic, assign) OSType targetPixelFormat;
@property (nonatomic, assign) CGFloat connectionRotationAngle; // 0, 90, 180, 270
@property (nonatomic, assign) BOOL connectionMirrored;
@property (nonatomic, assign) NSTimeInterval lastVideoDataOutputTimestamp;
@property (nonatomic, assign) UIInterfaceOrientation lastKnownInterfaceOrientation;

/// Weakly tracks active AVCaptureVideoPreviewLayer instances so preview overlays stay synchronized.
- (void)registerPreviewLayer:(AVCaptureVideoPreviewLayer *)layer;
- (NSArray<AVCaptureVideoPreviewLayer *> *)activePreviewLayers;

/// Weakly tracks active AVCaptureSession instances.
- (void)registerSession:(AVCaptureSession *)session;
- (void)unregisterSession:(AVCaptureSession *)session;

/// Updates cached interface orientation on the main thread (safe to read from background video queues).
- (void)refreshInterfaceOrientationOnMainThread;

/// Returns a human-readable FourCC string (e.g. "BGRA", "420v", "420f") for diagnostics.
+ (NSString *)stringForPixelFormat:(OSType)pixelFormat;

@end

NS_ASSUME_NONNULL_END

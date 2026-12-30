#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreImage/CoreImage.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface VCAMFrameProvider : NSObject

@property (class, readonly, strong) VCAMFrameProvider *shared;

/// Reloads the active media source (video reader, static image, or stream player) based on VCAMConfig.
- (void)reloadSource;

/// Stops playback/reading and releases transient buffers (e.g., when camera stops or VCAM is disabled).
- (void)pausePlayback;

/// Resumes playback (especially for stream URLs) when a camera session starts.
- (void)resumePlayback;

/// Creates a replacement CMSampleBuffer matching the exact resolution, pixel format, and timing
/// of the original camera CMSampleBuffer. Caller owns the returned CMSampleBufferRef (must CFRelease).
- (nullable CMSampleBufferRef)copyReplacementSampleBufferMatching:(CMSampleBufferRef)originalSampleBuffer
                                                   cameraPosition:(AVCaptureDevicePosition)cameraPosition
                                          connectionRotationAngle:(CGFloat)rotationAngle
                                               connectionMirrored:(BOOL)mirrored CF_RETURNS_RETAINED;

/// Creates a CMSampleBuffer ready for AVSampleBufferDisplayLayer preview rendering.
/// Caller owns the returned CMSampleBufferRef (must CFRelease).
- (nullable CMSampleBufferRef)copyPreviewSampleBufferForSize:(CGSize)targetSize
                                              cameraPosition:(AVCaptureDevicePosition)cameraPosition CF_RETURNS_RETAINED;

/// Non-blocking async preview render for CADisplayLink (never blocks the main thread).
/// Automatically drops overlapping ticks if a render is already in flight.
/// The completion block is invoked on a background queue; caller MUST NOT CFRelease sampleBuffer.
- (void)renderPreviewSampleBufferAsyncForSize:(CGSize)targetSize
                               cameraPosition:(AVCaptureDevicePosition)cameraPosition
                                   completion:(void (^)(CMSampleBufferRef _Nullable sampleBuffer))completion;

/// Renders a replacement CVPixelBuffer matching the specified dimensions & pixel format (for PhotoHooks).
/// Caller owns the returned CVPixelBufferRef (must CVPixelBufferRelease).
- (nullable CVPixelBufferRef)copyReplacementPixelBufferWithWidth:(size_t)width
                                                          height:(size_t)height
                                                     pixelFormat:(OSType)pixelFormat
                                                  cameraPosition:(AVCaptureDevicePosition)cameraPosition
                                                      forPreview:(BOOL)forPreview CF_RETURNS_RETAINED;

/// Renders a replacement CGImage matching the specified size (or source natural size if CGSizeZero).
/// Caller owns the returned CGImageRef (must CGImageRelease).
- (nullable CGImageRef)copyReplacementCGImageWithTargetSize:(CGSize)targetSize
                                             cameraPosition:(AVCaptureDevicePosition)cameraPosition CF_RETURNS_RETAINED;

/// Renders replacement JPEG NSData for AVCapturePhoto / AVCaptureStillImageOutput.
- (nullable NSData *)replacementJPEGDataWithTargetSize:(CGSize)targetSize
                                        cameraPosition:(AVCaptureDevicePosition)cameraPosition
                                    compressionQuality:(CGFloat)quality;

@end

NS_ASSUME_NONNULL_END

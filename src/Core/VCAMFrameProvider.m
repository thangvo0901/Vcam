#import "VCAMFrameProvider.h"
#import "VCAMConfig.h"
#import "VCAMSessionState.h"
#import <Metal/Metal.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>

static CGImagePropertyOrientation VCAMOrientationFromAssetTransform(CGAffineTransform t) {
    // Normalize common 90-degree rotation transforms from AVAssetTrack.preferredTransform
    CGFloat a = t.a, b = t.b, c = t.c, d = t.d;
    if (fabs(a) < 0.5 && fabs(d) < 0.5) {
        if (b > 0.5 && c < -0.5) {
            return kCGImagePropertyOrientationRight; // 90 deg CW
        } else if (b < -0.5 && c > 0.5) {
            return kCGImagePropertyOrientationLeft;  // 90 deg CCW
        } else if (b > 0.5 && c > 0.5) {
            return kCGImagePropertyOrientationRightMirrored;
        } else if (b < -0.5 && c < -0.5) {
            return kCGImagePropertyOrientationLeftMirrored;
        }
    } else {
        if (a < -0.5 && d < -0.5) {
            return kCGImagePropertyOrientationDown; // 180 deg
        } else if (a < -0.5 && d > 0.5) {
            return kCGImagePropertyOrientationUpMirrored;
        } else if (a > 0.5 && d < -0.5) {
            return kCGImagePropertyOrientationDownMirrored;
        }
    }
    return kCGImagePropertyOrientationUp;
}

static BOOL VCAMIsYUVPixelFormat(OSType fmt) {
    return (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
            fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
            fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
            fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange);
}

@interface VCAMPixelBufferPoolBox : NSObject
@property (nonatomic, assign, readonly) CVPixelBufferPoolRef pool;
@property (nonatomic, assign, readonly) OSType pixelFormat;
- (instancetype)initWithPool:(CVPixelBufferPoolRef)pool pixelFormat:(OSType)pixelFormat;
@end

@implementation VCAMPixelBufferPoolBox
- (instancetype)initWithPool:(CVPixelBufferPoolRef)pool pixelFormat:(OSType)pixelFormat {
    self = [super init];
    if (self) {
        _pool = pool;
        _pixelFormat = pixelFormat;
    }
    return self;
}
- (void)dealloc {
    if (_pool) {
        CVPixelBufferPoolRelease(_pool);
        _pool = NULL;
    }
}
@end

@implementation VCAMFrameProvider {
    dispatch_queue_t _renderQueue;
    CIContext *_ciContext;
    CGColorSpaceRef _sRGBColorSpace;

    // Source state (accessed only on _renderQueue)
    VCAMSourceType _loadedSourceType;
    NSString *_loadedSourceIdentifier;

    // Video reader (local file)
    AVAssetReader *_assetReader;
    AVAssetReaderTrackOutput *_videoOutput;
    NSURL *_videoURL;
    CGImagePropertyOrientation _videoOrientation;
    CFTimeInterval _videoFrameInterval;
    CFTimeInterval _lastVideoAdvanceTime;

    // Static image
    CIImage *_staticImage;

    // Network stream (HLS / HTTP MP4)
    AVPlayer *_streamPlayer;
    AVPlayerItem *_streamItem;
    AVPlayerItemVideoOutput *_streamVideoOutput;
    CGImagePropertyOrientation _streamOrientation;
    id _streamEndObserver;
    id _streamStallObserver;

    // Last decoded upright source image (prevents black flicker on loop/buffering)
    CIImage *_lastSourceImage;

    // Multi-key CVPixelBufferPool cache (prevents pool thrashing between preview & capture buffers)
    NSMutableDictionary<NSString *, VCAMPixelBufferPoolBox *> *_poolCache;

    // Non-blocking guard for async preview ticks
    os_unfair_lock _previewStateLock;
    BOOL _previewRenderInFlight;
}

+ (instancetype)shared {
    static VCAMFrameProvider *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VCAMFrameProvider alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _renderQueue = dispatch_queue_create("com.vcam.frameprovider.queue", attr);
        _sRGBColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);

        id<MTLDevice> mtlDevice = MTLCreateSystemDefaultDevice();
        NSDictionary *ciOptions = @{
            kCIContextUseSoftwareRenderer: @(mtlDevice == nil),
            kCIContextCacheIntermediates: @NO,
            kCIContextPriorityRequestLow: @NO,
        };
        if (mtlDevice) {
            _ciContext = [CIContext contextWithMTLDevice:mtlDevice options:ciOptions];
        } else {
            _ciContext = [CIContext contextWithOptions:ciOptions];
        }

        _videoOrientation = kCGImagePropertyOrientationUp;
        _streamOrientation = kCGImagePropertyOrientationUp;
        _videoFrameInterval = 1.0 / 30.0;
        _poolCache = [NSMutableDictionary dictionaryWithCapacity:4];
        _previewStateLock = OS_UNFAIR_LOCK_INIT;
        _previewRenderInFlight = NO;

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleMediaSourceDidChange:)
                                                     name:VCAMMediaSourceDidChangeNotification
                                                   object:nil];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleConfigDidChange:)
                                                     name:VCAMConfigDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self teardownSourcesOnQueue];
    [_poolCache removeAllObjects];
    if (_sRGBColorSpace) {
        CGColorSpaceRelease(_sRGBColorSpace);
        _sRGBColorSpace = NULL;
    }
}

#pragma mark - Notifications & Lifecycle

- (void)handleMediaSourceDidChange:(NSNotification *)note {
    [self reloadSource];
}

- (void)handleConfigDidChange:(NSNotification *)note {
    if (![VCAMConfig shared].isEffectivelyActive) {
        [self pausePlayback];
    } else if ([VCAMSessionState shared].cameraRunning) {
        [self resumePlayback];
    }
}

- (void)reloadSource {
    dispatch_async(_renderQueue, ^{
        [self teardownSourcesOnQueue];
        [self ensureSourceLoadedOnQueue];
    });
}

- (void)pausePlayback {
    dispatch_async(_renderQueue, ^{
        if (self->_streamPlayer) {
            [self->_streamPlayer pause];
        }
    });
}

- (void)resumePlayback {
    dispatch_async(_renderQueue, ^{
        [self ensureSourceLoadedOnQueue];
        if (self->_streamPlayer && [VCAMConfig shared].isEffectivelyActive) {
            [self->_streamPlayer play];
        }
    });
}

#pragma mark - Source Management (runs strictly on _renderQueue)

- (void)teardownSourcesOnQueue {
    if (_assetReader) {
        [_assetReader cancelReading];
        _assetReader = nil;
    }
    _videoOutput = nil;
    _videoURL = nil;
    _staticImage = nil;
    _lastSourceImage = nil;

    if (_streamEndObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_streamEndObserver];
        _streamEndObserver = nil;
    }
    if (_streamStallObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_streamStallObserver];
        _streamStallObserver = nil;
    }
    if (_streamItem && _streamVideoOutput) {
        [_streamItem removeOutput:_streamVideoOutput];
    }
    if (_streamPlayer) {
        [_streamPlayer pause];
        [_streamPlayer replaceCurrentItemWithPlayerItem:nil];
        _streamPlayer = nil;
    }
    _streamItem = nil;
    _streamVideoOutput = nil;

    _loadedSourceType = VCAMSourceTypeNone;
    _loadedSourceIdentifier = nil;
}

- (void)ensureSourceLoadedOnQueue {
    VCAMConfig *cfg = [VCAMConfig shared];
    if (!cfg.isEffectivelyActive) {
        return;
    }

    VCAMSourceType targetType = cfg.sourceType;
    NSString *identifier = (targetType == VCAMSourceTypeStreamURL) ? cfg.streamURLString : cfg.mediaPath;
    if (identifier.length == 0) {
        return;
    }

    if (_loadedSourceType == targetType && [_loadedSourceIdentifier isEqualToString:identifier]) {
        // Already loaded; ensure video reader or stream is alive
        if (targetType == VCAMSourceTypeVideo && (!_assetReader || _assetReader.status != AVAssetReaderStatusReading)) {
            [self setupAssetReaderForURL:_videoURL];
        } else if (targetType == VCAMSourceTypeStreamURL && _streamPlayer && _streamPlayer.rate == 0.0f) {
            [_streamPlayer play];
        }
        return;
    }

    [self teardownSourcesOnQueue];
    _loadedSourceType = targetType;
    _loadedSourceIdentifier = [identifier copy];

    switch (targetType) {
        case VCAMSourceTypeVideo: {
            NSURL *url = [NSURL fileURLWithPath:identifier];
            _videoURL = url;
            [self setupAssetReaderForURL:url];
            break;
        }
        case VCAMSourceTypeImage: {
            NSURL *url = [NSURL fileURLWithPath:identifier];
            CIImage *img = [CIImage imageWithContentsOfURL:url options:@{
                kCIImageApplyOrientationProperty: @YES,
            }];
            if (!img) {
                UIImage *uiImg = [UIImage imageWithContentsOfFile:identifier];
                if (uiImg.CGImage) {
                    img = [CIImage imageWithCGImage:uiImg.CGImage];
                }
            }
            _staticImage = img;
            _lastSourceImage = img;
            break;
        }
        case VCAMSourceTypeStreamURL: {
            NSURL *url = [NSURL URLWithString:identifier];
            if (url) {
                [self setupStreamPlayerForURL:url];
            }
            break;
        }
        case VCAMSourceTypeNone:
        default:
            break;
    }
}

- (BOOL)setupAssetReaderForURL:(nullable NSURL *)url {
    if (!url || ![[NSFileManager defaultManager] fileExistsAtPath:url.path]) {
        return NO;
    }

    if (_assetReader) {
        [_assetReader cancelReading];
        _assetReader = nil;
        _videoOutput = nil;
    }

    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:@{
        AVURLAssetPreferPreciseDurationAndTimingKey: @NO,
    }];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    AVAssetTrack *track = tracks.firstObject;
    if (!track) {
        return NO;
    }

    _videoOrientation = VCAMOrientationFromAssetTransform(track.preferredTransform);

    float fps = track.nominalFrameRate;
    if (fps < 5.0f || fps > 120.0f) {
        fps = 30.0f;
    }
    _videoFrameInterval = 1.0 / (double)fps;

    NSError *error = nil;
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&error];
    if (!reader || error) {
        return NO;
    }

    NSDictionary *outputSettings = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track
                                                                                  outputSettings:outputSettings];
    output.alwaysCopiesSampleData = NO;

    if (![reader canAddOutput:output]) {
        return NO;
    }
    [reader addOutput:output];

    if (![reader startReading]) {
        return NO;
    }

    _assetReader = reader;
    _videoOutput = output;
    return YES;
}

- (void)setupStreamPlayerForURL:(NSURL *)url {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];

    NSDictionary *pixelAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    AVPlayerItemVideoOutput *videoOut = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:pixelAttrs];
    [item addOutput:videoOut];

    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    player.muted = YES;
    player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    player.automaticallyWaitsToMinimizeStalling = YES;

    _streamItem = item;
    _streamVideoOutput = videoOut;
    _streamPlayer = player;
    _streamOrientation = kCGImagePropertyOrientationUp;

    __weak typeof(self) weakSelf = self;
    _streamEndObserver = [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                                                           object:item
                                                                            queue:nil
                                                                       usingBlock:^(NSNotification *note) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        dispatch_async(strongSelf->_renderQueue, ^{
            if (strongSelf->_streamPlayer && strongSelf->_streamItem == note.object) {
                [strongSelf->_streamPlayer seekToTime:kCMTimeZero completionHandler:^(BOOL finished) {
                    if (finished) {
                        [strongSelf->_streamPlayer play];
                    }
                }];
            }
        });
    }];

    _streamStallObserver = [[NSNotificationCenter defaultCenter] addObserverForName:AVPlayerItemPlaybackStalledNotification
                                                                             object:item
                                                                              queue:nil
                                                                         usingBlock:^(NSNotification *note) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        dispatch_async(strongSelf->_renderQueue, ^{
            if (strongSelf->_streamPlayer && [VCAMConfig shared].isEffectivelyActive) {
                [strongSelf->_streamPlayer play];
            }
        });
    }];

    [player play];
}

#pragma mark - Pulling Upright Source CIImage (on _renderQueue)

- (nullable CIImage *)nextUprightSourceImageOnQueue {
    [self ensureSourceLoadedOnQueue];

    switch (_loadedSourceType) {
        case VCAMSourceTypeImage: {
            return _staticImage;
        }
        case VCAMSourceTypeVideo: {
            CFTimeInterval now = CACurrentMediaTime();
            if (_lastSourceImage && (now - _lastVideoAdvanceTime) < (_videoFrameInterval * 0.85)) {
                return _lastSourceImage;
            }

            if (!_assetReader || !_videoOutput || _assetReader.status != AVAssetReaderStatusReading) {
                [self setupAssetReaderForURL:_videoURL];
            }

            CMSampleBufferRef sample = _videoOutput ? [_videoOutput copyNextSampleBuffer] : NULL;
            if (!sample) {
                // Seamless loop back to beginning
                if ([self setupAssetReaderForURL:_videoURL]) {
                    sample = [_videoOutput copyNextSampleBuffer];
                }
            }

            if (sample) {
                CVImageBufferRef imgBuf = CMSampleBufferGetImageBuffer(sample);
                if (imgBuf) {
                    CIImage *ci = [CIImage imageWithCVPixelBuffer:imgBuf];
                    if (_videoOrientation != kCGImagePropertyOrientationUp) {
                        ci = [ci imageByApplyingOrientation:_videoOrientation];
                    }
                    _lastSourceImage = ci;
                    _lastVideoAdvanceTime = now;
                }
                CFRelease(sample);
            }
            return _lastSourceImage;
        }
        case VCAMSourceTypeStreamURL: {
            if (!_streamPlayer || !_streamVideoOutput) {
                return _lastSourceImage;
            }
            if (_streamPlayer.rate == 0.0f && _streamItem.status != AVPlayerItemStatusFailed) {
                [_streamPlayer play];
            }
            CMTime itemTime = [_streamVideoOutput itemTimeForHostTime:CACurrentMediaTime()];
            if (CMTIME_IS_VALID(itemTime) && [_streamVideoOutput hasNewPixelBufferForItemTime:itemTime]) {
                CVPixelBufferRef pb = [_streamVideoOutput copyPixelBufferForItemTime:itemTime itemTimeForDisplay:NULL];
                if (pb) {
                    CIImage *ci = [CIImage imageWithCVPixelBuffer:pb];
                    if (_streamOrientation != kCGImagePropertyOrientationUp) {
                        ci = [ci imageByApplyingOrientation:_streamOrientation];
                    }
                    _lastSourceImage = ci;
                    CVPixelBufferRelease(pb);
                }
            }
            return _lastSourceImage;
        }
        case VCAMSourceTypeNone:
        default:
            return nil;
    }
}

#pragma mark - Auto Orientation, Mirror, Resize & Crop Transform

- (CIImage *)transformSourceImage:(CIImage *)sourceImage
                     toTargetSize:(CGSize)targetSize
                   cameraPosition:(AVCaptureDevicePosition)cameraPosition
          connectionRotationAngle:(CGFloat)connectionRotationAngle
               connectionMirrored:(BOOL)connectionMirrored
                  forPreviewLayer:(BOOL)forPreviewLayer {
    if (!sourceImage || targetSize.width <= 0 || targetSize.height <= 0) {
        return sourceImage;
    }

    VCAMConfig *cfg = [VCAMConfig shared];
    CIImage *img = sourceImage;

    // Normalize origin to (0, 0)
    CGRect ext = img.extent;
    if (CGRectIsEmpty(ext) || CGRectIsInfinite(ext)) {
        return img;
    }
    if (ext.origin.x != 0 || ext.origin.y != 0) {
        img = [img imageByApplyingTransform:CGAffineTransformMakeTranslation(-ext.origin.x, -ext.origin.y)];
    }

    // 1. Determine sensor-space auto rotation (applied AFTER upright pan/zoom so X/Y always match screen!)
    CGImagePropertyOrientation sensorRotOrientation = kCGImagePropertyOrientationUp;
    if (!forPreviewLayer) {
        BOOL targetIsLandscape = (targetSize.width > targetSize.height);
        UIInterfaceOrientation uiOrient = [VCAMSessionState shared].lastKnownInterfaceOrientation;
        BOOL uiIsPortrait = UIInterfaceOrientationIsPortrait(uiOrient);

        if (uiIsPortrait && targetIsLandscape) {
            if (cameraPosition == AVCaptureDevicePositionFront) {
                sensorRotOrientation = connectionMirrored ? kCGImagePropertyOrientationLeft : kCGImagePropertyOrientationRight;
            } else {
                sensorRotOrientation = kCGImagePropertyOrientationLeft;
            }
        } else if (!uiIsPortrait && !targetIsLandscape) {
            if (uiOrient == UIInterfaceOrientationLandscapeLeft) {
                sensorRotOrientation = kCGImagePropertyOrientationRight;
            } else {
                sensorRotOrientation = kCGImagePropertyOrientationLeft;
            }
        } else if (uiOrient == UIInterfaceOrientationPortraitUpsideDown) {
            sensorRotOrientation = kCGImagePropertyOrientationDown;
        }
    }

    // Upright canvas dimensions (swapped if sensorRotOrientation rotates 90/270 deg)
    BOOL swapsAxes = (sensorRotOrientation == kCGImagePropertyOrientationLeft ||
                      sensorRotOrientation == kCGImagePropertyOrientationRight);
    CGFloat uprightW = swapsAxes ? targetSize.height : targetSize.width;
    CGFloat uprightH = swapsAxes ? targetSize.width  : targetSize.height;

    // 2. Apply user manual rotation (0/90/180/270) in upright screen space
    VCAMRotationMode rotMode = cfg.rotationMode;
    CGImagePropertyOrientation userRot = kCGImagePropertyOrientationUp;
    if (rotMode == VCAMRotationMode90)       userRot = kCGImagePropertyOrientationRight;
    else if (rotMode == VCAMRotationMode180) userRot = kCGImagePropertyOrientationDown;
    else if (rotMode == VCAMRotationMode270) userRot = kCGImagePropertyOrientationLeft;

    if (userRot != kCGImagePropertyOrientationUp) {
        img = [img imageByApplyingOrientation:userRot];
    }

    // 3. Apply Mirror / Flip (Auto or Manual) in upright screen space
    VCAMMirrorMode mirrorMode = cfg.mirrorMode;
    if (mirrorMode == VCAMMirrorModeHorizontal) {
        img = [img imageByApplyingOrientation:kCGImagePropertyOrientationUpMirrored];
    } else if (mirrorMode == VCAMMirrorModeVertical) {
        img = [img imageByApplyingOrientation:kCGImagePropertyOrientationDownMirrored];
    } else if (mirrorMode == VCAMMirrorModeAuto) {
        if (forPreviewLayer && cameraPosition == AVCaptureDevicePositionFront) {
            img = [img imageByApplyingOrientation:kCGImagePropertyOrientationUpMirrored];
        }
    }

    // Normalize origin after rotation/mirror
    ext = img.extent;
    if (ext.origin.x != 0 || ext.origin.y != 0) {
        img = [img imageByApplyingTransform:CGAffineTransformMakeTranslation(-ext.origin.x, -ext.origin.y)];
    }

    // 4. Base Scale & Crop into upright canvas (uprightW x uprightH)
    CGFloat srcW = img.extent.size.width;
    CGFloat srcH = img.extent.size.height;
    if (srcW <= 0 || srcH <= 0) {
        return img;
    }

    CGRect uprightRect = CGRectMake(0, 0, uprightW, uprightH);
    VCAMScaleMode scaleMode = cfg.scaleMode;

    if (scaleMode == VCAMScaleModeStretch) {
        CGFloat sx = uprightW / srcW;
        CGFloat sy = uprightH / srcH;
        img = [img imageByApplyingTransform:CGAffineTransformMakeScale(sx, sy)];
        img = [img imageByCroppingToRect:uprightRect];
    } else if (scaleMode == VCAMScaleModeAspectFit) {
        CGFloat scale = MIN(uprightW / srcW, uprightH / srcH);
        CGFloat scaledW = srcW * scale;
        CGFloat scaledH = srcH * scale;
        CGFloat tx = (uprightW - scaledW) * 0.5;
        CGFloat ty = (uprightH - scaledH) * 0.5;

        CGAffineTransform t = CGAffineTransformMakeTranslation(tx, ty);
        t = CGAffineTransformScale(t, scale, scale);
        CIImage *scaled = [img imageByApplyingTransform:t];

        CIImage *bg = [[CIImage imageWithColor:[CIColor blackColor]] imageByCroppingToRect:uprightRect];
        img = [[scaled imageByCompositingOverImage:bg] imageByCroppingToRect:uprightRect];
    } else {
        // VCAMScaleModeAspectFill
        CGFloat scale = MAX(uprightW / srcW, uprightH / srcH);
        CGFloat scaledW = srcW * scale;
        CGFloat scaledH = srcH * scale;
        CGFloat tx = (uprightW - scaledW) * 0.5;
        CGFloat ty = (uprightH - scaledH) * 0.5;

        CGAffineTransform t = CGAffineTransformMakeTranslation(tx, ty);
        t = CGAffineTransformScale(t, scale, scale);
        img = [[img imageByApplyingTransform:t] imageByCroppingToRect:uprightRect];
    }

    // 5. Apply Manual Grid Zoom & Pan (1:1 match with Web iPhone SE Preview!)
    CGFloat zoom = cfg.zoom;
    CGFloat offX = cfg.offsetX;
    CGFloat offY = cfg.offsetY;
    if (fabs(zoom - 1.0) > 0.001 || fabs(offX) > 0.001 || fabs(offY) > 0.001) {
        CGFloat cx = uprightW * 0.5;
        CGFloat cy = uprightH * 0.5;
        // CoreImage Y points UP while Web/UIKit Y points DOWN -> negate offY for 1:1 visual match
        CGAffineTransform panZoom = CGAffineTransformIdentity;
        panZoom = CGAffineTransformTranslate(panZoom, cx + offX * uprightW, cy - offY * uprightH);
        panZoom = CGAffineTransformScale(panZoom, zoom, zoom);
        panZoom = CGAffineTransformTranslate(panZoom, -cx, -cy);

        CIImage *moved = [img imageByApplyingTransform:panZoom];
        CIImage *bg = [[CIImage imageWithColor:[CIColor blackColor]] imageByCroppingToRect:uprightRect];
        img = [[moved imageByCompositingOverImage:bg] imageByCroppingToRect:uprightRect];
    }

    // 6. Rotate upright canvas into camera sensor buffer orientation if needed
    if (sensorRotOrientation != kCGImagePropertyOrientationUp) {
        img = [img imageByApplyingOrientation:sensorRotOrientation];
    }

    // Final safety origin & bounds clamp
    ext = img.extent;
    if (ext.origin.x != 0 || ext.origin.y != 0) {
        img = [img imageByApplyingTransform:CGAffineTransformMakeTranslation(-ext.origin.x, -ext.origin.y)];
    }
    return [img imageByCroppingToRect:CGRectMake(0, 0, targetSize.width, targetSize.height)];
}

#pragma mark - CVPixelBufferPool Rendering (on _renderQueue)

- (nullable CVPixelBufferRef)createPooledPixelBufferWithWidth:(size_t)width
                                                       height:(size_t)height
                                                  pixelFormat:(OSType)pixelFormat {
    if (width == 0 || height == 0) {
        return NULL;
    }

    NSString *key = [NSString stringWithFormat:@"%zux%zu_%u", width, height, (unsigned int)pixelFormat];
    VCAMPixelBufferPoolBox *box = _poolCache[key];

    if (!box) {
        if (_poolCache.count >= 4) {
            [_poolCache removeAllObjects];
        }

        NSDictionary *poolAttrs = @{
            (id)kCVPixelBufferPoolMinimumBufferCountKey: @3,
        };
        NSDictionary *pbAttrs = @{
            (id)kCVPixelBufferWidthKey: @(width),
            (id)kCVPixelBufferHeightKey: @(height),
            (id)kCVPixelBufferPixelFormatTypeKey: @(pixelFormat),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        };

        CVPixelBufferPoolRef newPool = NULL;
        CVReturn status = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                                  (__bridge CFDictionaryRef)poolAttrs,
                                                  (__bridge CFDictionaryRef)pbAttrs,
                                                  &newPool);
        if (status != kCVReturnSuccess || !newPool) {
            if (pixelFormat != kCVPixelFormatType_32BGRA) {
                return [self createPooledPixelBufferWithWidth:width height:height pixelFormat:kCVPixelFormatType_32BGRA];
            }
            return NULL;
        }
        box = [[VCAMPixelBufferPoolBox alloc] initWithPool:newPool pixelFormat:pixelFormat];
        _poolCache[key] = box;
    }

    CVPixelBufferRef pb = NULL;
    CVReturn err = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, box.pool, &pb);
    if (err != kCVReturnSuccess || !pb) {
        return NULL;
    }

    if (VCAMIsYUVPixelFormat(box.pixelFormat)) {
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    }

    return pb;
}

- (nullable CVPixelBufferRef)renderPixelBufferOnQueueWithWidth:(size_t)width
                                                        height:(size_t)height
                                                   pixelFormat:(OSType)pixelFormat
                                                cameraPosition:(AVCaptureDevicePosition)cameraPosition
                                       connectionRotationAngle:(CGFloat)rotationAngle
                                            connectionMirrored:(BOOL)mirrored
                                               forPreviewLayer:(BOOL)forPreviewLayer {
    @autoreleasepool {
        CIImage *source = [self nextUprightSourceImageOnQueue];
        if (!source) {
            return NULL;
        }

        CIImage *transformed = [self transformSourceImage:source
                                             toTargetSize:CGSizeMake((CGFloat)width, (CGFloat)height)
                                           cameraPosition:cameraPosition
                                  connectionRotationAngle:rotationAngle
                                       connectionMirrored:mirrored
                                          forPreviewLayer:forPreviewLayer];
        if (!transformed) {
            return NULL;
        }

        CVPixelBufferRef pb = [self createPooledPixelBufferWithWidth:width height:height pixelFormat:pixelFormat];
        if (!pb) {
            return NULL;
        }

        CGRect bounds = CGRectMake(0, 0, (CGFloat)width, (CGFloat)height);
        [_ciContext render:transformed
           toCVPixelBuffer:pb
                    bounds:bounds
                colorSpace:_sRGBColorSpace];
        return pb;
    }
}

#pragma mark - Public Thread-Safe API

- (nullable CMSampleBufferRef)copyReplacementSampleBufferMatching:(CMSampleBufferRef)originalSampleBuffer
                                                   cameraPosition:(AVCaptureDevicePosition)cameraPosition
                                          connectionRotationAngle:(CGFloat)rotationAngle
                                               connectionMirrored:(BOOL)mirrored {
    if (!originalSampleBuffer || ![VCAMConfig shared].isEffectivelyActive) {
        return NULL;
    }

    CVImageBufferRef origImgBuf = CMSampleBufferGetImageBuffer(originalSampleBuffer);
    if (!origImgBuf) {
        return NULL;
    }

    size_t width = CVPixelBufferGetWidth(origImgBuf);
    size_t height = CVPixelBufferGetHeight(origImgBuf);
    OSType pixelFormat = CVPixelBufferGetPixelFormatType(origImgBuf);
    if (width == 0 || height == 0) {
        return NULL;
    }

    VCAMSessionState *state = [VCAMSessionState shared];
    state.targetResolution = CGSizeMake((CGFloat)width, (CGFloat)height);
    state.targetPixelFormat = pixelFormat;
    state.connectionRotationAngle = rotationAngle;
    state.connectionMirrored = mirrored;

    __block CVPixelBufferRef outPB = NULL;
    dispatch_sync(_renderQueue, ^{
        outPB = [self renderPixelBufferOnQueueWithWidth:width
                                                 height:height
                                            pixelFormat:pixelFormat
                                         cameraPosition:cameraPosition
                                connectionRotationAngle:rotationAngle
                                     connectionMirrored:mirrored
                                        forPreviewLayer:NO];
    });

    if (!outPB) {
        return NULL;
    }

    CMSampleTimingInfo timing = kCMTimingInfoInvalid;
    if (CMSampleBufferGetSampleTimingInfo(originalSampleBuffer, 0, &timing) != noErr) {
        timing.presentationTimeStamp = CMSampleBufferGetPresentationTimeStamp(originalSampleBuffer);
        timing.decodeTimeStamp = CMSampleBufferGetDecodeTimeStamp(originalSampleBuffer);
        timing.duration = CMSampleBufferGetDuration(originalSampleBuffer);
    }

    CMVideoFormatDescriptionRef formatDesc = NULL;
    OSStatus fmtErr = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, outPB, &formatDesc);
    if (fmtErr != noErr || !formatDesc) {
        CVPixelBufferRelease(outPB);
        return NULL;
    }

    CMSampleBufferRef outSample = NULL;
    OSStatus sbErr = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault,
                                                              outPB,
                                                              formatDesc,
                                                              &timing,
                                                              &outSample);
    CFRelease(formatDesc);
    CVPixelBufferRelease(outPB);

    if (sbErr != noErr) {
        if (outSample) CFRelease(outSample);
        return NULL;
    }
    return outSample;
}

- (nullable CMSampleBufferRef)copyPreviewSampleBufferForSize:(CGSize)targetSize
                                              cameraPosition:(AVCaptureDevicePosition)cameraPosition {
    if (![VCAMConfig shared].isEffectivelyActive) {
        return NULL;
    }

    // Clamp preview render size for smooth 60fps with minimal memory footprint
    CGFloat w = (targetSize.width > 16) ? targetSize.width : 720.0;
    CGFloat h = (targetSize.height > 16) ? targetSize.height : 1280.0;
    CGFloat maxDim = 1080.0;
    if (MAX(w, h) > maxDim) {
        CGFloat scale = maxDim / MAX(w, h);
        w = floor(w * scale);
        h = floor(h * scale);
    }
    // Keep even dimensions for clean rasterization
    size_t width = (size_t)MAX(2, ((NSInteger)w) & ~1);
    size_t height = (size_t)MAX(2, ((NSInteger)h) & ~1);

    __block CVPixelBufferRef outPB = NULL;
    dispatch_sync(_renderQueue, ^{
        outPB = [self renderPixelBufferOnQueueWithWidth:width
                                                 height:height
                                            pixelFormat:kCVPixelFormatType_32BGRA
                                         cameraPosition:cameraPosition
                                connectionRotationAngle:90.0
                                     connectionMirrored:NO
                                        forPreviewLayer:YES];
    });

    if (!outPB) {
        return NULL;
    }

    CMVideoFormatDescriptionRef formatDesc = NULL;
    OSStatus fmtErr = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, outPB, &formatDesc);
    if (fmtErr != noErr || !formatDesc) {
        CVPixelBufferRelease(outPB);
        return NULL;
    }

    CMSampleTimingInfo timing = {
        .duration = CMTimeMake(1, 30),
        .presentationTimeStamp = CMClockGetTime(CMClockGetHostTimeClock()),
        .decodeTimeStamp = kCMTimeInvalid,
    };

    CMSampleBufferRef outSample = NULL;
    OSStatus sbErr = CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault,
                                                              outPB,
                                                              formatDesc,
                                                              &timing,
                                                              &outSample);
    CFRelease(formatDesc);
    CVPixelBufferRelease(outPB);

    if (sbErr != noErr || !outSample) {
        if (outSample) CFRelease(outSample);
        return NULL;
    }

    // Mark display immediately on AVSampleBufferDisplayLayer
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(outSample, true);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    }

    return outSample;
}

- (void)renderPreviewSampleBufferAsyncForSize:(CGSize)targetSize
                               cameraPosition:(AVCaptureDevicePosition)cameraPosition
                                   completion:(void (^)(CMSampleBufferRef _Nullable sampleBuffer))completion {
    if (!completion || ![VCAMConfig shared].isEffectivelyActive) {
        return;
    }

    os_unfair_lock_lock(&_previewStateLock);
    if (_previewRenderInFlight) {
        os_unfair_lock_unlock(&_previewStateLock);
        return; // Drop tick immediately instead of queuing or blocking main thread
    }
    _previewRenderInFlight = YES;
    os_unfair_lock_unlock(&_previewStateLock);

    CGFloat w = (targetSize.width > 16) ? targetSize.width : 720.0;
    CGFloat h = (targetSize.height > 16) ? targetSize.height : 1280.0;
    CGFloat maxDim = 960.0;
    if (MAX(w, h) > maxDim) {
        CGFloat scale = maxDim / MAX(w, h);
        w = floor(w * scale);
        h = floor(h * scale);
    }
    size_t width = (size_t)MAX(2, ((NSInteger)w) & ~1);
    size_t height = (size_t)MAX(2, ((NSInteger)h) & ~1);

    __weak typeof(self) weakSelf = self;
    dispatch_async(_renderQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        CMSampleBufferRef outSample = NULL;

        if (strongSelf && [VCAMConfig shared].isEffectivelyActive) {
            CVPixelBufferRef outPB = [strongSelf renderPixelBufferOnQueueWithWidth:width
                                                                            height:height
                                                                       pixelFormat:kCVPixelFormatType_32BGRA
                                                                    cameraPosition:cameraPosition
                                                           connectionRotationAngle:90.0
                                                                connectionMirrored:NO
                                                                   forPreviewLayer:YES];
            if (outPB) {
                CMVideoFormatDescriptionRef formatDesc = NULL;
                if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, outPB, &formatDesc) == noErr && formatDesc) {
                    CMSampleTimingInfo timing = {
                        .duration = CMTimeMake(1, 30),
                        .presentationTimeStamp = CMClockGetTime(CMClockGetHostTimeClock()),
                        .decodeTimeStamp = kCMTimeInvalid,
                    };
                    if (CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, outPB, formatDesc, &timing, &outSample) == noErr && outSample) {
                        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(outSample, true);
                        if (attachments && CFArrayGetCount(attachments) > 0) {
                            CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
                            CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
                        }
                    } else if (outSample) {
                        CFRelease(outSample);
                        outSample = NULL;
                    }
                    CFRelease(formatDesc);
                }
                CVPixelBufferRelease(outPB);
            }
        }

        if (outSample) {
            completion(outSample);
            CFRelease(outSample);
        }

        if (strongSelf) {
            os_unfair_lock_lock(&strongSelf->_previewStateLock);
            strongSelf->_previewRenderInFlight = NO;
            os_unfair_lock_unlock(&strongSelf->_previewStateLock);
        }
    });
}

- (nullable CVPixelBufferRef)copyReplacementPixelBufferWithWidth:(size_t)width
                                                          height:(size_t)height
                                                     pixelFormat:(OSType)pixelFormat
                                                  cameraPosition:(AVCaptureDevicePosition)cameraPosition
                                                      forPreview:(BOOL)forPreview {
    if (![VCAMConfig shared].isEffectivelyActive || width == 0 || height == 0) {
        return NULL;
    }

    VCAMSessionState *state = [VCAMSessionState shared];
    __block CVPixelBufferRef outPB = NULL;
    dispatch_sync(_renderQueue, ^{
        outPB = [self renderPixelBufferOnQueueWithWidth:width
                                                 height:height
                                            pixelFormat:pixelFormat
                                         cameraPosition:cameraPosition
                                connectionRotationAngle:state.connectionRotationAngle
                                     connectionMirrored:state.connectionMirrored
                                        forPreviewLayer:forPreview];
    });
    return outPB;
}

- (nullable CGImageRef)copyReplacementCGImageWithTargetSize:(CGSize)targetSize
                                             cameraPosition:(AVCaptureDevicePosition)cameraPosition {
    if (![VCAMConfig shared].isEffectivelyActive) {
        return NULL;
    }

    __block CGImageRef outCGImage = NULL;
    dispatch_sync(_renderQueue, ^{
        @autoreleasepool {
            CIImage *source = [self nextUprightSourceImageOnQueue];
            if (!source) return;

            CGSize dstSize = targetSize;
            if (dstSize.width <= 0 || dstSize.height <= 0) {
                dstSize = source.extent.size;
            }
            if (dstSize.width <= 0 || dstSize.height <= 0) {
                return;
            }

            // Photos are always expected upright in final JPEG/CGImage output
            CIImage *transformed = [self transformSourceImage:source
                                                 toTargetSize:dstSize
                                               cameraPosition:cameraPosition
                                      connectionRotationAngle:90.0
                                           connectionMirrored:NO
                                              forPreviewLayer:YES];
            if (!transformed) return;

            CGRect bounds = CGRectMake(0, 0, dstSize.width, dstSize.height);
            outCGImage = [self->_ciContext createCGImage:transformed fromRect:bounds];
        }
    });
    return outCGImage;
}

- (nullable NSData *)replacementJPEGDataWithTargetSize:(CGSize)targetSize
                                        cameraPosition:(AVCaptureDevicePosition)cameraPosition
                                    compressionQuality:(CGFloat)quality {
    CGImageRef cgImage = [self copyReplacementCGImageWithTargetSize:targetSize cameraPosition:cameraPosition];
    if (!cgImage) {
        return nil;
    }
    UIImage *uiImage = [UIImage imageWithCGImage:cgImage];
    CGImageRelease(cgImage);
    return UIImageJPEGRepresentation(uiImage, quality);
}

@end

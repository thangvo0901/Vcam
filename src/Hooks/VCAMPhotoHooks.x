#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import "VCAMConfig.h"
#import "VCAMSessionState.h"
#import "VCAMFrameProvider.h"

static os_unfair_lock gPhotoHookLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, NSValue *> *gOriginalPhotoDelegateIMPs = nil;

// Associated object keys on AVCapturePhoto instances
static const void *kVCAMPhotoOverrideFlagKey = &kVCAMPhotoOverrideFlagKey;
static const void *kVCAMPhotoJPEGDataKey = &kVCAMPhotoJPEGDataKey;
static const void *kVCAMPhotoBoxKey = &kVCAMPhotoBoxKey;

/// RAII container for CoreFoundation image buffers attached to an AVCapturePhoto instance.
@interface VCAMPhotoBufferBox : NSObject
@property (nonatomic, assign, nullable) CVPixelBufferRef pixelBuffer;
@property (nonatomic, assign, nullable) CVPixelBufferRef previewPixelBuffer;
@property (nonatomic, assign, nullable) CGImageRef cgImage;
@end

@implementation VCAMPhotoBufferBox
- (void)dealloc {
    if (_pixelBuffer) {
        CVPixelBufferRelease(_pixelBuffer);
        _pixelBuffer = NULL;
    }
    if (_previewPixelBuffer) {
        CVPixelBufferRelease(_previewPixelBuffer);
        _previewPixelBuffer = NULL;
    }
    if (_cgImage) {
        CGImageRelease(_cgImage);
        _cgImage = NULL;
    }
}
@end

static VCAMPhotoBufferBox *VCAMPhotoBoxForInstance(AVCapturePhoto *photo) {
    VCAMPhotoBufferBox *box = objc_getAssociatedObject(photo, kVCAMPhotoBoxKey);
    if (!box) {
        box = [[VCAMPhotoBufferBox alloc] init];
        objc_setAssociatedObject(photo, kVCAMPhotoBoxKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return box;
}

static CGSize VCAMResolvePhotoTargetSize(AVCapturePhoto *photo) {
    CMVideoDimensions dims = photo.resolvedSettings.photoDimensions;
    if (dims.width > 0 && dims.height > 0) {
        return CGSizeMake((CGFloat)dims.width, (CGFloat)dims.height);
    }
    CGSize sessionRes = [VCAMSessionState shared].targetResolution;
    if (sessionRes.width > 0 && sessionRes.height > 0) {
        return sessionRes;
    }
    UIInterfaceOrientation orient = [VCAMSessionState shared].lastKnownInterfaceOrientation;
    return UIInterfaceOrientationIsLandscape(orient) ? CGSizeMake(1920.0, 1080.0) : CGSizeMake(1080.0, 1920.0);
}

static void VCAMMarkPhotoForReplacement(AVCapturePhoto *photo) {
    if (!photo) return;
    objc_setAssociatedObject(photo, kVCAMPhotoOverrideFlagKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static BOOL VCAMIsPhotoMarkedForReplacement(AVCapturePhoto *photo) {
    if (!photo) return NO;
    return [objc_getAssociatedObject(photo, kVCAMPhotoOverrideFlagKey) boolValue];
}

#pragma mark - Dynamic AVCapturePhotoCaptureDelegate Swizzling

typedef void (*VCAMDidFinishProcessingPhotoIMP)(id, SEL, AVCapturePhotoOutput *, AVCapturePhoto *, NSError *);

static IMP VCAMFindOriginalPhotoIMPForClass(Class cls) {
    os_unfair_lock_lock(&gPhotoHookLock);
    Class cur = cls;
    IMP found = NULL;
    while (cur) {
        NSValue *val = gOriginalPhotoDelegateIMPs[NSStringFromClass(cur)];
        if (val) {
            found = (IMP)[val pointerValue];
            break;
        }
        cur = class_getSuperclass(cur);
    }
    os_unfair_lock_unlock(&gPhotoHookLock);
    return found;
}

static void VCAMSwizzledDidFinishProcessingPhoto(id self, SEL _cmd, AVCapturePhotoOutput *output, AVCapturePhoto *photo, NSError *error) {
    VCAMDidFinishProcessingPhotoIMP origIMP = (VCAMDidFinishProcessingPhotoIMP)VCAMFindOriginalPhotoIMPForClass(object_getClass(self));
    if (!origIMP) return;

    if (!error && photo && [VCAMConfig shared].isEffectivelyActive) {
        VCAMMarkPhotoForReplacement(photo);
    }
    origIMP(self, _cmd, output, photo, error);
}

static void VCAMHookPhotoDelegate(id<AVCapturePhotoCaptureDelegate> delegate) {
    if (!delegate) return;

    Class cls = object_getClass(delegate);
    SEL sel = @selector(captureOutput:didFinishProcessingPhoto:error:);
    if (![delegate respondsToSelector:sel]) {
        return;
    }

    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;

    IMP currentIMP = method_getImplementation(method);
    if (currentIMP == (IMP)VCAMSwizzledDidFinishProcessingPhoto) {
        return;
    }

    Class targetClass = cls;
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
    os_unfair_lock_lock(&gPhotoHookLock);
    if (!gOriginalPhotoDelegateIMPs) {
        gOriginalPhotoDelegateIMPs = [NSMutableDictionary dictionary];
    }
    if (!gOriginalPhotoDelegateIMPs[className]) {
        IMP orig = method_setImplementation(method, (IMP)VCAMSwizzledDidFinishProcessingPhoto);
        if (orig && orig != (IMP)VCAMSwizzledDidFinishProcessingPhoto) {
            gOriginalPhotoDelegateIMPs[className] = [NSValue valueWithPointer:(void *)orig];
        }
    }
    os_unfair_lock_unlock(&gPhotoHookLock);
}

#pragma mark - Logos Hooks

%group VCAMPhotoHooksGroup

%hook AVCapturePhotoOutput

- (void)capturePhotoWithSettings:(AVCapturePhotoSettings *)settings
                        delegate:(id<AVCapturePhotoCaptureDelegate>)delegate {
    if (delegate) {
        VCAMHookPhotoDelegate(delegate);
    }
    %orig;
}

%end

%hook AVCapturePhoto

- (NSData *)fileDataRepresentation {
    if (!VCAMIsPhotoMarkedForReplacement(self) || ![VCAMConfig shared].isEffectivelyActive) {
        return %orig;
    }

    NSData *cached = objc_getAssociatedObject(self, kVCAMPhotoJPEGDataKey);
    if (cached) {
        return cached;
    }

    CGSize targetSize = VCAMResolvePhotoTargetSize(self);
    AVCaptureDevicePosition camPos = [VCAMSessionState shared].cameraPosition;
    NSData *jpeg = [[VCAMFrameProvider shared] replacementJPEGDataWithTargetSize:targetSize
                                                                  cameraPosition:camPos
                                                              compressionQuality:0.92];
    if (jpeg) {
        objc_setAssociatedObject(self, kVCAMPhotoJPEGDataKey, jpeg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return jpeg;
    }
    return %orig;
}

- (NSData *)fileDataRepresentationWithCustomizer:(id<AVCapturePhotoFileDataRepresentationCustomizer>)customizer {
    if (!VCAMIsPhotoMarkedForReplacement(self) || ![VCAMConfig shared].isEffectivelyActive) {
        return %orig;
    }
    NSData *jpeg = [self fileDataRepresentation];
    return jpeg ?: %orig;
}

- (CVPixelBufferRef)pixelBuffer {
    if (!VCAMIsPhotoMarkedForReplacement(self) || ![VCAMConfig shared].isEffectivelyActive) {
        return %orig;
    }

    VCAMPhotoBufferBox *box = VCAMPhotoBoxForInstance(self);
    if (box.pixelBuffer) {
        return box.pixelBuffer;
    }

    CVPixelBufferRef origPB = %orig;
    size_t w = origPB ? CVPixelBufferGetWidth(origPB) : (size_t)VCAMResolvePhotoTargetSize(self).width;
    size_t h = origPB ? CVPixelBufferGetHeight(origPB) : (size_t)VCAMResolvePhotoTargetSize(self).height;
    OSType fmt = origPB ? CVPixelBufferGetPixelFormatType(origPB) : kCVPixelFormatType_32BGRA;

    CVPixelBufferRef replaced = [[VCAMFrameProvider shared] copyReplacementPixelBufferWithWidth:w
                                                                                         height:h
                                                                                    pixelFormat:fmt
                                                                                 cameraPosition:[VCAMSessionState shared].cameraPosition
                                                                                     forPreview:YES];
    if (replaced) {
        box.pixelBuffer = replaced; // box takes ownership and releases in dealloc
        return box.pixelBuffer;
    }
    return origPB;
}

- (CVPixelBufferRef)previewPixelBuffer {
    if (!VCAMIsPhotoMarkedForReplacement(self) || ![VCAMConfig shared].isEffectivelyActive) {
        return %orig;
    }

    VCAMPhotoBufferBox *box = VCAMPhotoBoxForInstance(self);
    if (box.previewPixelBuffer) {
        return box.previewPixelBuffer;
    }

    CVPixelBufferRef origPB = %orig;
    if (!origPB) {
        return NULL;
    }

    size_t w = CVPixelBufferGetWidth(origPB);
    size_t h = CVPixelBufferGetHeight(origPB);
    OSType fmt = CVPixelBufferGetPixelFormatType(origPB);

    CVPixelBufferRef replaced = [[VCAMFrameProvider shared] copyReplacementPixelBufferWithWidth:w
                                                                                         height:h
                                                                                    pixelFormat:fmt
                                                                                 cameraPosition:[VCAMSessionState shared].cameraPosition
                                                                                     forPreview:YES];
    if (replaced) {
        box.previewPixelBuffer = replaced;
        return box.previewPixelBuffer;
    }
    return origPB;
}

- (CGImageRef)CGImageRepresentation {
    if (!VCAMIsPhotoMarkedForReplacement(self) || ![VCAMConfig shared].isEffectivelyActive) {
        return %orig;
    }

    VCAMPhotoBufferBox *box = VCAMPhotoBoxForInstance(self);
    if (box.cgImage) {
        return box.cgImage;
    }

    CGSize targetSize = VCAMResolvePhotoTargetSize(self);
    CGImageRef cgImg = [[VCAMFrameProvider shared] copyReplacementCGImageWithTargetSize:targetSize
                                                                         cameraPosition:[VCAMSessionState shared].cameraPosition];
    if (cgImg) {
        box.cgImage = cgImg; // box takes ownership and releases in dealloc
        return box.cgImage;
    }
    return %orig;
}

- (CGImageRef)previewCGImageRepresentation {
    if (!VCAMIsPhotoMarkedForReplacement(self) || ![VCAMConfig shared].isEffectivelyActive) {
        return %orig;
    }
    return [self CGImageRepresentation];
}

%end

// Legacy fallback for older apps still calling AVCaptureStillImageOutput
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

%hook AVCaptureStillImageOutput

- (void)captureStillImageAsynchronouslyFromConnection:(AVCaptureConnection *)connection
                                    completionHandler:(void (^)(CMSampleBufferRef imageDataSampleBuffer, NSError *error))handler {
    if (!handler || ![VCAMConfig shared].isEffectivelyActive) {
        %orig;
        return;
    }

    void (^wrappedHandler)(CMSampleBufferRef, NSError *) = ^(CMSampleBufferRef imageDataSampleBuffer, NSError *error) {
        if (!error && imageDataSampleBuffer && [VCAMConfig shared].isEffectivelyActive) {
            AVCaptureDevicePosition camPos = [VCAMSessionState shared].cameraPosition;
            CMSampleBufferRef replaced = [[VCAMFrameProvider shared] copyReplacementSampleBufferMatching:imageDataSampleBuffer
                                                                                          cameraPosition:camPos
                                                                                 connectionRotationAngle:90.0
                                                                                      connectionMirrored:NO];
            if (replaced) {
                handler(replaced, nil);
                CFRelease(replaced);
                return;
            }
        }
        handler(imageDataSampleBuffer, error);
    };

    %orig(connection, wrappedHandler);
}

+ (NSData *)jpegStillImageNSDataRepresentation:(CMSampleBufferRef)jpegSampleBuffer {
    if ([VCAMConfig shared].isEffectivelyActive) {
        CGSize targetSize = [VCAMSessionState shared].targetResolution;
        if (targetSize.width <= 0 || targetSize.height <= 0) {
            targetSize = CGSizeMake(1080.0, 1920.0);
        }
        NSData *jpeg = [[VCAMFrameProvider shared] replacementJPEGDataWithTargetSize:targetSize
                                                                      cameraPosition:[VCAMSessionState shared].cameraPosition
                                                                  compressionQuality:0.92];
        if (jpeg) {
            return jpeg;
        }
    }
    return %orig;
}

%end

#pragma clang diagnostic pop

%end

#ifdef __cplusplus
extern "C" {
#endif

void VCAMInitPhotoHooks(void) {
    %init(VCAMPhotoHooksGroup);
}

#ifdef __cplusplus
}
#endif

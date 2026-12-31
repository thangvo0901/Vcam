#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Synchronizes global VCAM config & media into sandboxed client apps
/// (Apple Camera, App Store apps, Safari WebKit.GPU) via:
///   Channel 1: Direct read of /var/mobile/Media/VCAM/ (0ms when readable)
///   Channel 2: Raw POSIX TCP loopback 127.0.0.1:8899 (bypasses App Sandbox & ATS)
@interface VCAMGlobalClientSync : NSObject

@property (class, readonly, strong) VCAMGlobalClientSync *shared;

- (void)start;
- (void)syncNow;
- (void)pushTelemetryNow;

@end

NS_ASSUME_NONNULL_END

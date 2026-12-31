#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, VCAMSourceType) {
    VCAMSourceTypeNone = 0,
    VCAMSourceTypeVideo = 1,
    VCAMSourceTypeImage = 2,
    VCAMSourceTypeStreamURL = 3,
};

typedef NS_ENUM(NSInteger, VCAMDeliveryMode) {
    VCAMDeliveryModeIPhone = 0, // Local media picker / stream URL on iPhone
    VCAMDeliveryModeWiFi   = 1, // Local Wi-Fi LAN HTTP server on iPhone
    VCAMDeliveryModeOnline = 2, // Cloudflare Workers + R2 Cloud Relay (Default)
};

typedef NS_ENUM(NSInteger, VCAMScaleMode) {
    VCAMScaleModeAspectFill = 0, // Center-crop to fill target buffer (no black bars, no distortion)
    VCAMScaleModeAspectFit = 1,  // Fit inside target buffer (letterbox/pillarbox)
    VCAMScaleModeStretch = 2,    // Stretch to exact target dimensions
};

typedef NS_ENUM(NSInteger, VCAMRotationMode) {
    VCAMRotationModeAuto = 0, // Automatically align with camera orientation & buffer aspect
    VCAMRotationMode0 = 1,
    VCAMRotationMode90 = 2,
    VCAMRotationMode180 = 3,
    VCAMRotationMode270 = 4,
};

typedef NS_ENUM(NSInteger, VCAMMirrorMode) {
    VCAMMirrorModeAuto = 0,       // Mirror automatically for front camera when appropriate
    VCAMMirrorModeOff = 1,        // No mirroring
    VCAMMirrorModeHorizontal = 2, // Force horizontal flip
    VCAMMirrorModeVertical = 3,   // Force vertical flip
};

typedef NS_ENUM(NSInteger, VCAMLanguage) {
    VCAMLanguageVietnamese = 0,
    VCAMLanguageEnglish = 1,
};

/// Posted whenever VCAM configuration or active media source changes.
FOUNDATION_EXPORT NSNotificationName const VCAMConfigDidChangeNotification;

/// Posted specifically when the media source (type, file path, or URL) changes and needs reload.
FOUNDATION_EXPORT NSNotificationName const VCAMMediaSourceDidChangeNotification;

@interface VCAMConfig : NSObject

@property (class, readonly, strong) VCAMConfig *shared;

@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) VCAMSourceType sourceType;
@property (nonatomic, copy, nullable) NSString *mediaPath;
@property (nonatomic, copy, nullable) NSString *streamURLString;
@property (nonatomic, assign) VCAMScaleMode scaleMode;
@property (nonatomic, assign) VCAMRotationMode rotationMode;
@property (nonatomic, assign) VCAMMirrorMode mirrorMode;
@property (nonatomic, assign) CGFloat zoom;    // 0.50 .. 3.00 (default 1.0)
@property (nonatomic, assign) CGFloat offsetX; // -0.85 .. +0.85 (normalized width fraction)
@property (nonatomic, assign) CGFloat offsetY; // -0.85 .. +0.85 (normalized height fraction)
@property (nonatomic, assign) VCAMDeliveryMode deliveryMode;
@property (nonatomic, assign) BOOL webServerEnabled;
@property (nonatomic, assign) BOOL cloudSyncEnabled;
@property (nonatomic, copy, nullable) NSString *cloudServerURL;
@property (nonatomic, copy) NSString *cloudDeviceId;
@property (nonatomic, assign) VCAMLanguage language;
@property (nonatomic, assign) CGPoint floatingButtonPosition; // (-1, -1) means default position

/// Returns YES if enabled AND a valid media source (existing file or non-empty URL) is configured.
@property (nonatomic, readonly) BOOL isEffectivelyActive;

/// App-sandboxed persistent directory for imported VCAM media (100% RootHide/Rootless sandbox safe).
- (NSString *)storageDirectoryPath;

/// Imports a local video file from a temporary picker URL into persistent storage and activates Video source.
- (BOOL)importVideoFromURL:(NSURL *)sourceURL error:(NSError *_Nullable *_Nullable)error;

/// Imports a local image file or NSData into persistent storage and activates Image source.
- (BOOL)importImageFromURL:(NSURL *)sourceURL error:(NSError *_Nullable *_Nullable)error;
- (BOOL)importImageData:(NSData *)imageData fileExtension:(NSString *)ext error:(NSError *_Nullable *_Nullable)error;

/// Configures a network stream URL (HLS .m3u8, HTTP/HTTPS .mp4/.mov, etc.) and activates StreamURL source.
- (BOOL)setActiveStreamURLString:(NSString *)urlString;

/// Clears the current media source and disables replacement.
- (void)clearSource;

/// Resets scale, rotation, mirror, zoom, and pan offsets back to defaults.
- (void)resetTransform;

/// Localized string lookup using current VCAMLanguage (VI / EN).
- (NSString *)localizedStringForKey:(NSString *)key;

@end

/// Convenience localization macro.
static inline NSString *VCAMLoc(NSString *key) {
    return [[VCAMConfig shared] localizedStringForKey:key];
}

NS_ASSUME_NONNULL_END

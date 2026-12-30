#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Posted on main thread when the LAN Web Server starts, stops, or changes bound port/IP.
FOUNDATION_EXPORT NSNotificationName const VCAMWebServerStateDidChangeNotification;

@interface VCAMWebServer : NSObject

@property (class, readonly, strong) VCAMWebServer *shared;

@property (nonatomic, readonly) BOOL isRunning;
@property (nonatomic, readonly) uint16_t port;

/// Full LAN URL (e.g., "http://192.168.1.15:8899"), or nil if stopped or no LAN IP found.
@property (nonatomic, readonly, nullable) NSString *serverURLString;

/// Current device Wi-Fi / LAN IPv4 address, or nil if unavailable.
+ (nullable NSString *)localLANIPAddress;

/// Starts listening if enabled in VCAMConfig. Safe to call multiple times.
- (void)syncWithConfig;

- (BOOL)startServer;
- (void)stopServer;

@end

NS_ASSUME_NONNULL_END

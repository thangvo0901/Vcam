#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSNotificationName const VCAMCloudSyncStateDidChangeNotification;

typedef NS_ENUM(NSInteger, VCAMCloudSyncStatus) {
    VCAMCloudSyncStatusDisabled = 0,
    VCAMCloudSyncStatusNoServerURL = 1,
    VCAMCloudSyncStatusConnecting = 2,
    VCAMCloudSyncStatusConnected = 3,
    VCAMCloudSyncStatusDownloading = 4,
    VCAMCloudSyncStatusError = 5,
};

@interface VCAMCloudSync : NSObject

@property (class, readonly, strong) VCAMCloudSync *shared;

@property (nonatomic, readonly) VCAMCloudSyncStatus status;
@property (nonatomic, readonly, copy) NSString *statusText;

/// Syncs polling timer with VCAMConfig (deliveryMode == Online && cloudSyncEnabled).
- (void)syncWithConfig;

/// Triggers an immediate poll (resets cached versions if forceReload is YES).
- (void)syncNowWithForceReload:(BOOL)forceReload;

@end

NS_ASSUME_NONNULL_END

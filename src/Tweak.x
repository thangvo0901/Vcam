#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "VCAMConfig.h"
#import "VCAMFrameProvider.h"
#import "VCAMWebServer.h"
#import "VCAMCloudSync.h"
#import "VCAMFloatingUI.h"

#ifdef __cplusplus
extern "C" {
#endif

void VCAMInitVideoHooks(void);
void VCAMInitPhotoHooks(void);

#ifdef __cplusplus
}
#endif

static BOOL VCAMShouldLoadInCurrentProcess(void) {
    NSBundle *mainBundle = [NSBundle mainBundle];
    NSString *bundlePath = mainBundle.bundlePath ?: @"";
    NSString *bundleID = mainBundle.bundleIdentifier ?: @"";

    // Must be an actual .app bundle and never an app extension (.appex)
    if (![bundlePath hasSuffix:@".app"] || [bundlePath containsString:@".appex"]) {
        return NO;
    }

    // CRITICAL for iOS 17-26: Block all system UI host/service .app bundles under /System/Library/
    // (e.g. InputUI.app, PhotosUIService.app, PosterBoard.app, ContinuityCaptureShieldUI.app)
    // which otherwise spawn a second unclickable floating button overlaid on top of user apps!
    if ([bundlePath hasPrefix:@"/System/Library/"] ||
        [bundlePath hasPrefix:@"/private/System/Library/"] ||
        [bundlePath containsString:@"/CoreServices/"] ||
        [bundlePath containsString:@"/PrivateFrameworks/"] ||
        [bundlePath containsString:@"/Frameworks/"]) {
        return NO;
    }

    // Only allow standard user/App Store apps or regular Apple apps under /Applications/
    BOOL isUserApp = ([bundlePath containsString:@"/Bundle/Application/"] ||
                      [bundlePath hasPrefix:@"/Applications/"] ||
                      [bundlePath hasPrefix:@"/private/var/staged_system_apps/"] ||
                      [bundlePath hasPrefix:@"/var/staged_system_apps/"]);
    if (!isUserApp) {
        return NO;
    }

    // Exclude system utility/jailbreak manager apps that never need a virtual camera overlay
    static NSSet<NSString *> *excludedBundles = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        excludedBundles = [NSSet setWithArray:@[
            @"com.apple.springboard",
            @"com.apple.backboardd",
            @"com.apple.Preferences",
            @"com.apple.Spotlight",
            @"com.apple.PosterBoard",
            @"com.apple.InCallService",
            @"com.apple.InputUI",
            @"com.apple.PhotosUIService",
            @"com.apple.SafariViewService",
            @"com.tigisoftware.Filza",
            @"org.coolstar.SileoStore",
            @"xyz.willy.Zebra",
            @"com.opa334.Dopamine",
            @"com.opa334.Dopamine-roothide",
            @"com.roothide.manager",
        ]];
    });

    if (bundleID.length > 0 && [excludedBundles containsObject:bundleID]) {
        return NO;
    }

    return YES;
}

%ctor {
    @autoreleasepool {
        if (!VCAMShouldLoadInCurrentProcess()) {
            return;
        }

        // Initialize core singletons
        (void)[VCAMConfig shared];
        (void)[VCAMFrameProvider shared];
        [[VCAMWebServer shared] syncWithConfig];
        [[VCAMCloudSync shared] syncWithConfig];

        // Activate modular Logos hooks & pure UIKit floating controller
        VCAMInitVideoHooks();
        VCAMInitPhotoHooks();
        VCAMInitFloatingUI();
    }
}

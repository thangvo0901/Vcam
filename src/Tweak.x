#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "VCAMConfig.h"
#import "VCAMFrameProvider.h"
#import "VCAMWebServer.h"
#import "VCAMCloudSync.h"
#import "VCAMGlobalClientSync.h"
#import "VCAMFloatingUI.h"

#ifdef __cplusplus
extern "C" {
#endif

void VCAMInitVideoHooks(void);
void VCAMInitPhotoHooks(void);

#ifdef __cplusplus
}
#endif

typedef NS_ENUM(NSInteger, VCAMInjectionMode) {
    VCAMInjectionModeSkip = 0,
    VCAMInjectionModeSpringBoardMaster = 1,
    VCAMInjectionModeClientCamera = 2,
};

static VCAMInjectionMode VCAMResolveInjectionMode(void) {
    NSBundle *mainBundle = [NSBundle mainBundle];
    NSString *bundlePath = mainBundle.bundlePath ?: @"";
    NSString *bundleID = mainBundle.bundleIdentifier ?: @"";

    // 1. SpringBoard acts as the single 24/7 Master Hub (Global Floating Button + Cloud/Wi-Fi Hub)
    if ([bundleID isEqualToString:@"com.apple.springboard"]) {
        return VCAMInjectionModeSpringBoardMaster;
    }

    // 2. Skip our own Home Screen app (VCAM.app runs completely standalone with zero symbol conflicts)
    if ([bundleID isEqualToString:@"com.vcam.app"]) {
        return VCAMInjectionModeSkip;
    }

    // 3. Support Safari / WKWebView WebRTC camera capture process (com.apple.WebKit.GPU)
    if ([bundleID isEqualToString:@"com.apple.WebKit.GPU"] ||
        [bundlePath containsString:@"com.apple.WebKit.GPU.xpc"]) {
        return VCAMInjectionModeClientCamera;
    }

    // 4. Must be an actual .app bundle and never an app extension (.appex)
    if (![bundlePath hasSuffix:@".app"] || [bundlePath containsString:@".appex"]) {
        return VCAMInjectionModeSkip;
    }

    // Block all system UI host/service .app bundles under /System/Library/
    if ([bundlePath hasPrefix:@"/System/Library/"] ||
        [bundlePath hasPrefix:@"/private/System/Library/"] ||
        [bundlePath containsString:@"/CoreServices/"] ||
        [bundlePath containsString:@"/PrivateFrameworks/"] ||
        [bundlePath containsString:@"/Frameworks/"]) {
        return VCAMInjectionModeSkip;
    }

    // Allow standard user/App Store apps and regular Apple apps (including Apple Camera)
    BOOL isUserOrAppleApp = ([bundlePath containsString:@"/Bundle/Application/"] ||
                             [bundlePath hasPrefix:@"/Applications/"] ||
                             [bundlePath hasPrefix:@"/private/var/staged_system_apps/"] ||
                             [bundlePath hasPrefix:@"/var/staged_system_apps/"]);
    if (!isUserOrAppleApp) {
        return VCAMInjectionModeSkip;
    }

    static NSSet<NSString *> *excludedBundles = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        excludedBundles = [NSSet setWithArray:@[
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
        return VCAMInjectionModeSkip;
    }

    return VCAMInjectionModeClientCamera;
}

%ctor {
    @autoreleasepool {
        VCAMInjectionMode mode = VCAMResolveInjectionMode();
        if (mode == VCAMInjectionModeSkip) {
            return;
        }

        if (mode == VCAMInjectionModeSpringBoardMaster) {
            // Single 24/7 Master Hub: Global Config, Local/LAN Hub, Cloudflare Online Sync, Global Floating Button
            (void)[VCAMConfig shared];
            [[VCAMWebServer shared] syncWithConfig];
            [[VCAMCloudSync shared] syncWithConfig];
            VCAMInitFloatingUI();
            return;
        }

        // Client Camera App (Apple Camera, Zalo, TikTok, Messenger, Safari WebKit.GPU, etc.)
        // Zero duplicate floating buttons, zero duplicate network polling — syncs instantly from Master Hub!
        (void)[VCAMConfig shared];
        (void)[VCAMFrameProvider shared];
        [[VCAMGlobalClientSync shared] start];
        VCAMInitVideoHooks();
        VCAMInitPhotoHooks();
    }
}

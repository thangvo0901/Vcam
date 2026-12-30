#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "VCAMConfig.h"
#import "VCAMFrameProvider.h"
#import "VCAMWebServer.h"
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

    // Only load inside actual iOS UI apps (.app); never load in app extensions (.appex) or background daemons
    if (![bundlePath hasSuffix:@".app"] || [bundlePath containsString:@".appex"]) {
        return NO;
    }

    // Never inject UI or hooks into SpringBoard or system UI shells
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

        // Activate modular Logos hooks & pure UIKit floating controller
        VCAMInitVideoHooks();
        VCAMInitPhotoHooks();
        VCAMInitFloatingUI();
    }
}

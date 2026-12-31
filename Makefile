# VCAM v2.4.0 - Global Virtual Camera Tweak + Home Screen App (VCAM.app)
# Supports Dopamine RootHide (iphoneos-arm64e), Rootless (iphoneos-arm64), & Rootful (iOS 15 - 26, iPhone SE 2)
# Usage:
#   make SCHEME=roothide FINALPACKAGE=1 package  -> Dopamine RootHide (iphoneos-arm64e.deb)
#   make SCHEME=rootless FINALPACKAGE=1 package  -> Dopamine Rootless (iphoneos-arm64.deb)
#   make SCHEME=rootful  FINALPACKAGE=1 package  -> Classic Rootful   (iphoneos-arm.deb)

SCHEME ?= roothide
export SCHEME

ifeq ($(SCHEME),rootless)
    THEOS_PACKAGE_SCHEME = rootless
    VCAM_SCHEME_MACRO = -DVCAM_SCHEME_ROOTLESS=1
    VCAM_EXTRA_LDFLAGS = -Wl,-rpath,/var/jb/Library/Frameworks -Wl,-rpath,/var/jb/usr/lib
else ifeq ($(SCHEME),rootful)
    THEOS_PACKAGE_SCHEME =
    VCAM_SCHEME_MACRO = -DVCAM_SCHEME_ROOTFUL=1
    VCAM_EXTRA_LDFLAGS = -Wl,-rpath,/Library/Frameworks -Wl,-rpath,/usr/lib
else
    THEOS_PACKAGE_SCHEME = roothide
    VCAM_SCHEME_MACRO = -DVCAM_SCHEME_ROOTHIDE=1
    VCAM_EXTRA_LDFLAGS = -Wl,-rpath,@loader_path/.jbroot/Library/Frameworks -Wl,-rpath,@loader_path/.jbroot/usr/lib
endif
export THEOS_PACKAGE_SCHEME

# FAT arm64 + arm64e is required on A12+ (including iPhone SE 2 A13):
# App Store apps run arm64 slice, Apple system apps (Camera/Safari/SpringBoard) run arm64e slice.
export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = VCAM

VCAM_FILES = \
	src/Tweak.x \
	src/Core/VCAMConfig.m \
	src/Core/VCAMSessionState.m \
	src/Core/VCAMFrameProvider.m \
	src/Core/VCAMWebServer.m \
	src/Core/VCAMCloudSync.m \
	src/Core/VCAMGlobalClientSync.m \
	src/Hooks/VCAMVideoHooks.x \
	src/Hooks/VCAMPhotoHooks.x \
	src/UI/VCAMFloatingUI.m

VCAM_CFLAGS = \
	-fobjc-arc \
	-Isrc \
	-Isrc/Core \
	-Isrc/Hooks \
	-Isrc/UI \
	-Wall \
	-Wextra \
	-Wno-unused-parameter \
	-Wno-deprecated-declarations \
	-Wno-unguarded-availability-new \
	$(VCAM_SCHEME_MACRO)

VCAM_FRAMEWORKS = \
	Foundation \
	UIKit \
	AVFoundation \
	CoreMedia \
	CoreVideo \
	CoreImage \
	CoreGraphics \
	ImageIO \
	QuartzCore \
	Metal \
	PhotosUI \
	UniformTypeIdentifiers \
	AudioToolbox

VCAM_LDFLAGS = $(VCAM_EXTRA_LDFLAGS)

ifeq ($(FINALPACKAGE),1)
    VCAM_CFLAGS += -O3 -DNDEBUG
else
    VCAM_CFLAGS += -O2
endif

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += app
include $(THEOS_MAKE_PATH)/aggregate.mk

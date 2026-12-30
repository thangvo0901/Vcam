# VCAM - Modern Virtual Camera Tweak for RootHide & Rootless (Dopamine iOS 15 - 26)
# Usage:
#   make package                  -> Build for RootHide (default)
#   make SCHEME=rootless package  -> Build for standard Rootless (Dopamine / Palera1n)
#   make FINALPACKAGE=1 package   -> Release build (stripped, optimized)

SCHEME ?= roothide

ifeq ($(SCHEME),rootless)
    THEOS_PACKAGE_SCHEME = rootless
    VCAM_SCHEME_MACRO = -DVCAM_SCHEME_ROOTLESS=1
    VCAM_EXTRA_LDFLAGS = -Wl,-rpath,/var/jb/Library/Frameworks -Wl,-rpath,/var/jb/usr/lib
else
    THEOS_PACKAGE_SCHEME = roothide
    VCAM_SCHEME_MACRO = -DVCAM_SCHEME_ROOTHIDE=1
    VCAM_EXTRA_LDFLAGS = -Wl,-rpath,@loader_path/.jbroot/Library/Frameworks -Wl,-rpath,@loader_path/.jbroot/usr/lib
endif

export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

INSTALL_TARGET_PROCESSES =

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = VCAM

VCAM_FILES = \
	src/Tweak.x \
	src/Core/VCAMConfig.m \
	src/Core/VCAMSessionState.m \
	src/Core/VCAMFrameProvider.m \
	src/Core/VCAMWebServer.m \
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

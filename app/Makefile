export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = VCAM

VCAM_FILES = main.m VCAMHomeApp.m

VCAM_CFLAGS = \
	-fobjc-arc \
	-Wall \
	-Wextra \
	-Wno-unused-parameter \
	-Wno-deprecated-declarations \
	-Wno-unguarded-availability-new

VCAM_FRAMEWORKS = \
	Foundation \
	UIKit \
	PhotosUI \
	UniformTypeIdentifiers

VCAM_CODESIGN_FLAGS = -Sentitlements.plist

ifeq ($(FINALPACKAGE),1)
    VCAM_CFLAGS += -O3 -DNDEBUG
else
    VCAM_CFLAGS += -O2
endif

include $(THEOS_MAKE_PATH)/application.mk

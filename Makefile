ARCHS = arm64
TARGET = iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = HDMIFix
HDMIFix_FILES = Tweak.xm
HDMIFix_CFLAGS = -fobjc-arc
HDMIFix_FRAMEWORKS = UIKit Foundation
HDMIFix_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk

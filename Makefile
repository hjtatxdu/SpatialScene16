# SpatialScene16 — iOS 27-style Spatial Scenes parallax wallpaper for iOS 16.2 (Dopamine rootless)
# Build with Theos (https://theos.dev). Requires iOS 16.x SDK (Xcode 14.2+).

TARGET := iphone:clang:16.5:15.0
# SpringBoard on A12+ iOS 16 is arm64e; tweaks must contain an arm64e slice
# or ElleKit skips them. App keeps arm64 for normal third-party execution.
ARCHS = arm64e
SpatialScene16App_ARCHS = arm64
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SpatialScene16
SpatialScene16_FILES = Tweak.x SS16Preferences.m SS16DepthProcessor.m SS16ParallaxView.m
SpatialScene16_FRAMEWORKS = UIKit CoreMotion QuartzCore Vision CoreImage Accelerate
SpatialScene16_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
include $(THEOS_MAKE_PATH)/tweak.mk

APPLICATION_NAME = SpatialScene16App
SpatialScene16App_FILES = app/main.m app/SS16AppDelegate.m app/SS16RootViewController.m SS16Preferences.m SS16DepthProcessor.m SS16ParallaxView.m
SpatialScene16App_FRAMEWORKS = UIKit CoreMotion QuartzCore Vision CoreImage Accelerate PhotosUI Photos ImageIO
SpatialScene16App_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
SpatialScene16App_ENTITLEMENTS = Entitlements.plist
include $(THEOS_MAKE_PATH)/application.mk

# Theos does not always include Info.plist for a secondary application target
# in a combined tweak+app project; copy it explicitly into the staged .app and
# ensure the entitlements are applied (no sandbox / platform-application).
LDID_BIN := $(shell command -v ldid 2>/dev/null || echo "$(THEOS)/toolchain/linux/iphone/bin/ldid")

before-package::
	@for d in "$(THEOS_STAGING_DIR)/Applications/SpatialScene16App.app" "$(THEOS_STAGING_DIR)/var/jb/Applications/SpatialScene16App.app"; do \
		if [ -d "$$d" ]; then \
			cp -f Info.plist "$$d/Info.plist"; \
			cp -f AppIcon.png "$$d/AppIcon.png"; \
			"$(LDID_BIN)" -SEntitlements.plist "$$d/SpatialScene16App"; \
		fi; \
	done
	@for d in "$(THEOS_STAGING_DIR)/DEBIAN" "$(THEOS_STAGING_DIR)/var/jb/DEBIAN"; do \
		if [ -d "$$d" ]; then \
			cp -f prerm postinst postrm "$$d/" 2>/dev/null || true; \
			chmod 755 "$$d/prerm" "$$d/postinst" "$$d/postrm" 2>/dev/null || true; \
		fi; \
	done

after-install::
	install.exec "killall -9 SpringBoard"

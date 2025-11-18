ARCHS = arm64 arm64e
TARGET = iphone:clang:16.5:15.0
THEOS_PACKAGE_SCHEME = roothide

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SenseDark SenseDarkSettings
SenseDark_FILES = Tweak.x
SenseDark_CFLAGS = -fobjc-arc
SenseDarkSettings_FILES = SenseDarkSettings.x
SenseDarkSettings_CFLAGS = -fobjc-arc

BUNDLE_NAME = SenseDarkPrefs
SenseDarkPrefs_FILES = Prefs.m
SenseDarkPrefs_CFLAGS = -fobjc-arc
SenseDarkPrefs_INSTALL_PATH = /Library/PreferenceBundles
SenseDarkPrefs_PRIVATE_FRAMEWORKS = Preferences

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk

# theos 的 Signing 步骤在本机产出无效签名（flags=0x0/.unsigned），AMFI 拒载
# —— 打包前用 PATH 里的 ldid 强制重签全部 Mach-O（对齐 sms-keyword-filter 的做法）
before-package::
	ldid -S "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/SenseDark.dylib"
	ldid -S "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/SenseDarkSettings.dylib"
	ldid -S "$(THEOS_STAGING_DIR)/Library/PreferenceBundles/SenseDarkPrefs.bundle/SenseDarkPrefs"

after-install::
	install.exec "killall -9 SpringBoard || true"

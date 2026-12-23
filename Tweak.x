// SenseDark（SB 侧 Hook 路由薄胶水）：只保留 Hook 注册与事件转发，
// 业务逻辑下沉至 SDAmbientEngine / SDControlCenterBanner / SDALSClient / SDUpdateCheck。
// 只注入 SpringBoard（SenseDark.plist）。Preferences 侧见 SenseDarkSettings.x。

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <substrate.h>
#include <dlfcn.h>
#include <stdio.h>
#include <unistd.h>

#define SDLOG_TAG_PREFIX "sb"
#define SDLOG_SOCKET 1
#include "SDLog.h"
#import "SDAmbientEngine.h"
#import "SDControlCenterBanner.h"
#import "SDUpdateCheck.h"

#pragma mark - Appearance & LockScreen Hooks

%hook UISUserInterfaceStyleMode
- (void)setModeValue:(long long)value
{
    %orig;
    SDAmbientOnModeValueSet(value);
}
%end

static IMP o_setOverride;
static void H_setOverride(id self, SEL _cmd, SDStyleOverride ov)
{
    BOOL fromCC = NO;
    if (!SDAmbientShouldAllowSetOverride(ov, &fromCC)) return;
    ((void (*)(id, SEL, SDStyleOverride))o_setOverride)(self, _cmd, ov);
    SDAmbientDidApplySetOverride(ov, fromCC);
}



%hook CSCoverSheetViewController
- (void)setAuthenticated:(BOOL)authenticated
{
    %orig;
    if (authenticated) {
        SDAmbientOnScreenUnlocked();
    }
}
%end

#pragma mark - Control Center Appearance Hooks（按需懒加载）

static IMP o_ccSetSelected, o_ccStatusUpdate, o_ccStatusMessage;

static void H_ccSetSelected(id self, SEL _cmd, BOOL selected)
{
    double toggleAt = SDMonotonicNow();
    SDCCBeginManualToggle(selected, toggleAt);
    @try {
        ((void (*)(id, SEL, BOOL))o_ccSetSelected)(self, _cmd, selected);
    } @finally {
        SDCCEndManualToggle();
    }
    SDCCScheduleFallbackBannerIfNeeded(self, selected, toggleAt);
}

static id H_ccStatusUpdate(id self, SEL _cmd, NSString *msg, unsigned long long type)
{
    msg = SDCCSanitizeAppearanceBanner(msg);
    return ((id (*)(id, SEL, id, unsigned long long))o_ccStatusUpdate)(self, _cmd, msg, type);
}

static id H_ccStatusMessage(id self, SEL _cmd)
{
    NSString *msg = ((id (*)(id, SEL))o_ccStatusMessage)(self, _cmd);
    return SDCCSanitizeAppearanceBanner(msg);
}

static BOOL HookControlCenterAppearance(void)
{
    if (!o_ccSetSelected) {
        Class ccCls = objc_getClass("CCUIAppearanceModule");
        if (ccCls && class_getInstanceMethod(ccCls, @selector(setSelected:))) {
            MSHookMessageEx(ccCls, @selector(setSelected:), (IMP)H_ccSetSelected, &o_ccSetSelected);
        }
    }
    if (!o_ccStatusUpdate && !o_ccStatusMessage) {
        Class suCls = objc_getClass("CCUIStatusUpdate");
        Class meta = suCls ? object_getClass(suCls) : Nil;
        if (meta && class_getInstanceMethod(meta, @selector(statusUpdateWithMessage:type:))) {
            MSHookMessageEx(meta, @selector(statusUpdateWithMessage:type:), (IMP)H_ccStatusUpdate, &o_ccStatusUpdate);
        } else if (suCls && class_getInstanceMethod(suCls, @selector(message))) {
            MSHookMessageEx(suCls, @selector(message), (IMP)H_ccStatusMessage, &o_ccStatusMessage);
        }
    }
    return (o_ccSetSelected != NULL && (o_ccStatusUpdate != NULL || o_ccStatusMessage != NULL));
}

#pragma mark - 启动与退出

static void RegisterTrustCacheAsync(void)
{
    // dpkg 安装不进 trustcache，借 libjailbreak 导出 API 自注册；
    // 通过自身 dylib 路径反推 jbroot 前缀，不硬编码 /var/jb，兼容 roothide 与 rootless。
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        void *h = dlopen("/basebin/libjailbreak.dylib", RTLD_NOW);
        if (!h) return;
        int (*add_file)(const char *) = dlsym(h, "jb_trustcache_add_file");
        if (add_file) {
            char prefix[256] = "";
            Dl_info info;
            if (dladdr((const void *)&RegisterTrustCacheAsync, &info) && info.dli_fname) {
                const char *suffix = "/usr/lib/TweakInject/SenseDark.dylib";
                const char *hit = strstr(info.dli_fname, suffix);
                if (hit && hit > info.dli_fname) {
                    size_t plen = (size_t)(hit - info.dli_fname);
                    if (plen < sizeof(prefix)) {
                        memcpy(prefix, info.dli_fname, plen);
                        prefix[plen] = '\0';
                    }
                }
            }
            static const char *rel[] = {
                "/usr/lib/TweakInject/SenseDark.dylib",
                "/usr/lib/TweakInject/SenseDarkSettings.dylib",
                "/Library/PreferenceBundles/SenseDarkPrefs.bundle/SenseDarkPrefs",
            };
            char path[512];
            for (size_t i = 0; i < sizeof(rel) / sizeof(rel[0]); i++) {
                snprintf(path, sizeof(path), "%s%s", prefix, rel[i]);
                if (access(path, F_OK) == 0) {
                    add_file(path);
                }
            }
        }
        dlclose(h);
    });
}

%ctor
{
#if SD_DIAG
    PingFmt("sd-loaded?ver=" SD_VERSION);
#endif

    Class styleCls = objc_getClass("UISUserInterfaceStyleMode");
    if (styleCls && SDAmbientSupportsStyleOverride(styleCls)) {
        MSHookMessageEx(styleCls, @selector(setOverride:), (IMP)H_setOverride, &o_setOverride);
    }



    if (!HookControlCenterAppearance()) {
        __block id ccObs = nil;
        ccObs = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSBundleDidLoadNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            NSBundle *b = [note.object isKindOfClass:[NSBundle class]] ? (NSBundle *)note.object : nil;
            NSString *bp = b.bundlePath;
            if (bp && [bp rangeOfString:@"ControlCenter"].location == NSNotFound &&
                [bp rangeOfString:@"Appearance"].location == NSNotFound) {
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (HookControlCenterAppearance() && ccObs) {
                    [[NSNotificationCenter defaultCenter] removeObserver:ccObs];
                    ccObs = nil;
                }
            });
        }];
    }

    [[NSNotificationCenter defaultCenter] addObserverForName:NSCurrentLocaleDidChangeNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(__unused NSNotification *note) {
        dispatch_async(dispatch_get_main_queue(), ^{ SDCCInvalidateStringsCache(); });
    }];

    %init(UISUserInterfaceStyleMode = NSClassFromString(@"UISUserInterfaceStyleMode"),
          CSCoverSheetViewController = NSClassFromString(@"CSCoverSheetViewController"));

    RegisterTrustCacheAsync();
    SDAmbientEngineBoot();
    SDUpdateCheckStart();
}

%dtor { SDAmbientEngineShutdown(); }

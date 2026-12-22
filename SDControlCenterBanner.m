// 控制中心深色模式按钮文案净化与补发（Apple 原生 AppearanceModule / ControlCenterUIKit，
// 不依赖 CCSupport，类缺失自动降级）：
//   1. 标记手动切换状态与时间窗，保证双向切换（含 setOverride:{0,0}）100% 放行；
//   2. 拦截顶部状态横幅（同步与异步回调均覆盖），用 AppearanceModule.bundle 原生 MANUAL 文案
//      替换「深色模式：7:00前保持打开」/「日出前保持打开」等定时提示。

#import "SDControlCenterBanner.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import "SDAmbientEngine.h"

static BOOL gInCCManualToggle;
static BOOL gCCTargetDark;
static double gLastCCStyleChangeAt;
static BOOL gLastCCStyleTargetDark;
static double gLastCCBannerAt;

static NSString *gCCDarkManual, *gCCLightManual, *gCCPrefix, *gCCDarkToken, *gCCLightToken;
static BOOL gCCStringsLoaded;

BOOL SDCCIsManualToggleInProgress(void) { return gInCCManualToggle; }
BOOL SDCCCurrentTargetDark(void) { return gCCTargetDark; }

BOOL SDCCIsControlCenterVisible(void)
{
    Class ccCls = objc_getClass("SBControlCenterController");
    if (!ccCls || ![ccCls respondsToSelector:@selector(sharedInstanceIfExists)]) return NO;
    id cc = ((id (*)(Class, SEL))objc_msgSend)(ccCls, @selector(sharedInstanceIfExists));
    if (cc && [cc respondsToSelector:@selector(isVisible)]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(cc, @selector(isVisible));
    }
    return NO;
}

void SDCCBeginManualToggle(BOOL selected, double toggleAt)
{
    gInCCManualToggle = YES;
    gCCTargetDark = selected;
    gLastCCStyleChangeAt = toggleAt;
    gLastCCStyleTargetDark = selected;
}

void SDCCEndManualToggle(void)
{
    gInCCManualToggle = NO;
}

void SDCCRecordStyleChange(BOOL targetDark)
{
    gLastCCStyleChangeAt = SDMonotonicNow();
    gLastCCStyleTargetDark = targetDark;
}

void SDCCInvalidateStringsCache(void)
{
    gCCStringsLoaded = NO;
    gCCDarkManual = nil;
    gCCLightManual = nil;
    gCCPrefix = nil;
    gCCDarkToken = nil;
    gCCLightToken = nil;
}

static BOOL EnsureCCAppearanceStrings(void)
{
    if (gCCStringsLoaded) return (gCCDarkManual.length > 0 && gCCLightManual.length > 0);
    gCCStringsLoaded = YES;
    @autoreleasepool {
        Class ccCls = objc_getClass("CCUIAppearanceModule");
        NSBundle *b = ccCls ? [NSBundle bundleForClass:ccCls] : nil;
        if (!b) {
            b = [NSBundle bundleWithPath:@"/System/Library/ControlCenter/Bundles/AppearanceModule.bundle"];
        }
        if (!b) return NO;

        NSString *dm = [b localizedStringForKey:@"CONTROL_CENTER_STATUS_STYLE_MODE_DARK_MANUAL" value:nil table:nil];
        NSString *lm = [b localizedStringForKey:@"CONTROL_CENTER_STATUS_STYLE_MODE_LIGHT_MANUAL" value:nil table:nil];
        if (!dm.length || !lm.length || [dm isEqualToString:@"CONTROL_CENTER_STATUS_STYLE_MODE_DARK_MANUAL"]) {
            return NO;
        }
        gCCDarkManual = [dm copy];
        gCCLightManual = [lm copy];

        NSRange r = [dm rangeOfString:@"："];
        if (r.location == NSNotFound) r = [dm rangeOfString:@":"];
        NSUInteger prefixLen = 0;
        if (r.location != NSNotFound) {
            prefixLen = r.location + r.length;
        } else {
            // 无冒号语言降级：取深/浅手动文案的公共前缀（至少 3 字符）
            NSUInteger minLen = dm.length < lm.length ? dm.length : lm.length;
            NSUInteger common = 0;
            while (common < minLen && [dm characterAtIndex:common] == [lm characterAtIndex:common]) {
                common++;
            }
            if (common >= 3) prefixLen = common;
        }
        if (prefixLen > 0) {
            gCCPrefix = [[dm substringToIndex:prefixLen] copy];
            NSCharacterSet *ws = [NSCharacterSet whitespaceCharacterSet];
            gCCDarkToken = [[[dm substringFromIndex:prefixLen] stringByTrimmingCharactersInSet:ws] copy];
            if (lm.length >= prefixLen) {
                gCCLightToken = [[[lm substringFromIndex:prefixLen] stringByTrimmingCharactersInSet:ws] copy];
            }
        }
    }
    return YES;
}

void SDCCScheduleFallbackBannerIfNeeded(id moduleSelf, BOOL selected, double toggleAt)
{
    if (!SDAmbientIsActive()) return;

    // 原生“自动”模式下取消 override 时，系统可能不发关闭横幅；150ms 后确认未弹再补发，避免与慢速原生横幅双弹
    __weak id weakSelf = moduleSelf;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        if (!SDAmbientIsActive() || gLastCCBannerAt >= toggleAt || gLastCCStyleChangeAt > toggleAt + 1e-6) return;
        id strongSelf = weakSelf;
        if (!strongSelf || ![strongSelf respondsToSelector:@selector(contentModuleContext)]) return;
        id ctx = ((id (*)(id, SEL))objc_msgSend)(strongSelf, @selector(contentModuleContext));
        if (!ctx || ![ctx respondsToSelector:@selector(enqueueStatusUpdate:)]) return;
        if (!EnsureCCAppearanceStrings()) return;
        NSString *text = selected ? gCCDarkManual : gCCLightManual;
        Class suCls = objc_getClass("CCUIStatusUpdate");
        if (!suCls || ![suCls respondsToSelector:@selector(statusUpdateWithMessage:type:)]) return;
        id su = ((id (*)(Class, SEL, id, unsigned long long))objc_msgSend)(
            suCls, @selector(statusUpdateWithMessage:type:), text, 0ULL);
        if (su) {
            ((void (*)(id, SEL, id))objc_msgSend)(ctx, @selector(enqueueStatusUpdate:), su);
        }
    });
}

NSString *SDCCSanitizeAppearanceBanner(NSString *msg)
{
    if (!msg.length || !SDAmbientIsActive() || !EnsureCCAppearanceStrings()) return msg;

    if ([msg isEqualToString:gCCDarkManual] || [msg isEqualToString:gCCLightManual]) {
        gLastCCBannerAt = SDMonotonicNow();
        return msg;
    }

    if (!gCCPrefix.length || ![msg hasPrefix:gCCPrefix]) return msg;

    gLastCCBannerAt = SDMonotonicNow();

    BOOL wantDark;
    if (gInCCManualToggle) {
        wantDark = gCCTargetDark;
    } else {
        BOOL hasDark = (gCCDarkToken.length > 0 && [msg rangeOfString:gCCDarkToken].location != NSNotFound);
        BOOL hasLight = (gCCLightToken.length > 0 && [msg rangeOfString:gCCLightToken].location != NSNotFound);
        if (hasDark && !hasLight) {
            wantDark = YES;
        } else if (hasLight && !hasDark) {
            wantDark = NO;
        } else if (SDMonotonicNow() - gLastCCStyleChangeAt < 2.0) {
            wantDark = gLastCCStyleTargetDark;
        } else {
            wantDark = SDAmbientIsDarkNow();
        }
    }
    return wantDark ? gCCDarkManual : gCCLightManual;
}

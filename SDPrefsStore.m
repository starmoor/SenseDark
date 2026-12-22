#import "SDPrefsStore.h"
#include <math.h>

#define SDLOG_TAG_PREFIX "st"
#include "SDLog.h"
#include "SDCommon.h"
#include "SDLoc.h"

NSString *const kSDOurSpecID       = @"SENSEDARK_AMBIENT";
NSString *const kSDAmbientPrefix   = @"SD_AMB_";
NSString *const kSDRadioCheckedKey = @"radioGroupCheckedSpecifier";

NSString *const kSDSpecIDLux        = @"SD_AMB_LUX";
NSString *const kSDSpecIDStatus     = @"SD_AMB_STATUS";
NSString *const kSDSpecIDResume     = @"SD_AMB_RESUME";
NSString *const kSDSpecIDBar        = @"SD_AMB_BAR";
NSString *const kSDSpecIDUp         = @"SD_AMB_UP";
NSString *const kSDSpecIDDown       = @"SD_AMB_DOWN";
NSString *const kSDSpecIDDelay      = @"SD_AMB_DELAY";
NSString *const kSDSpecIDInterval   = @"SD_AMB_INTERVAL";
NSString *const kSDSpecIDLPPolicy   = @"SD_AMB_LP_POLICY";
NSString *const kSDSpecIDLPInterval = @"SD_AMB_LP_INTERVAL";
NSString *const kSDSpecIDPause      = @"SD_AMB_PAUSE";
NSString *const kSDSpecIDReset      = @"SD_AMB_RESET";

NSString *SDTitleAmbient(void)
{
    return SDLoc(@"根据环境光", @"Ambient Light", @"По освещенности");
}

#pragma mark - 偏好读写（com.starmoor.sensedark 域）

id SDReadPrefObj(NSString *key)
{
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, CFSTR(SD_PREFS_DOMAIN));
    return v ? CFBridgingRelease(v) : nil;
}

int SDReadPrefInt(NSString *key, int defVal)
{
    id v = SDReadPrefObj(key);
    return [v respondsToSelector:@selector(intValue)] ? [v intValue] : defVal;
}

double SDReadPrefDouble(NSString *key, double defVal)
{
    id v = SDReadPrefObj(key);
    if (![v respondsToSelector:@selector(doubleValue)]) return defVal;
    double d = [v doubleValue];
    return (d == d) ? d : defVal;
}

int SDReadScheduleMode(void)
{
    return SDReadPrefInt(@SDKEY_SCHEDMODE, 0);
}

int SDReadLowPowerPolicy(void)
{
    int p = SDReadPrefInt(@SDKEY_LP_POLICY, SDDEF_LP_POLICY);
    return (p < SDLP_KEEP || p > SDLP_PAUSE) ? SDDEF_LP_POLICY : p;
}

void SDWritePrefNumber(NSString *key, NSNumber *value)
{
    CFPreferencesSetValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value,
                          CFSTR(SD_PREFS_DOMAIN),
                          kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    CFPreferencesAppSynchronize(CFSTR(SD_PREFS_DOMAIN));
}

void SDWritePrefNumbers(NSDictionary<NSString *, NSNumber *> *kv)
{
    if (!kv.count) return;
    CFStringRef domain = CFSTR(SD_PREFS_DOMAIN);
    for (NSString *k in kv) {
        CFPreferencesSetValue((__bridge CFStringRef)k, (__bridge CFPropertyListRef)kv[k],
                              domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    }
    CFPreferencesAppSynchronize(domain);
}

void SDPostPrefsChanged(void)
{
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR(SD_NOTE_PREFS_CHANGED),
                                         NULL, NULL, TRUE);
}

void SDWriteScheduleMode(int mode)
{
    SDWritePrefNumber(@SDKEY_SCHEDMODE, @(mode));
    SDPostPrefsChanged();
    PingFmt("st-mode-set?m=%d", mode);
}

// “自动”开关镜像：关=连坐停用环境光（enabled=0、mode 归零）；开=只广播让 SB 侧按 mode 定
void SDHandleAutoAppearanceSet(BOOL on, int prevMode)
{
    if (!on) {
        SDWritePrefNumbers(@{
            @SDKEY_AUTOON: @0,
            @SDKEY_ENABLED: @0,
            @SDKEY_SCHEDMODE: @0,
        });
        SDPostPrefsChanged();
    } else {
        SDWritePrefNumber(@SDKEY_AUTOON, @1);
        SDPostPrefsChanged();
    }
    PingFmt("st-auto-set?on=%d&prev=%d", on, prevMode);
}

// 系统侧改变自动状态时，静默镜像进域供 SB 侧 AmbientActive 判定（异步写避免主线程 XPC）
void SDMirrorAutoAppearanceGet(BOOL on)
{
    static int last = -1;
    if (last != (int)on) {
        last = (int)on;
        NSNumber *val = @(on ? 1 : 0);
        dispatch_async(dispatch_get_global_queue(0, 0), ^{
            SDWritePrefNumber(@SDKEY_AUTOON, val);
        });
    }
}

BOOL SDIsRadioItemID(NSString *ident)
{
    return [ident isEqualToString:@"FROM_SUNSET_TO_SUNRISE"] ||
           [ident isEqualToString:@"SCHEDULE"] ||
           [ident isEqualToString:kSDOurSpecID];
}

BOOL SDIsAmbientConfigID(NSString *ident)
{
    return [ident hasPrefix:kSDAmbientPrefix];
}

#pragma mark - 数值与格式化辅助

double SDRoundOneDecimal(double v)
{
    return round(v * 10.0) / 10.0;
}

double SDClampDouble(double v, double lo, double hi)
{
    if (!(v == v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

NSString *SDFormatNumberStr(double val, BOOL allowDecimal)
{
    if (!allowDecimal) {
        return [NSString stringWithFormat:@"%d", (int)lround(val)];
    }
    double r = SDRoundOneDecimal(val);
    if (fabs(r - round(r)) < 1e-6) {
        return [NSString stringWithFormat:@"%d", (int)lround(r)];
    }
    return [NSString stringWithFormat:@"%.1f", r];
}

NSString *SDFormatSliderValue(double val, NSString *unit, BOOL allowDecimal)
{
    NSString *num = SDFormatNumberStr(val, allowDecimal);
    if ([unit isEqualToString:@"lux"]) {
        return [NSString stringWithFormat:@"%@ %@", num, SDLoc(@"lux", @"lux", @"лк")];
    }
    if ([unit isEqualToString:@"sec"]) {
        return [NSString stringWithFormat:@"%@ %@", num, SDLoc(@"秒", @"s", @"с")];
    }
    return num;
}

NSString *SDLowPowerPolicyTitle(int policy)
{
    if (policy == SDLP_KEEP)  return SDLoc(@"保持不变", @"Keep Normal", @"Без изменений");
    if (policy == SDLP_PAUSE) return SDLoc(@"暂停切换", @"Pause", @"Пауза");
    return SDLoc(@"降频采样", @"Slow Down", @"Реже");
}

BOOL SDIsLowPowerPausedNow(void)
{
    return [NSProcessInfo processInfo].isLowPowerModeEnabled && SDReadLowPowerPolicy() == SDLP_PAUSE;
}

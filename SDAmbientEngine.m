// SenseDark SpringBoard 核心状态机：
//   - 偏好加载与热重载（启动直读 plist 兜底 + 后台异步拉 cfprefsd 真值覆盖）
//   - 滞回 + 防抖 + 低电量策略 + 手动暂停 + 灭屏省电
//   - UISUserInterfaceStyleMode 切换（原生自动模式下走 setOverride: 保活开关）
//   - 按需诊断快照（收到 SD_NOTE_DIAG_DUMP 时异步写 SD_DEBUG_DOMAIN/~snapshot）

#import "SDAmbientEngine.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <mach/mach.h>
#include <math.h>
#include <notify.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define SDLOG_TAG_PREFIX "sb"
#define SDLOG_SOCKET 1
#include "SDLog.h"
#include "SDCommon.h"
#import "SDALSClient.h"
#import "SDControlCenterBanner.h"

#pragma mark - 运行态

static BOOL gEnabled = SDDEF_ENABLED;
static double gUpLux = SDDEF_UP;
static double gDownLux = SDDEF_DOWN;
static int gInterval = SDDEF_INTERVAL;
static int gSwitchDelay = SDDEF_DELAY;
static BOOL gPauseOnManual = SDDEF_PAUSE;
static int gScheduleMode = 0;   // 0=未启用 1=日落 2=自定义 3=环境光接管
static int gAutomaticOn = 0;    // 系统“自动”开关镜像（Settings 侧写入）
static int gLowPowerPolicy = SDDEF_LP_POLICY;
static int gLowPowerInterval = SDDEF_LP_INTERVAL;

static BOOL gPausedByManual;
static BOOL gScreenOff;
static BOOL gLowPowerMode;
static int gSwitchingDepth;
static int gRunningInterval;
static int gALSRetryCount;
static double gLastALSEventAt;

static long long gLastLux = -1;
static long long gPendingMode; // 0=无 1=浅 2=深
static double gPendingSince;
static NSString *gLastAction = @"boot";
static time_t gLastActionAt;
static double gBootMono;

// 轻量内存计数（零 I/O，仅按需快照时导出）
static uint64_t gMetricALSCallbacks;
static uint64_t gMetricALSThrottled;
static uint64_t gMetricALSWhileScreenOff;
static uint64_t gMetricSwitchToDark;
static uint64_t gMetricSwitchToLight;
static uint64_t gMetricSensorStarts;
static uint64_t gMetricSensorStops;

#if SD_DIAG
static long long gLastPingLux = -1;
static int gLuxEventCount;
#endif

static void ALSEventCallback(void *target, void *refcon, void *queue, void *event);

double SDMonotonicNow(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static inline int ClampInt(int v, int lo, int hi)
{
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline double ClampDouble(double v, double lo, double hi)
{
    if (!(v == v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static void RecordAction(NSString *action)
{
    gLastAction = [action copy];
    gLastActionAt = time(NULL);
}

static inline BOOL LowPowerPaused(void)
{
    return gLowPowerMode && gLowPowerPolicy == SDLP_PAUSE;
}

static inline int EffectiveIntervalSec(void)
{
    if (gLowPowerMode && gLowPowerPolicy == SDLP_SLOW) {
        return gLowPowerInterval > gInterval ? gLowPowerInterval : gInterval;
    }
    return gInterval;
}

static BOOL SDIsUILockedNow(void)
{
    Class lsmCls = objc_getClass("SBLockScreenManager");
    if (lsmCls && [lsmCls respondsToSelector:@selector(sharedInstanceIfExists)]) {
        id lsm = ((id (*)(Class, SEL))objc_msgSend)(lsmCls, @selector(sharedInstanceIfExists));
        if (lsm && [lsm respondsToSelector:@selector(isUILocked)]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(lsm, @selector(isUILocked));
        }
    }
    return NO;
}

BOOL SDAmbientIsActive(void)
{
    // 仅在用户主动选中「根据环境光」(scheduleMode == 3) 且启用时接管，避免全新安装即自动干预
    return (gEnabled && gScheduleMode == 3);
}

BOOL SDAmbientIsDarkNow(void)
{
    UITraitCollection *tc = [UIScreen mainScreen].traitCollection ?: [UITraitCollection currentTraitCollection];
    return tc.userInterfaceStyle == UIUserInterfaceStyleDark;
}

#pragma mark - 传感器收敛与跨进程状态发布

static void ReconcileSensor(void);

static void SensorStop(void)
{
    if (SDALSIsRunning()) gMetricSensorStops++;
    SDALSStop();
    gRunningInterval = 0;
    gLastALSEventAt = 0;
    gALSRetryCount = 0;
}

static void ScheduleALSRetryIfNeeded(void)
{
    static const int kRetryDelaysSec[] = { 2, 5, 10 };
    static const int kMaxRetries = (int)(sizeof(kRetryDelaysSec) / sizeof(kRetryDelaysSec[0]));
    if (gALSRetryCount >= kMaxRetries) return;
    int delaySec = kRetryDelaysSec[gALSRetryCount++];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delaySec * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        if (!SDALSIsRunning() && SDAmbientIsActive() && !gScreenOff && !LowPowerPaused()) {
            ReconcileSensor();
        }
    });
}

static void SensorStart(void)
{
    int iv = EffectiveIntervalSec();
    if (SDALSStart((uint32_t)iv * 1000000u, ALSEventCallback)) {
        gMetricSensorStarts++;
        gRunningInterval = iv;
        gALSRetryCount = 0;
        gLastALSEventAt = 0;
    } else {
        ScheduleALSRetryIfNeeded();
    }
}

static void SensorRestart(void)
{
    SensorStop();
    SensorStart();
}

static void PublishRuntimeState(void)
{
    static int tok = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        notify_register_check(SD_NOTE_STATE, &tok);
    });
    if (tok < 0) return;
    uint64_t bits = 0;
    if (gPausedByManual) bits |= SDSTATE_PAUSED_MANUAL;
    if (LowPowerPaused()) bits |= SDSTATE_PAUSED_LP;
    else if (gLowPowerMode && gLowPowerPolicy == SDLP_SLOW) bits |= SDSTATE_SLOW_LP;
    notify_set_state(tok, bits);
}

static void PublishLiveLux(long long lux)
{
    static int tok = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        notify_register_check(SD_NOTE_LUX, &tok);
    });
    if (tok >= 0) {
        uint64_t val = (lux >= 0) ? (uint64_t)(lux + 1) : 1;
        notify_set_state(tok, val);
    }
}

static void ReconcileSensor(void)
{
    PublishRuntimeState();
    if (!SDAmbientIsActive()) {
        gRunningInterval = 0;
        SDALSDestroy();
        return;
    }
    if (gScreenOff || LowPowerPaused()) {
        gPendingMode = 0;
        if (SDALSIsRunning()) SensorStop();
        return;
    }
    int wantInterval = EffectiveIntervalSec();
    if (!SDALSIsRunning()) {
        SensorStart();
    } else if (gRunningInterval != wantInterval) {
        SensorRestart();
    }
}

#pragma mark - 偏好加载与热重载

static void ApplyPrefsDict(NSDictionary *p)
{
    gEnabled = [p[@SDKEY_ENABLED] ?: @SDDEF_ENABLED boolValue];
    gUpLux = ClampDouble([p[@SDKEY_UP] ?: @SDDEF_UP doubleValue], SDMIN_UP, SDMAX_UP);
    gDownLux = ClampDouble([p[@SDKEY_DOWN] ?: @SDDEF_DOWN doubleValue], SDMIN_DOWN, SDMAX_DOWN);
    gInterval = ClampInt([p[@SDKEY_INTERVAL] ?: @SDDEF_INTERVAL intValue], SDMIN_INTERVAL, SDMAX_INTERVAL);
    gSwitchDelay = ClampInt([p[@SDKEY_DELAY] ?: @SDDEF_DELAY intValue], SDMIN_DELAY, SDMAX_DELAY);
    gPauseOnManual = [p[@SDKEY_PAUSE] ?: @SDDEF_PAUSE boolValue];
    gScheduleMode = [p[@SDKEY_SCHEDMODE] ?: @0 intValue];
    gAutomaticOn = [p[@SDKEY_AUTOON] ?: @0 intValue];
    gLowPowerPolicy = ClampInt([p[@SDKEY_LP_POLICY] ?: @SDDEF_LP_POLICY intValue], SDLP_KEEP, SDLP_PAUSE);
    gLowPowerInterval = ClampInt([p[@SDKEY_LP_INTERVAL] ?: @SDDEF_LP_INTERVAL intValue], SDMIN_LP_INTERVAL, SDMAX_LP_INTERVAL);

    if (gDownLux >= gUpLux - SDMIN_LUX_GAP + 1e-6) {
        gDownLux = gUpLux - SDMIN_LUX_GAP;
        if (gDownLux < SDMIN_DOWN) gDownLux = SDMIN_DOWN;
    }
    gPendingMode = 0;
}

static void LoadPrefsEarly(void)
{
    @autoreleasepool {
        NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:@SD_PREFS_PATH] ?: @{};
        ApplyPrefsDict(p);
    }
}

static NSDictionary *CopyLivePrefsDict(void)
{
    CFStringRef domain = CFSTR(SD_PREFS_DOMAIN);
    CFPreferencesAppSynchronize(domain);
    CFDictionaryRef cfDict = CFPreferencesCopyMultiple(NULL, domain,
                                                       kCFPreferencesCurrentUser,
                                                       kCFPreferencesAnyHost);
    if (cfDict) {
        NSDictionary *d = CFBridgingRelease(cfDict);
        if (d.count > 0) return d;
    }
    return [NSDictionary dictionaryWithContentsOfFile:@SD_PREFS_PATH] ?: @{};
}

static void ReloadPrefsLiveAsync(BOOL isStartup)
{
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        @autoreleasepool {
            NSDictionary *live = CopyLivePrefsDict();
            dispatch_async(dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    int oldMode = gScheduleMode;
                    ApplyPrefsDict(live);
                    if (!isStartup && gScheduleMode == 3 && oldMode != 3) {
                        gPausedByManual = NO;
                    }
                    ReconcileSensor();
                    RecordAction(isStartup ? @"prefs-boot" : @"prefs-reloaded");
                    PingFmt(isStartup
                            ? "sd-prefs-boot?en=%d&m=%d&au=%d&up=%.1f&dn=%.1f&dl=%d&iv=%d&lp=%d&lpi=%d"
                            : "sd-prefs-reloaded?en=%d&m=%d&au=%d&up=%.1f&dn=%.1f&dl=%d&iv=%d&lp=%d&lpi=%d",
                            gEnabled, gScheduleMode, gAutomaticOn, gUpLux, gDownLux, gSwitchDelay, gInterval,
                            gLowPowerPolicy, gLowPowerInterval);
                }
            });
        }
    });
}

#pragma mark - 外观切换与滞回评估

BOOL SDAmbientSupportsStyleOverride(Class styleClass)
{
    static int cached = -1;
    if (cached != -1) return cached == 1;
    if (!styleClass) return NO;
    Method m = class_getInstanceMethod(styleClass, @selector(setOverride:));
    if (!m) { cached = 0; return NO; }
    char argBuf[64] = {0};
    method_getArgumentType(m, 2, argBuf, sizeof(argBuf));
    const char *eq = strchr(argBuf, '=');
    BOOL ok = (argBuf[0] == '{' && eq && strncmp(eq + 1, "qq}", 3) == 0);
    PingFmt("sd-ov-enc?ok=%d&t=%s", ok, argBuf);
    cached = ok ? 1 : 0;
    return ok;
}

static BOOL SetStyle(long long mode)
{
    @autoreleasepool {
        Class c = objc_getClass("UISUserInterfaceStyleMode");
        if (!c) { PingFmt("sd-nostyleclass"); return NO; }
        id m = [[c alloc] init];
        if (!m) return NO;

        long long curMode = 0;
        if ([m respondsToSelector:@selector(modeValue)]) {
            curMode = ((long long (*)(id, SEL))objc_msgSend)(m, @selector(modeValue));
        }

        if (curMode >= 100 && SDAmbientSupportsStyleOverride(c)) {
            SDStyleOverride ov = { .style = mode, .timing = 1 };
            gSwitchingDepth++;
            @try {
                ((void (*)(id, SEL, SDStyleOverride))objc_msgSend)(m, @selector(setOverride:), ov);
            } @finally {
                gSwitchingDepth--;
            }
            if (mode == 1) gMetricSwitchToLight++;
            else if (mode == 2) gMetricSwitchToDark++;
            RecordAction([NSString stringWithFormat:@"switch-ov:%s(lux=%lld)", mode == 1 ? "light" : "dark", gLastLux]);
            PingFmt("sd-set-ov?s=%lld&cm=%lld", mode, curMode);
            return YES;
        }

        if (![c instancesRespondToSelector:@selector(setModeValue:)]) {
            PingFmt("sd-nomodevalue"); return NO;
        }
        gSwitchingDepth++;
        @try {
            ((void (*)(id, SEL, long long))objc_msgSend)(m, @selector(setModeValue:), mode);
        } @finally {
            gSwitchingDepth--;
        }
        if (mode == 1) gMetricSwitchToLight++;
        else if (mode == 2) gMetricSwitchToDark++;
        RecordAction([NSString stringWithFormat:@"switch-mv:%s(lux=%lld)", mode == 1 ? "light" : "dark", gLastLux]);
        PingFmt("sd-set-mv?s=%lld&cm=%lld", mode, curMode);
        return YES;
    }
}

static void Evaluate(long long lux)
{
    double dlux = (double)lux;
    if (dlux > gDownLux && dlux < gUpLux) {
        gPendingMode = 0;
        return;
    }

    BOOL dark = SDAmbientIsDarkNow();
    long long want = 0;
    if (dlux >= gUpLux && dark) want = 1;
    else if (dlux <= gDownLux && !dark) want = 2;

    if (want == 0) { gPendingMode = 0; return; }

    double now = SDMonotonicNow();
    double maxStale = (double)EffectiveIntervalSec() * 2.0 + (double)gSwitchDelay;
    if (gPendingMode != want || (gSwitchDelay > 0 && now - gPendingSince > maxStale)) {
        gPendingMode = want;
        gPendingSince = now;
        if (gSwitchDelay > 0) return;
    }

    if (gSwitchDelay <= 0 || now - gPendingSince >= gSwitchDelay) {
        PingFmt(want == 1 ? "sd-tolight?lux=%lld" : "sd-todark?lux=%lld", lux);
        gPendingMode = 0;
        SetStyle(want);
    }
}

static void ALSEventCallback(void *target, void *refcon, void *queue, void *event) // NOLINT
{
    long long lux;
    if (!SDALSEventLux(event, &lux)) return;
    gMetricALSCallbacks++;
    if (gScreenOff) gMetricALSWhileScreenOff++;
    // 软件节流兜底：防止部分驱动忽略 ReportInterval 以高频事件轰炸 SpringBoard 主线程
    double now = SDMonotonicNow();
    if (gLastALSEventAt > 0 && now - gLastALSEventAt < 0.25) {
        gMetricALSThrottled++;
        return;
    }
    gLastALSEventAt = now;

    gLastLux = lux;
    PublishLiveLux(lux);

#if SD_DIAG
    gLuxEventCount++;
    if (llabs(lux - gLastPingLux) >= 10 || gLuxEventCount % 30 == 1 ||
        lux <= gDownLux + 3 || lux >= gUpLux - 3) {
        gLastPingLux = lux;
        PingFmt("~lux=%lld", lux);
    }
#endif

    if (!SDAmbientIsActive() || gPausedByManual || gScreenOff || LowPowerPaused()) return;
    Evaluate(lux);
}

#pragma mark - Hook 回调入口

void SDAmbientOnModeValueSet(long long value)
{
    if (gSwitchingDepth > 0) return;
    if ((value == 1 || value == 2) && gPauseOnManual && gEnabled && !gPausedByManual && SDAmbientIsActive()) {
        gPausedByManual = YES;
        PublishRuntimeState();
        RecordAction([NSString stringWithFormat:@"manual-pause-mv:%lld", value]);
        PingFmt("sd-manual-pause?set=%lld", value);
    }
}

BOOL SDAmbientShouldAllowSetOverride(SDStyleOverride ov, BOOL *outFromCC)
{
    if (gSwitchingDepth > 0) {
        if (outFromCC) *outFromCC = NO;
        return YES;
    }
    BOOL fromCC = SDCCIsManualToggleInProgress() || SDCCIsControlCenterVisible();
    if (outFromCC) *outFromCC = fromCC;
    if (gScheduleMode == 3 && gEnabled && ov.style == 0 && !fromCC) {
        RecordAction([NSString stringWithFormat:@"supp-clear-ov:%lld", ov.timing]);
        PingFmt("sd-supp-clear-ov?t=%lld", ov.timing);
        return NO;
    }
    return YES;
}

void SDAmbientDidApplySetOverride(SDStyleOverride ov, BOOL fromCC)
{
    if (gSwitchingDepth > 0) return;
    if (fromCC) {
        BOOL targetDark;
        if (SDCCIsManualToggleInProgress()) {
            targetDark = SDCCCurrentTargetDark();
        } else if (ov.style == 2) {
            targetDark = YES;
        } else if (ov.style == 1) {
            targetDark = NO;
        } else {
            targetDark = !SDAmbientIsDarkNow();
        }
        SDCCRecordStyleChange(targetDark);
    }
    if ((ov.style == 1 || ov.style == 2 || (ov.style == 0 && fromCC)) &&
        gPauseOnManual && gEnabled && !gPausedByManual && SDAmbientIsActive()) {
        gPausedByManual = YES;
        PublishRuntimeState();
        RecordAction([NSString stringWithFormat:@"manual-pause-ov:%lld(cc=%d)", ov.style, fromCC]);
        PingFmt("sd-manual-pause-ov?s=%lld&t=%lld&cc=%d", ov.style, ov.timing, fromCC);
    }
}

void SDAmbientOnScreenUnlocked(void)
{
    if (gPausedByManual || gScreenOff) {
        gPausedByManual = NO;
        gScreenOff = NO;
        ReconcileSensor();
        RecordAction(@"unlock-resume");
        PingFmt("sd-resume");
    }
}

#pragma mark - 按需诊断快照（零常驻开销）

static unsigned long long SDFileSizeAtPath(const char *path)
{
    struct stat st;
    return (path && stat(path, &st) == 0) ? (unsigned long long)st.st_size : 0ULL;
}

static NSDictionary *SDCollectResourceMetrics(void)
{
    unsigned long long rssBytes = 0;
    mach_task_basic_info_data_t ti;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&ti, &count) == KERN_SUCCESS) {
        rssBytes = (unsigned long long)ti.resident_size;
    }
    long long cpuUserMs = 0, cpuSysMs = 0;
    struct rusage ru;
    if (getrusage(RUSAGE_SELF, &ru) == 0) {
        cpuUserMs = (long long)ru.ru_utime.tv_sec * 1000LL + (long long)(ru.ru_utime.tv_usec / 1000);
        cpuSysMs = (long long)ru.ru_stime.tv_sec * 1000LL + (long long)(ru.ru_stime.tv_usec / 1000);
    }
    long long uptimeSec = gBootMono > 0 ? (long long)fmax(0.0, SDMonotonicNow() - gBootMono) : 0;
    unsigned long long prefsBytes = SDFileSizeAtPath(SD_PREFS_PATH);
    unsigned long long debugBytes = SDFileSizeAtPath("/var/mobile/Library/Preferences/" SD_DEBUG_DOMAIN ".plist");
    return @{
        @"uptimeSec":  @(uptimeSec),
        @"rssBytes":   @(rssBytes),
        @"cpuUserMs":  @(cpuUserMs),
        @"cpuSysMs":   @(cpuSysMs),
        @"prefsBytes": @(prefsBytes),
        @"debugBytes": @(debugBytes),
    };
}

void SDAmbientDumpSnapshotAsync(void)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            double uptimeSec = gBootMono > 0 ? fmax(0.0, SDMonotonicNow() - gBootMono) : 0.0;
            double avgCbPerMin = uptimeSec > 0.0 ? round(((double)gMetricALSCallbacks / uptimeSec) * 6000.0) / 100.0 : 0.0;
            NSDictionary *metrics = @{
                @"alsCallbacks":      @(gMetricALSCallbacks),
                @"alsThrottled":      @(gMetricALSThrottled),
                @"alsWhileScreenOff": @(gMetricALSWhileScreenOff),
                @"avgCallbacksPerMin":@(avgCbPerMin),
                @"switchToDark":      @(gMetricSwitchToDark),
                @"switchToLight":     @(gMetricSwitchToLight),
                @"sensorStarts":      @(gMetricSensorStarts),
                @"sensorStops":       @(gMetricSensorStops),
            };
            NSDictionary *snap = @{
                @"version":          @SD_VERSION,
                @"pid":              @(getpid()),
                @"ts":               @((long long)time(NULL)),
                @"ambientActive":    @(SDAmbientIsActive()),
                @"enabled":          @(gEnabled),
                @"scheduleMode":     @(gScheduleMode),
                @"automaticOn":      @(gAutomaticOn),
                @"upLux":            @(gUpLux),
                @"downLux":          @(gDownLux),
                @"interval":         @(gInterval),
                @"switchDelay":      @(gSwitchDelay),
                @"pauseOnManual":    @(gPauseOnManual),
                @"lowPowerPolicy":   @(gLowPowerPolicy),
                @"lowPowerInterval": @(gLowPowerInterval),
                @"lowPowerMode":     @(gLowPowerMode),
                @"pausedByManual":   @(gPausedByManual),
                @"screenOff":        @(gScreenOff),
                @"alsRunning":       @(SDALSIsRunning()),
                @"runningInterval":  @(gRunningInterval),
                @"effectiveInterval":@(EffectiveIntervalSec()),
                @"lastLux":          @(gLastLux),
                @"isDarkNow":        @(SDAmbientIsDarkNow()),
                @"pendingMode":      @(gPendingMode),
                @"lastAction":       gLastAction ?: @"",
                @"lastActionAt":     @((long long)gLastActionAt),
                @"metrics":          metrics,
                @"resources":        SDCollectResourceMetrics(),
            };
            dispatch_async(dispatch_get_global_queue(0, 0), ^{
                CFPreferencesSetValue(CFSTR(SD_DEBUG_SNAPSHOT_KEY),
                                      (__bridge CFPropertyListRef)snap,
                                      CFSTR(SD_DEBUG_DOMAIN),
                                      kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
                CFPreferencesAppSynchronize(CFSTR(SD_DEBUG_DOMAIN));
            });
        }
    });
}

#pragma mark - 通知与生命周期

static void PrefsChangedNote(CFNotificationCenterRef c, void *o, CFStringRef n,
                             const void *obj, CFDictionaryRef ui)
{
    ReloadPrefsLiveAsync(NO);
}

static void ResumeNote(CFNotificationCenterRef c, void *o, CFStringRef n,
                       const void *obj, CFDictionaryRef ui)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gPausedByManual) return;
        gPausedByManual = NO;
        gPendingMode = 0;
        PublishRuntimeState();
        if (SDAmbientIsActive() && !gScreenOff && !LowPowerPaused()) {
            SensorRestart();
        }
        RecordAction(@"manual-resume-ui");
        PingFmt("sd-manual-resume-ui");
    });
}

static void DisplayNote(CFNotificationCenterRef c, void *o, CFStringRef n,
                        const void *obj, CFDictionaryRef ui)
{
    static int dispTok = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        notify_register_check("com.apple.iokit.hid.displayStatus", &dispTok);
    });
    uint64_t state = 0;
    BOOL isDisplayOn = (dispTok >= 0 && notify_get_state(dispTok, &state) == NOTIFY_STATUS_OK && state != 0);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (isDisplayOn) {
            // 无密码或宽限期亮屏时 setAuthenticated: 可能不触发，未锁屏则主动恢复采样
            if (!gScreenOff) return;
            if (!SDIsUILockedNow()) {
                gScreenOff = NO;
                gPausedByManual = NO;
                ReconcileSensor();
                RecordAction(@"wake-unlocked-resume");
                PingFmt("sd-wake-resume");
            }
            return;
        }
        if (gScreenOff) return;
        gScreenOff = YES;
        gPendingMode = 0;
        SensorStop();
        RecordAction(@"screen-off-stop");
        PingFmt("sd-display-note-stop");
    });
}

static void DiagDumpNote(CFNotificationCenterRef c, void *o, CFStringRef n,
                         const void *obj, CFDictionaryRef ui)
{
    SDAmbientDumpSnapshotAsync();
}

void SDAmbientEngineBoot(void)
{
    gBootMono = SDMonotonicNow();
    LoadPrefsEarly();
    gLowPowerMode = [NSProcessInfo processInfo].isLowPowerModeEnabled;
    gLastActionAt = time(NULL);

    // 锁屏状态下 respring 时探测初始灭屏态，避免黑屏后台拉起 ALS
    int initDispTok = -1;
    if (notify_register_check("com.apple.iokit.hid.displayStatus", &initDispTok) == NOTIFY_STATUS_OK && initDispTok >= 0) {
        uint64_t ds = 1;
        if (notify_get_state(initDispTok, &ds) == NOTIFY_STATUS_OK && ds == 0 && SDIsUILockedNow()) {
            gScreenOff = YES;
        }
        notify_cancel(initDispTok);
    }

    CFNotificationCenterRef dc = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(dc, NULL, PrefsChangedNote,
                                     (CFStringRef)@SD_NOTE_PREFS_CHANGED, NULL,
                                     CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(dc, NULL, ResumeNote,
                                     (CFStringRef)@SD_NOTE_RESUME, NULL,
                                     CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(dc, NULL, DisplayNote,
                                     CFSTR("com.apple.iokit.hid.displayStatus"), NULL,
                                     CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(dc, NULL, DiagDumpNote,
                                     (CFStringRef)@SD_NOTE_DIAG_DUMP, NULL,
                                     CFNotificationSuspensionBehaviorDeliverImmediately);

    [[NSNotificationCenter defaultCenter] addObserverForName:NSProcessInfoPowerStateDidChangeNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(__unused NSNotification *note) {
        BOOL lpm = [NSProcessInfo processInfo].isLowPowerModeEnabled;
        dispatch_async(dispatch_get_main_queue(), ^{
            gLowPowerMode = lpm;
            ReconcileSensor();
            RecordAction([NSString stringWithFormat:@"lpm:%d", lpm]);
            PingFmt("sd-lpm?on=%d&pol=%d&iv=%d", gLowPowerMode, gLowPowerPolicy, EffectiveIntervalSec());
        });
    }];

    ReconcileSensor();
    ReloadPrefsLiveAsync(YES);
}

void SDAmbientEngineShutdown(void)
{
    SDALSDestroy();
}

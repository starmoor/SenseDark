#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#include <notify.h>

// SenseDark：环境光 → 系统深浅色自动切换（DarkModeBuddy 的 iOS 版）
// 机制参考 skittyblock/LightsOut(GPLv3)，实现全部重写：
//   - ALS 订阅：见 SDALSClient.h（IOHIDEventSystemClient 匹配 0xff00/4，dlsym 不链私有 tbd）
//   - 切换：UIKit 私有类 UISUserInterfaceStyleMode setModeValue:(1=浅 2=深)
//   - 滞回：lux >= upLux 切浅、lux <= downLux 切深（upLux > downLux，防临界抖动）
//   - 手动切换（CC/设置）→ 暂停自动，解锁恢复；锁屏/灭屏 → 停传感器，解锁恢复
// 只注入 SpringBoard（SenseDark.plist）。

#define SD_PROBE_SWITCH 0 // 首轮上机验证用：respring 后 12s 自动翻转一次外观并回报结果（已验证通过，关）
#define SD_DIAG 1         // 诊断开关：1=CFPreferences 日志+socket 探针全开（key 前缀 sb-）；0=零开销。验收/排障时打开

#define SDLOG_TAG_PREFIX "sb"
#define SDLOG_SOCKET 1 // 裸 socket GET 到 Mac（监听 python3 -m http.server 8080）
#include "SDLog.h"
#include "SDALSClient.h"

static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.nx.sensedark.plist";
static NSString *const kPrefsChanged = @"com.nx.sensedark.prefschanged";

#pragma mark - 状态

static BOOL gEnabled = YES;
static int gUpLux = 25;   // >= upLux 切浅
static int gDownLux = 10; // <= downLux 切深
static int gInterval = 3; // 采样间隔，秒
static int gSwitchDelay = 2; // 切换防抖：越限后持续满足该秒数才切（0=立即）
static BOOL gPauseOnManual = YES;
static int gScheduleMode = 0; // 0=未选(按面板开关走) 1=日落 2=自定义 3=环境光（选项页第三项写入）
static int gAutomaticOn = 0;  // 系统显示与亮度页"自动"开关镜像（Settings 侧写入）

static BOOL gPausedByManual; // 用户手动切过 → 暂停自动
static BOOL gScreenOff;      // 灭屏 → 停传感器
static BOOL gSwitching;      // 自己发起的切换（区分手动）

#if SD_DIAG
static long long gLastPingLux = -1;
static int gLuxEventCount;
#endif
// 防抖挂起状态：越限方向 + 首次满足时间；回到滞回区或方向反转即清
static long long gPendingMode; // 0=无 1=浅 2=深
static NSTimeInterval gPendingSince;

static void ALSEventCallback(void *target, void *refcon, void *queue, void *event);

static void SensorStop(void) { SDALSStop(); }

// 采样间隔 gInterval 秒；失败（无服务/符号缺）静默返回，下次事件再重启
static void SensorStart(void) { SDALSStart((uint32_t)gInterval * 1000000u, ALSEventCallback); }

static void SensorRestart(void) { SensorStop(); SensorStart(); }

static void ApplyPrefsDict(NSDictionary *p)
{
    gEnabled = [p[@"enabled"] ?: @YES boolValue];
    gUpLux = [p[@"upLux"] ?: @25 intValue];
    gDownLux = [p[@"downLux"] ?: @10 intValue];
    gInterval = [p[@"interval"] ?: @3 intValue];
    gSwitchDelay = [p[@"switchDelay"] ?: @2 intValue];
    gPauseOnManual = [p[@"pauseOnManual"] ?: @YES boolValue];
    gScheduleMode = [p[@"scheduleMode"] ?: @0 intValue];
    gAutomaticOn = [p[@"automaticOn"] ?: @0 intValue];
    if (gInterval < 1) gInterval = 1;
    if (gSwitchDelay < 0) gSwitchDelay = 0;
    if (gDownLux >= gUpLux) gDownLux = (gUpLux > 2 ? gUpLux - 2 : 0); // 低亮度保底滞回，不减成负数
    gPendingMode = 0;
}

// ctor 阶段专用：直接读 plist 文件，禁止同步 cfprefsd XPC（防 SB 启动卡死）
static void LoadPrefs(void)
{
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath] ?: @{};
    ApplyPrefsDict(p);
}

// 运行期跨进程同步专用：从 cfprefsd 内存直读，解决 CFPreferences 异步落盘导致读旧值竞态
static NSDictionary *CopyLivePrefsDict(void)
{
    CFStringRef domain = CFSTR("com.nx.sensedark");
    CFPreferencesAppSynchronize(domain);
    CFDictionaryRef cfDict = CFPreferencesCopyMultiple(NULL, domain,
                                                       kCFPreferencesCurrentUser,
                                                       kCFPreferencesAnyHost);
    if (cfDict) {
        NSDictionary *d = CFBridgingRelease(cfDict);
        if (d.count > 0) return d;
    }
    return [NSDictionary dictionaryWithContentsOfFile:kPrefsPath] ?: @{};
}

// 环境光调度是否在场：面板开关=总闸。mode 3=接管；mode 1/2=系统调度，退场；
// mode 0（没进过选项页）= 旧行为，但系统"自动"开着（automaticOn=1）时必须退场——
// 否则我们的环境光切换会被系统当"手动改外观"，自动调度被秒关（实测：开关拨 4 次全被弹回）
static BOOL AmbientActive(void)
{
    if (!gEnabled) return NO;
    if (gScheduleMode == 3) return YES;
    if (gScheduleMode == 1 || gScheduleMode == 2) return NO;
    return gAutomaticOn == 0;
}

#pragma mark - 切换

typedef struct {
    long long style;  // 0=none, 1=light, 2=dark
    long long timing; // 0=none, 1=until next transition
} SDStyleOverride;

static IMP o_setOverride;

static BOOL SupportsStyleOverride(Class c)
{
    static int cached = -1;
    if (cached != -1) return cached == 1;
    if (!c) return NO;
    Method m = class_getInstanceMethod(c, @selector(setOverride:));
    if (!m) { cached = 0; return NO; }
    char argBuf[64] = {0};
    method_getArgumentType(m, 2, argBuf, sizeof(argBuf));
    // 兼容 {?=qq} / {UISUserInterfaceStyleModeOverride=qq}
    const char *eq = strchr(argBuf, '=');
    BOOL ok = (argBuf[0] == '{' && eq && strncmp(eq + 1, "qq}", 3) == 0);
    PingFmt("sd-ov-enc?ok=%d&t=%s", ok, argBuf);
    cached = ok ? 1 : 0;
    return ok;
}

static BOOL IsDarkNow(void)
{
    return [UITraitCollection currentTraitCollection].userInterfaceStyle == UIUserInterfaceStyleDark;
}

static BOOL SetStyle(long long mode) // 1=浅 2=深；返回是否成功发起
{
    Class c = objc_getClass("UISUserInterfaceStyleMode");
    if (!c) { PingFmt("sd-nostyleclass"); return NO; }
    id m = [[c alloc] init];
    if (!m) return NO;

    long long curMode = 0;
    if ([m respondsToSelector:@selector(modeValue)]) {
        curMode = ((long long (*)(id, SEL))objc_msgSend)(m, @selector(modeValue));
    }

    // 原生“自动”模式（modeValue 100=日落到日出, 102=自定义时段）下，一律用 setOverride: 切换深浅色，
    // 保持 modeValue 不变——这样“自动”开关不会被系统弹回关闭，“选项”行不会消失！
    if (curMode >= 100 && SupportsStyleOverride(c)) {
        SDStyleOverride ov = { .style = mode, .timing = 1 };
        gSwitching = YES;
        ((void (*)(id, SEL, SDStyleOverride))objc_msgSend)(m, @selector(setOverride:), ov);
        gSwitching = NO;
        PingFmt("sd-set-ov?s=%lld&cm=%lld", mode, curMode);
        return YES;
    }

    if (![c instancesRespondToSelector:@selector(setModeValue:)]) {
        PingFmt("sd-nomodevalue"); return NO;
    }
    gSwitching = YES;
    ((void (*)(id, SEL, long long))objc_msgSend)(m, @selector(setModeValue:), mode);
    gSwitching = NO;
    PingFmt("sd-set-mv?s=%lld&cm=%lld", mode, curMode);
    return YES;
}

// 越限 → 挂起计时；持续满足 gSwitchDelay 秒才切；回滞回区/反向越限即清
static void Evaluate(long long lux)
{
    BOOL dark = IsDarkNow();
    long long want = 0;
    if (lux >= gUpLux && dark) want = 1;
    else if (lux <= gDownLux && !dark) want = 2;

    if (want == 0) { gPendingMode = 0; return; }

    if (gPendingMode != want) {
        gPendingMode = want;
        gPendingSince = [NSDate timeIntervalSinceReferenceDate];
        return;
    }

    if (gSwitchDelay <= 0 ||
        [NSDate timeIntervalSinceReferenceDate] - gPendingSince >= gSwitchDelay) {
        PingFmt(want == 1 ? "sd-tolight?lux=%lld" : "sd-todark?lux=%lld", lux);
        gPendingMode = 0;
        SetStyle(want);
    }
}

static void PublishLiveLux(long long lux)
{
    static int tok = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        notify_register_check("com.nx.sensedark.lux", &tok);
    });
    if (tok >= 0) {
        // 存 lux + 1，使 0 表示“尚未上报”，>=1 表示真实 lux = state - 1
        uint64_t val = (lux >= 0) ? (uint64_t)(lux + 1) : 1;
        notify_set_state(tok, val);
    }
}

// 事件回调（挂在主 runloop，可直接碰 UIKit）
static void ALSEventCallback(void *target, void *refcon, void *queue, void *event) // NOLINT
{
    long long lux;
    if (!SDALSEventLux(event, &lux)) return;
    PublishLiveLux(lux);

#if SD_DIAG
    // 探针流：变化 >=10、贴近任一阈值（±3）、或每第 30 个事件回报一次（固定 key 复写，防膨胀）。
    // 贴阈值必记：短促越限（如 8→2）变化不足 10 也会触发切换，不记就无法解释"显示 5 却切了"
    gLuxEventCount++;
    if (llabs(lux - gLastPingLux) >= 10 || gLuxEventCount % 30 == 1 ||
        lux <= gDownLux + 3 || lux >= gUpLux - 3) {
        gLastPingLux = lux;
        PingFmt("~lux=%lld", lux); // ~ 前缀=固定 key 复写模式
    }
#endif

    if (!AmbientActive() || gPausedByManual || gScreenOff) return;
    Evaluate(lux);
}

#pragma mark - 通知

static void ReloadPrefsLiveAsync(BOOL isStartup)
{
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        NSDictionary *live = CopyLivePrefsDict();
        dispatch_async(dispatch_get_main_queue(), ^{
            int oldInterval = gInterval;
            int oldMode = gScheduleMode;
            BOOL oldEnabled = gEnabled;
            ApplyPrefsDict(live);
            if (!isStartup && gScheduleMode == 3 && oldMode != 3) {
                gPausedByManual = NO; // 新切到“根据环境光”时清掉手动暂停，立即生效
            }
            if (gInterval != oldInterval && SDALSRunning) SensorRestart();
            if (gEnabled != oldEnabled || (AmbientActive() && !SDALSRunning)) {
                if (AmbientActive() && !gScreenOff) SensorStart();
                else if (!gEnabled) SensorStop();
            } else if (!AmbientActive() && SDALSRunning) {
                SensorStop();
            }
            PingFmt(isStartup
                    ? "sd-prefs-boot?en=%d&m=%d&au=%d&up=%d&dn=%d&dl=%d&iv=%d"
                    : "sd-prefs-reloaded?en=%d&m=%d&au=%d&up=%d&dn=%d&dl=%d&iv=%d",
                    gEnabled, gScheduleMode, gAutomaticOn, gUpLux, gDownLux, gSwitchDelay, gInterval);
        });
    });
}

static void PrefsChangedNote(CFNotificationCenterRef c, void *o, CFStringRef n,
                             const void *obj, CFDictionaryRef ui)
{
    ReloadPrefsLiveAsync(NO);
}

// com.apple.iokit.hid.displayStatus 灭/亮都会发，无 payload；
// 统一按"灭屏"处理停采样，解锁时恢复（LightsOut 同款行为）
static void DisplayNote(CFNotificationCenterRef c, void *o, CFStringRef n,
                        const void *obj, CFDictionaryRef ui)
{
    gScreenOff = YES;
    gPendingMode = 0;
    SensorStop();
    PingFmt("sd-display-note-stop");
}

#pragma mark - hooks

// 用户的 CC/设置手动切换也会走这里。手动翻转在任何模式（含环境光接管）都暂停
// 自动切换（否则环境光几秒内把用户手动选的深浅色翻回来）；解锁/重选环境光时恢复。
%hook UISUserInterfaceStyleMode
- (void)setModeValue:(long long)value
{
    %orig;
    if (gSwitching) {
        gSwitching = NO;
    } else if ((value == 1 || value == 2) && gPauseOnManual && gEnabled && !gPausedByManual && AmbientActive()) {
        gPausedByManual = YES;
        PingFmt("sd-manual-pause?set=%lld", value);
    }
}
%end

// 原生“自动”模式（modeValue 100/102）下的外观切换走 setOverride:
//   - 我们自己 ALS 发起（gSwitching==YES）：直接放行
//   - 系统日落/日出定时器清空 override（ov.style==0）：环境光接管时拦截，防与系统调度打架
//   - 用户手动点浅色/深色（ov.style==1/2）：放行并暂停环境光，直到下次解锁恢复
static void H_setOverride(id self, SEL _cmd, SDStyleOverride ov)
{
    if (gSwitching) {
        ((void (*)(id, SEL, SDStyleOverride))o_setOverride)(self, _cmd, ov);
        gSwitching = NO;
        return;
    }
    if (gScheduleMode == 3 && gEnabled && ov.style == 0) {
        PingFmt("sd-supp-clear-ov?t=%lld", ov.timing);
        return;
    }
    ((void (*)(id, SEL, SDStyleOverride))o_setOverride)(self, _cmd, ov);
    if ((ov.style == 1 || ov.style == 2) && gPauseOnManual && gEnabled && !gPausedByManual && AmbientActive()) {
        gPausedByManual = YES;
        PingFmt("sd-manual-pause-ov?s=%lld&t=%lld", ov.style, ov.timing);
    }
}

// 压制系统调度器：SB 内的 DBSDeviceAppearanceScheduleController 若经 set_styleMode: 下发切换，
// 环境光接管时跳过（探针记录它是否真的被调）
static IMP o_dbsSetStyle;
static void H_DBSSetStyle(id self, SEL _cmd, id mode)
{
    if (gScheduleMode == 3 && gEnabled) {
        PingFmt("sd-supp-style?cls=%s", mode ? object_getClassName(mode) : "nil");
        return;
    }
    ((void (*)(id, SEL, id))o_dbsSetStyle)(self, _cmd, mode);
}

// 解锁：清手动暂停 + 恢复采样（iOS17 若改名，表现为灭屏后不恢复，探针可见再修）
%hook CSCoverSheetViewController
- (void)setAuthenticated:(BOOL)authenticated
{
    %orig;
    if (authenticated && (gPausedByManual || gScreenOff)) {
        gPausedByManual = NO;
        gScreenOff = NO;
        if (AmbientActive()) SensorRestart();
        PingFmt("sd-resume");
    }
}
%end

#pragma mark - 启动

%ctor
{
#if SD_DIAG
    PingFmt("sd-loaded?ver=" SD_VERSION);
#endif

    // 按真实运行时 encoding 校验后安全 hook setOverride:
    {
        Class styleCls = objc_getClass("UISUserInterfaceStyleMode");
        if (styleCls && SupportsStyleOverride(styleCls)) {
            MSHookMessageEx(styleCls, @selector(setOverride:), (IMP)H_setOverride, &o_setOverride);
        }
    }

    // 压制系统调度：SB 内 DBS 控制器经 set_styleMode: 下发的切换，环境光接管时拦截
    {
        Class dbs = objc_getClass("DBSDeviceAppearanceScheduleController");
        if (dbs && class_getInstanceMethod(dbs, @selector(set_styleMode:)))
            MSHookMessageEx(dbs, @selector(set_styleMode:), (IMP)H_DBSSetStyle, &o_dbsSetStyle);
    }

    LoadPrefs();

    CFNotificationCenterRef dc = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(dc, NULL, PrefsChangedNote,
                                     (CFStringRef)kPrefsChanged, NULL,
                                     CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(dc, NULL, DisplayNote,
                                     CFSTR("com.apple.iokit.hid.displayStatus"), NULL,
                                     CFNotificationSuspensionBehaviorDeliverImmediately);

    // 类可能不存在（iOS17 改名）：显式传类，缺了只跳过该 hook 不炸 %init
    %init(UISUserInterfaceStyleMode = NSClassFromString(@"UISUserInterfaceStyleMode"),
          CSCoverSheetViewController = NSClassFromString(@"CSCoverSheetViewController"));

    // roothide：dpkg 装不进 trustcache（Sileo 才注册），借 libjailbreak 导出 API 自注册；
    // 目录级注册顺便覆盖本 tweak + prefs 副本，respring 后由 SB 引导注入恢复全机
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        void *h = dlopen("/basebin/libjailbreak.dylib", RTLD_NOW);
        if (!h) return;
        int (*add_file)(const char *) = dlsym(h, "jb_trustcache_add_file");
        int (*add_dir)(const char *) = dlsym(h, "jb_trustcache_add_directory");
        if (!add_file || !add_dir) return;
        add_file("/usr/lib/TweakInject/SenseDark.dylib");
        add_dir("/usr/lib/TweakInject");
        add_dir("/Library/PreferenceBundles");
    });

    if (AmbientActive()) SensorStart();
    // 异步从 cfprefsd 拉取真实偏好：roothide 下 SB ctor 直读磁盘 plist 可能失败回退默认值，
    // 异步拉取不阻塞 SB 启动且确保 respring 后立即恢复用户真实的 upLux/downLux/interval。
    ReloadPrefsLiveAsync(YES);

#if SD_PROBE_SWITCH
    // 首轮上机验证：12s 后自动翻转一次系统外观，2s 后回报是否真的切过去
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 12 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        if (!objc_getClass("UISUserInterfaceStyleMode")) return;
        BOOL wasDark = IsDarkNow();
        PingFmt("sd-testswitch?wasdark=%d", wasDark);
        if (SetStyle(wasDark ? 1 : 2)) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                PingFmt("sd-testswitch-result?wasdark=%d&nowdark=%d", wasDark, IsDarkNow());
            });
        }
    });
#endif
}

%dtor { SensorStop(); }

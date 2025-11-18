#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#include <dlfcn.h>
#include <stdarg.h>
#include <stdlib.h>
#include <sys/time.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

// SenseDark：环境光 → 系统深浅色自动切换（DarkModeBuddy 的 iOS 版）
// 机制参考 skittyblock/LightsOut(GPLv3)，实现全部重写：
//   - ALS 订阅：IOHIDEventSystemClient 匹配 PrimaryUsagePage 0xff00 / PrimaryUsage 4，
//     设 ReportInterval(µs) 后事件回调里取 lux；符号全部 dlsym，不链私有 tbd
//   - 切换：UIKit 私有类 UISUserInterfaceStyleMode setModeValue:(1=浅 2=深)
//   - 滞回：lux >= upLux 切浅、lux <= downLux 切深（upLux > downLux，防临界抖动）
//   - 手动切换（CC/设置）→ 暂停自动，解锁恢复；锁屏/灭屏 → 停传感器，解锁恢复
// 只注入 SpringBoard（SenseDark.plist）。

#define SD_PROBE_SWITCH 0 // 首轮上机验证用：respring 后 12s 自动翻转一次外观并回报结果（已验证通过，关）
#define SD_DIAG 0         // 诊断开关：1=CFPreferences 日志+探针全开（key 前缀 sb-）；0=零开销。验收/排障时打开

static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.nx.sensedark.plist";
static NSString *const kPrefsChanged = @"com.nx.sensedark.prefschanged";

#pragma mark - 状态

static BOOL gEnabled = YES;
static int gUpLux = 50;   // >= upLux 切浅
static int gDownLux = 40; // <= downLux 切深
static int gInterval = 3; // 采样间隔，秒
static int gSwitchDelay = 2; // 切换防抖：越限后持续满足该秒数才切（0=立即）
static BOOL gPauseOnManual = YES;
static int gScheduleMode = 0; // 0=未选(按面板开关走) 1=日落 2=自定义 3=环境光（选项页第三项写入）

static BOOL gPausedByManual; // 用户手动切过 → 暂停自动
static BOOL gScreenOff;      // 灭屏 → 停传感器
static BOOL gSwitching;      // 自己发起的切换（区分手动）

#if SD_DIAG
static long long gLastPingLux = -1;
static int gLuxEventCount;
#endif
static int gPingSeq;

// 防抖挂起状态：越限方向 + 首次满足时间；回到滞回区或方向反转即清
static long long gPendingMode; // 0=无 1=浅 2=深
static NSTimeInterval gPendingSince;

#pragma mark - 诊断 ping（oslog 不落盘，裸 socket GET 到 Mac，监听端 python3 -m http.server 8080）

static void PingFmt(const char *fmt, ...)
{
    if (!SD_DIAG) return; // 常量分支，编译期消除；运行零开销
    char tag[256];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(tag, sizeof(tag), fmt, ap);
    va_end(ap);

    // 主通道：CFPreferences（cfprefsd 代写，SB/Settings 沙盒免疫——fopen /var/mobile 会被静默拒）
    // 读法：/var/mobile/Library/Preferences/com.nx.sensedark.debug.plist
    {
        char key[320], val[24];
        const char *k;
        if (tag[0] == '~') {
            k = tag; // '~' 前缀=固定 key 复写（高频流式值防膨胀）
        } else {
            snprintf(key, sizeof(key), "sb-%04d %s", __sync_fetch_and_add(&gPingSeq, 1) + 1, tag);
            k = key;
        }
        struct timeval tv;
        gettimeofday(&tv, NULL);
        struct tm tmv;
        localtime_r(&tv.tv_sec, &tmv);
        strftime(val, sizeof(val), "%H:%M:%S", &tmv);
        CFPreferencesSetValue((__bridge CFStringRef)@(k),
                              (__bridge CFStringRef)@(val),
                              CFSTR("com.nx.sensedark.debug"),
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        CFPreferencesAppSynchronize(CFSTR("com.nx.sensedark.debug"));
    }

    char req[384];
    snprintf(req, sizeof(req), "GET /%s?pid=%d HTTP/1.0\r\nHost: 192.168.2.22\r\n\r\n",
             tag, getpid());
    const char *reqCopy = strdup(req); // block 不能捕获栈数组

    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) { free((void *)reqCopy); return; }
        struct sockaddr_in addr = {0};
        addr.sin_family = AF_INET;
        addr.sin_port = htons(8080);
        inet_pton(AF_INET, "192.168.2.22", &addr.sin_addr);
        if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0)
            write(fd, reqCopy, strlen(reqCopy));
        close(fd);
        free((void *)reqCopy);
    });
}

#pragma mark - IOHID（dlsym，值取自 Apple IOHIDEventTypes.h：type 12=ALS，Level 字段=12<<16）

#define kSDHIDEventTypeALS 12
#define kSDHIDEventFieldALSLevel (12 << 16)

typedef void (*SDHIDEventCallback)(void *target, void *refcon, void *queue, void *event);

static void *(*s_ClientCreate)(CFAllocatorRef);
static int (*s_ClientSetMatching)(void *, CFDictionaryRef);
static CFArrayRef (*s_ClientCopyServices)(void *);
static int (*s_ServiceSetProperty)(void *, CFStringRef, CFTypeRef);
static int (*s_ClientSchedule)(void *, CFRunLoopRef, CFStringRef);
static int (*s_ClientRegisterCallback)(void *, SDHIDEventCallback, void *, void *);
static int (*s_ClientUnregisterCallback)(void *);
static int (*s_ClientUnschedule)(void *, CFRunLoopRef, CFStringRef);
static uint32_t (*s_EventGetType)(void *);
static long long (*s_EventGetIntegerValue)(void *, int32_t);

static void *gClient;
static CFRunLoopRef gRunLoop;
static BOOL gSensorRunning;

static void ALSEventCallback(void *target, void *refcon, void *queue, void *event);

static BOOL HIDResolveSyms(void)
{
    s_ClientCreate = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
    s_ClientSetMatching = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientSetMatching");
    s_ClientCopyServices = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServices");
    s_ServiceSetProperty = dlsym(RTLD_DEFAULT, "IOHIDServiceClientSetProperty");
    s_ClientSchedule = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientScheduleWithRunLoop");
    s_ClientRegisterCallback = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientRegisterEventCallback");
    s_ClientUnregisterCallback = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientUnregisterEventCallback");
    s_ClientUnschedule = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientUnscheduleWithRunLoop");
    s_EventGetType = dlsym(RTLD_DEFAULT, "IOHIDEventGetType");
    s_EventGetIntegerValue = dlsym(RTLD_DEFAULT, "IOHIDEventGetIntegerValue");

    BOOL ok = s_ClientCreate && s_ClientSetMatching && s_ClientCopyServices &&
              s_ServiceSetProperty && s_ClientSchedule && s_ClientRegisterCallback &&
              s_EventGetType && s_EventGetIntegerValue;
    if (!ok) PingFmt("sd-hidsyms?create=%d", s_ClientCreate != NULL);
    return ok;
}

static void SensorStop(void)
{
    if (!gClient || !gSensorRunning) return;
    if (s_ClientUnregisterCallback) s_ClientUnregisterCallback(gClient);
    if (s_ClientUnschedule) s_ClientUnschedule(gClient, gRunLoop, kCFRunLoopDefaultMode);
    gSensorRunning = NO;
}

// 建 client → 按 usage 匹配 ALS → 设采样间隔 → 挂主 runloop 收事件
static void SensorStart(void)
{
    if (!HIDResolveSyms()) return;

    if (!gClient) {
        gClient = s_ClientCreate(kCFAllocatorDefault);
        if (!gClient) { PingFmt("sd-client-create-fail"); return; }

        int page = 0xff00, usage = 4; // Apple vendor-defined page / ALS
        CFNumberRef vals[2];
        CFStringRef keys[2];
        vals[0] = CFNumberCreate(NULL, kCFNumberSInt32Type, &page);
        vals[1] = CFNumberCreate(NULL, kCFNumberSInt32Type, &usage);
        keys[0] = CFStringCreateWithCString(NULL, "PrimaryUsagePage", kCFStringEncodingUTF8);
        keys[1] = CFStringCreateWithCString(NULL, "PrimaryUsage", kCFStringEncodingUTF8);
        CFDictionaryRef match = CFDictionaryCreate(NULL, (const void **)keys, (const void **)vals,
                                                   2, &kCFTypeDictionaryKeyCallBacks,
                                                   &kCFTypeDictionaryValueCallBacks);
        s_ClientSetMatching(gClient, match);
        CFRelease(match);
        CFRelease(vals[0]); CFRelease(vals[1]);
        CFRelease(keys[0]); CFRelease(keys[1]);
    }

    CFArrayRef svcs = s_ClientCopyServices(gClient);
    long n = svcs ? CFArrayGetCount(svcs) : -1;
    PingFmt("sd-alssvcs?n=%ld", n);
    if (n <= 0) return;

    int ri = gInterval * 1000000; // ReportInterval 单位 µs
    CFNumberRef interval = CFNumberCreate(NULL, kCFNumberIntType, &ri);
    s_ServiceSetProperty((void *)CFArrayGetValueAtIndex(svcs, 0), CFSTR("ReportInterval"), interval);
    CFRelease(interval);
    CFRelease(svcs);

    gRunLoop = CFRunLoopGetMain();
    s_ClientSchedule(gClient, gRunLoop, kCFRunLoopDefaultMode);
    s_ClientRegisterCallback(gClient, ALSEventCallback, NULL, NULL);
    gSensorRunning = YES;
}

static void SensorRestart(void) { SensorStop(); SensorStart(); }

static void LoadPrefs(void)
{
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath] ?: @{};
    gEnabled = [p[@"enabled"] ?: @YES boolValue];
    gUpLux = [p[@"upLux"] ?: @50 intValue];
    gDownLux = [p[@"downLux"] ?: @40 intValue];
    gInterval = [p[@"interval"] ?: @3 intValue];
    gSwitchDelay = [p[@"switchDelay"] ?: @2 intValue];
    gPauseOnManual = [p[@"pauseOnManual"] ?: @YES boolValue];
    gScheduleMode = [p[@"scheduleMode"] ?: @0 intValue];
    if (gDownLux >= gUpLux) gDownLux = gUpLux - 5; // 保底滞回，防抖动
    gPendingMode = 0;
}

// 环境光调度是否在场：面板开关=总闸；选项页选了系统调度（1/2）就退场，选环境光（3）接管，
// 从没进过选项页（0）保持旧行为（纯面板开关语义）
static BOOL AmbientActive(void)
{
    return gEnabled && gScheduleMode != 1 && gScheduleMode != 2;
}

#pragma mark - 切换

static BOOL IsDarkNow(void)
{
    return [UITraitCollection currentTraitCollection].userInterfaceStyle == UIUserInterfaceStyleDark;
}

static BOOL SetStyle(long long mode) // 1=浅 2=深；返回是否成功发起
{
    Class c = objc_getClass("UISUserInterfaceStyleMode");
    if (!c) { PingFmt("sd-nostyleclass"); return NO; }
    if (![c instancesRespondToSelector:@selector(setModeValue:)]) {
        PingFmt("sd-nomodevalue"); return NO;
    }
    id m = [[c alloc] init];
    gSwitching = YES;
    ((void (*)(id, SEL, long long))objc_msgSend)(m, @selector(setModeValue:), mode);
    gSwitching = NO;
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

// 事件回调（挂在主 runloop，可直接碰 UIKit）
static void ALSEventCallback(void *target, void *refcon, void *queue, void *event) // NOLINT
{
    if (s_EventGetType(event) != kSDHIDEventTypeALS) return;
    long long lux = s_EventGetIntegerValue(event, kSDHIDEventFieldALSLevel);

#if SD_DIAG
    // 探针流：变化 >=10 或每第 30 个事件回报一次（固定 key 复写，防 debug plist 无限膨胀）
    gLuxEventCount++;
    if (llabs(lux - gLastPingLux) >= 10 || gLuxEventCount % 30 == 1) {
        gLastPingLux = lux;
        PingFmt("~lux=%lld", lux); // ~ 前缀=固定 key 复写模式
    }
#endif

    if (!AmbientActive() || gPausedByManual || gScreenOff) return;
    Evaluate(lux);
}

#pragma mark - 通知

static void PrefsChangedNote(CFNotificationCenterRef c, void *o, CFStringRef n,
                             const void *obj, CFDictionaryRef ui)
{
    int oldInterval = gInterval;
    BOOL oldEnabled = gEnabled;
    LoadPrefs();
    if (gInterval != oldInterval && gSensorRunning) SensorRestart();
    if (gEnabled != oldEnabled) {
        if (gEnabled && !gScreenOff) SensorStart();
        else if (!gEnabled) SensorStop();
    }
    PingFmt("sd-prefs-reloaded?enabled=%d&mode=%d", gEnabled, gScheduleMode);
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

// 用户的 CC/设置手动切换也会走这里。环境光接管（scheduleMode==3）期间，
// 系统日落/时段调度的翻转也走这里——不当"手动"处理（不暂停），交给 Evaluate 拉回
%hook UISUserInterfaceStyleMode
- (void)setModeValue:(long long)value
{
    %orig;
    if (gSwitching) gSwitching = NO;
    else if (gScheduleMode == 3 && gEnabled) {
        PingFmt("sd-ext-switch?set=%lld", value); // 环境光接管中：外部翻转（系统调度等），记录不暂停
    }
    else if (gPauseOnManual && gEnabled && !gPausedByManual) {
        gPausedByManual = YES;
        PingFmt("sd-manual-pause?set=%lld", value);
    }
}
%end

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
        if (gEnabled) SensorRestart();
        PingFmt("sd-resume");
    }
}
%end

#pragma mark - 启动

%ctor
{
#if SD_DIAG
    PingFmt("sd-loaded?ver=0.1.0-14");

    // 探针：SB 里管外观调度的类（后续接管用），名字含外观/调度即报
    {
        unsigned int n = 0;
        Class *classes = objc_copyClassList(&n);
        for (unsigned int i = 0; i < n; i++) {
            const char *name = class_getName(classes[i]);
            if ((strstr(name, "Appearance") && strstr(name, "Sched")) ||
                strstr(name, "AutoDarkMode"))
                PingFmt("sd-sbcls?c=%s", name);
        }
        if (classes) free(classes);
    }

    // 探针 v6：DBS 调度控制器方法表（SB 侧接管/压制目标；ctor 一次 + 15s 一次防懒加载晚到）
    {
        void (^dumpDBS)(void) = ^{
            Class dbs = objc_getClass("DBSDeviceAppearanceScheduleController");
            if (!dbs) { PingFmt("sd-sbdbs?found=0"); return; }
            unsigned int m = 0;
            Method *ms = class_copyMethodList(dbs, &m);
            PingFmt("sd-sbdbs?found=1&n=%u", m);
            for (unsigned int j = 0; j < m && j < 48; j++)
                PingFmt("sd-sbdbs-m?m=%s", sel_getName(method_getName(ms[j])));
            if (ms) free(ms);
            Class sup = class_getSuperclass(dbs);
            if (sup) PingFmt("sd-sbdbs-super?s=%s", class_getName(sup));
        };
        dumpDBS();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC),
                       dispatch_get_global_queue(0, 0), dumpDBS);
    }

#endif // SD_DIAG（以上 ctor 探针全部可关）

    // 压制系统调度：SB 内 DBS 控制器经 set_styleMode: 下发的切换，环境光接管时拦截
    {
        Class dbs = objc_getClass("DBSDeviceAppearanceScheduleController");
        if (dbs && class_getInstanceMethod(dbs, @selector(set_styleMode:)))
            MSHookMessageEx(dbs, @selector(set_styleMode:), (IMP)H_DBSSetStyle, &o_dbsSetStyle);
        PingFmt("sd-supp-installed?has=%d", dbs != NULL);
    }

#if SD_DIAG
    // 探针：关键私有类存在性
    PingFmt("sd-cls?stylemode=%d&coversheet=%d&bluelight=%d",
            objc_getClass("UISUserInterfaceStyleMode") != NULL,
            objc_getClass("CSCoverSheetViewController") != NULL,
            objc_getClass("CBBlueLightClient") != NULL);
#endif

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

    if (gEnabled) SensorStart();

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

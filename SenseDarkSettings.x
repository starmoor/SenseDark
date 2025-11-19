#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#include <dlfcn.h>
#include <math.h>
#include <notify.h>
#include <string.h>
#include <sys/time.h>
#include <unistd.h>

#define SD_DIAG 1 // 诊断开关：1=关键事件写 com.nx.sensedark.debug（st- 前缀）；0=零开销

#pragma mark - 轻量异步诊断日志

static void Ping(const char *tag)
{
    if (!SD_DIAG) return;
    static int seq;
    static char launchTag[16];
    static dispatch_once_t lt;
    dispatch_once(&lt, ^{
        time_t now = time(NULL);
        struct tm tmv;
        localtime_r(&now, &tmv);
        strftime(launchTag, sizeof(launchTag), "%H%M%S", &tmv);
    });

    char key[340], val[24];
    snprintf(key, sizeof(key), "st-%s-%04d %s", launchTag, __sync_fetch_and_add(&seq, 1) + 1, tag);
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmv;
    localtime_r(&tv.tv_sec, &tmv);
    strftime(val, sizeof(val), "%H:%M:%S", &tmv);
    NSString *keyStr = @(key), *valStr = @(val);
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        CFPreferencesSetValue((__bridge CFStringRef)keyStr, (__bridge CFPropertyListRef)valStr,
                              CFSTR("com.nx.sensedark.debug"),
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        CFPreferencesAppSynchronize(CFSTR("com.nx.sensedark.debug"));
    });
}

static void PingFmt(const char *fmt, ...)
{
    if (!SD_DIAG) return;
    char tag[256];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(tag, sizeof(tag), fmt, ap);
    va_end(ap);
    Ping(tag);
}

#pragma mark - 常量、多语言与偏好读写（com.nx.sensedark 域）

static NSString *const kPrefsDomain = @"com.nx.sensedark";
static NSString *const kOurSpecID = @"SENSEDARK_AMBIENT";
static NSString *const kAmbientPrefix = @"SD_AMB_";
static NSString *const kRadioCheckedKey = @"radioGroupCheckedSpecifier";

// 轻量多语言适配：中文 / 英语 / 俄语（其余语言默认回退英语）
static NSString *SDLoc(NSString *zh, NSString *en, NSString *ru)
{
    NSString *lang = [NSLocale preferredLanguages].firstObject;
    if ([lang hasPrefix:@"zh"]) return zh;
    if ([lang hasPrefix:@"ru"]) return ru;
    return en;
}

static NSString *SDTitleAmbient(void)
{
    return SDLoc(@"根据环境光", @"Ambient Light", @"По освещенности");
}

// PSCellType 枚举值（Preferences.framework）
enum {
    kSDGroupCell      = 0,
    kSDListItemCell   = 3,
    kSDTitleValueCell = 4,
    kSDSliderCell     = 5,
    kSDSwitchCell     = 6,
};

static void PostPrefsChanged(void)
{
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.nx.sensedark.prefschanged"),
                                         NULL, NULL, TRUE);
}

static id ReadPrefObj(NSString *key)
{
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kPrefsDomain);
    return v ? CFBridgingRelease(v) : nil;
}

static int ReadScheduleMode(void)
{
    id v = ReadPrefObj(@"scheduleMode");
    return [v respondsToSelector:@selector(intValue)] ? [v intValue] : 0;
}

static void WriteKey(NSString *key, NSNumber *value)
{
    CFPreferencesSetValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value,
                          (__bridge CFStringRef)kPrefsDomain,
                          kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
}

static void WriteScheduleMode(int mode)
{
    WriteKey(@"scheduleMode", @(mode));
    PostPrefsChanged();
    PingFmt("st-mode-set?m=%d", mode);
}

#pragma mark - PSSpecifier / PSListController 运行时辅助

static NSString *SpecIdent(id sp)
{
    if (!sp) return nil;
    if ([sp respondsToSelector:@selector(identifier)])
        return ((id (*)(id, SEL))objc_msgSend)(sp, @selector(identifier));
    if ([sp respondsToSelector:@selector(propertyForKey:)])
        return ((id (*)(id, SEL, id))objc_msgSend)(sp, @selector(propertyForKey:), @"id");
    return nil;
}

static id SpecProp(id sp, NSString *key)
{
    if (sp && [sp respondsToSelector:@selector(propertyForKey:)])
        return ((id (*)(id, SEL, id))objc_msgSend)(sp, @selector(propertyForKey:), key);
    return nil;
}

static long SpecCellType(id sp)
{
    if (sp && [sp respondsToSelector:@selector(cellType)])
        return ((long (*)(id, SEL))objc_msgSend)(sp, @selector(cellType));
    return kSDListItemCell;
}

static void SpecSetProperty(id sp, id value, NSString *key)
{
    if (sp && [sp respondsToSelector:@selector(setProperty:forKey:)])
        ((void (*)(id, SEL, id, id))objc_msgSend)(sp, @selector(setProperty:forKey:), value, key);
}

static id SpecForID(id controller, NSString *ident)
{
    if (controller && [controller respondsToSelector:@selector(specifierForID:)])
        return ((id (*)(id, SEL, id))objc_msgSend)(controller, @selector(specifierForID:), ident);
    return nil;
}

static id SpecAtIndexPath(id controller, id indexPath)
{
    if (controller && indexPath && [controller respondsToSelector:@selector(specifierAtIndexPath:)])
        return ((id (*)(id, SEL, id))objc_msgSend)(controller, @selector(specifierAtIndexPath:), indexPath);
    return nil;
}

static NSIndexPath *IndexPathForSpec(id controller, id sp)
{
    if (controller && sp && [controller respondsToSelector:@selector(indexPathForSpecifier:)])
        return ((NSIndexPath *(*)(id, SEL, id))objc_msgSend)(controller, @selector(indexPathForSpecifier:), sp);
    return nil;
}

static NSInteger IndexOfSpec(id controller, id sp)
{
    if (controller && sp && [controller respondsToSelector:@selector(indexOfSpecifier:)])
        return ((NSInteger (*)(id, SEL, id))objc_msgSend)(controller, @selector(indexOfSpecifier:), sp);
    return NSNotFound;
}

static BOOL IsRadioItemID(NSString *ident)
{
    return [ident isEqualToString:@"FROM_SUNSET_TO_SUNRISE"] ||
           [ident isEqualToString:@"SCHEDULE"] ||
           [ident isEqualToString:kOurSpecID];
}

static BOOL IsAmbientConfigID(NSString *ident)
{
    return [ident hasPrefix:kAmbientPrefix];
}

static IMP SuperIMPFor(Class c, SEL sel)
{
    for (Class s = class_getSuperclass(c); s; s = class_getSuperclass(s)) {
        Method m = class_getInstanceMethod(s, sel);
        if (m) return method_getImplementation(m);
    }
    return NULL;
}

#pragma mark - 实时环境光监测（仅在“选项”页选中“根据环境光”且页面可见时运行，离开即停）

#define kSDHIDEventTypeALS 12
#define kSDHIDEventFieldALSLevel (12 << 16)

typedef void (*SDSettingsHIDCallback)(void *target, void *refcon, void *queue, void *event);

static long long sLiveLux = -1; // -1=尚未读到
static __weak id sLiveController = nil;
static void *sHIDClient = NULL;
static BOOL sHIDRunning = NO;
static dispatch_source_t sNotifyPollTimer = nil;
static int sLuxNotifyToken = -1;

static void *(*h_ClientCreate)(CFAllocatorRef);
static int (*h_ClientSetMatching)(void *, CFDictionaryRef);
static CFArrayRef (*h_ClientCopyServices)(void *);
static int (*h_ServiceSetProperty)(void *, CFStringRef, CFTypeRef);
static int (*h_ClientSchedule)(void *, CFRunLoopRef, CFStringRef);
static int (*h_ClientRegisterCallback)(void *, SDSettingsHIDCallback, void *, void *);
static int (*h_ClientUnregisterCallback)(void *);
static int (*h_ClientUnschedule)(void *, CFRunLoopRef, CFStringRef);
static uint32_t (*h_EventGetType)(void *);
static long long (*h_EventGetIntegerValue)(void *, int32_t);

static NSString *FormatLiveLux(long long lux)
{
    if (lux < 0) return @"--";
    return [NSString stringWithFormat:@"%lld %@", lux, SDLoc(@"lux", @"lux", @"лк")];
}

static void RefreshLiveLuxCellOnMain(void)
{
    id ctrl = sLiveController;
    if (!ctrl) return;
    id luxSpec = SpecForID(ctrl, @"SD_AMB_LUX");
    if (!luxSpec) return;
    NSIndexPath *ip = IndexPathForSpec(ctrl, luxSpec);
    if (!ip) return;
    UITableView *tv = [ctrl respondsToSelector:@selector(table)]
        ? ((UITableView *(*)(id, SEL))objc_msgSend)(ctrl, @selector(table))
        : nil;
    UITableViewCell *cell = tv ? [tv cellForRowAtIndexPath:ip] : nil;
    if (cell) {
        cell.detailTextLabel.text = FormatLiveLux(sLiveLux);
    }
}

static void OnLiveLuxSample(long long lux)
{
    if (lux < 0) lux = 0;
    if (sLiveLux == lux) return;
    sLiveLux = lux;
    if ([NSThread isMainThread]) {
        RefreshLiveLuxCellOnMain();
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ RefreshLiveLuxCellOnMain(); });
    }
}

static void SettingsHIDCallback(void *target, void *refcon, void *queue, void *event)
{
    if (!h_EventGetType || !h_EventGetIntegerValue) return;
    if (h_EventGetType(event) != kSDHIDEventTypeALS) return;
    long long lux = h_EventGetIntegerValue(event, kSDHIDEventFieldALSLevel);
    OnLiveLuxSample(lux);
}

static BOOL TryStartLocalHID(void)
{
    if (sHIDRunning) return YES;
    static dispatch_once_t once;
    static BOOL symsOK = NO;
    dispatch_once(&once, ^{
        h_ClientCreate = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreate");
        h_ClientSetMatching = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientSetMatching");
        h_ClientCopyServices = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServices");
        h_ServiceSetProperty = dlsym(RTLD_DEFAULT, "IOHIDServiceClientSetProperty");
        h_ClientSchedule = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientScheduleWithRunLoop");
        h_ClientRegisterCallback = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientRegisterEventCallback");
        h_ClientUnregisterCallback = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientUnregisterEventCallback");
        h_ClientUnschedule = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientUnscheduleWithRunLoop");
        h_EventGetType = dlsym(RTLD_DEFAULT, "IOHIDEventGetType");
        h_EventGetIntegerValue = dlsym(RTLD_DEFAULT, "IOHIDEventGetIntegerValue");
        symsOK = (h_ClientCreate && h_ClientSetMatching && h_ClientCopyServices &&
                  h_ServiceSetProperty && h_ClientSchedule && h_ClientRegisterCallback &&
                  h_EventGetType && h_EventGetIntegerValue);
    });
    if (!symsOK) return NO;

    if (!sHIDClient) {
        sHIDClient = h_ClientCreate(kCFAllocatorDefault);
        if (!sHIDClient) return NO;
        int page = 0xff00, usage = 4;
        CFNumberRef vals[2] = {
            CFNumberCreate(NULL, kCFNumberSInt32Type, &page),
            CFNumberCreate(NULL, kCFNumberSInt32Type, &usage),
        };
        CFStringRef keys[2] = { CFSTR("PrimaryUsagePage"), CFSTR("PrimaryUsage") };
        CFDictionaryRef match = CFDictionaryCreate(NULL, (const void **)keys, (const void **)vals, 2,
                                                   &kCFTypeDictionaryKeyCallBacks,
                                                   &kCFTypeDictionaryValueCallBacks);
        h_ClientSetMatching(sHIDClient, match);
        CFRelease(match);
        CFRelease(vals[0]);
        CFRelease(vals[1]);
    }

    CFArrayRef svcs = h_ClientCopyServices(sHIDClient);
    long n = svcs ? CFArrayGetCount(svcs) : 0;
    if (n <= 0) {
        if (svcs) CFRelease(svcs);
        return NO;
    }

    int ri = 500000; // 0.5 秒快速响应，便于实时观察微调
    CFNumberRef interval = CFNumberCreate(NULL, kCFNumberIntType, &ri);
    h_ServiceSetProperty((void *)CFArrayGetValueAtIndex(svcs, 0), CFSTR("ReportInterval"), interval);
    CFRelease(interval);
    CFRelease(svcs);

    h_ClientSchedule(sHIDClient, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
    h_ClientRegisterCallback(sHIDClient, SettingsHIDCallback, NULL, NULL);
    sHIDRunning = YES;
    return YES;
}

static void PollSpringBoardLuxOnce(void)
{
    if (sLuxNotifyToken < 0) {
        notify_register_check("com.nx.sensedark.lux", &sLuxNotifyToken);
    }
    if (sLuxNotifyToken < 0) return;
    uint64_t state = 0;
    if (notify_get_state(sLuxNotifyToken, &state) == NOTIFY_STATUS_OK && state > 0) {
        OnLiveLuxSample((long long)(state - 1));
    }
}

static void StopLiveLuxMonitor(void)
{
    if (sHIDRunning && sHIDClient) {
        if (h_ClientUnregisterCallback) h_ClientUnregisterCallback(sHIDClient);
        if (h_ClientUnschedule) h_ClientUnschedule(sHIDClient, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
        sHIDRunning = NO;
    }
    if (sNotifyPollTimer) {
        dispatch_source_cancel(sNotifyPollTimer);
        sNotifyPollTimer = nil;
    }
}

static void StartLiveLuxMonitor(id controller)
{
    sLiveController = controller;
    // 先读取一次 SpringBoard 缓存的最新值，进页面瞬间即可显示数字而非空白
    PollSpringBoardLuxOnce();

    if (TryStartLocalHID()) {
        if (sNotifyPollTimer) {
            dispatch_source_cancel(sNotifyPollTimer);
            sNotifyPollTimer = nil;
        }
        return;
    }

    // 兜底：若 Settings 进程拿不到本地 HID 服务，每秒读一次 SpringBoard 发布的 notify state
    if (!sNotifyPollTimer) {
        sNotifyPollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(sNotifyPollTimer, DISPATCH_TIME_NOW,
                                  (uint64_t)(1 * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(sNotifyPollTimer, ^{
            PollSpringBoardLuxOnce();
        });
        dispatch_resume(sNotifyPollTimer);
    }
}

#pragma mark - 环境光设置项 Target 与 Specifier 构造（在选中“根据环境光”时动态展开）

@interface SDAmbientPrefsTarget : NSObject
+ (instancetype)sharedTarget;
- (id)getLiveLuxForSpecifier:(id)specifier;
- (id)getAmbientPrefForSpecifier:(id)specifier;
- (void)setAmbientPref:(id)value specifier:(id)specifier;
@end

@implementation SDAmbientPrefsTarget

+ (instancetype)sharedTarget
{
    static SDAmbientPrefsTarget *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SDAmbientPrefsTarget new]; });
    return inst;
}

- (id)getLiveLuxForSpecifier:(id)specifier
{
    return FormatLiveLux(sLiveLux);
}

- (id)getAmbientPrefForSpecifier:(id)specifier
{
    NSString *key = SpecProp(specifier, @"key");
    id defVal = SpecProp(specifier, @"default");
    id raw = key ? ReadPrefObj(key) : nil;
    id val = raw ?: defVal;
    if (!val) return @0;

    // 滑块值自动对齐整数并限制在 [min, max] 范围内，避免历史大值越界或显示多位小数
    if (SpecCellType(specifier) == kSDSliderCell) {
        double v = round([val doubleValue]);
        NSNumber *minN = SpecProp(specifier, @"min");
        NSNumber *maxN = SpecProp(specifier, @"max");
        if (minN && v < [minN doubleValue]) v = [minN doubleValue];
        if (maxN && v > [maxN doubleValue]) v = [maxN doubleValue];
        return @((int)v);
    }
    return @([val boolValue]);
}

- (void)setAmbientPref:(id)value specifier:(id)specifier
{
    NSString *key = SpecProp(specifier, @"key");
    if (!key) return;

    NSNumber *toWrite;
    if (SpecCellType(specifier) == kSDSliderCell) {
        int iv = (int)lround([value doubleValue]);
        NSNumber *minN = SpecProp(specifier, @"min");
        NSNumber *maxN = SpecProp(specifier, @"max");
        if (minN && iv < [minN intValue]) iv = [minN intValue];
        if (maxN && iv > [maxN intValue]) iv = [maxN intValue];
        toWrite = @(iv);
    } else {
        toWrite = @([value boolValue]);
    }

    WriteKey(key, toWrite);
    PostPrefsChanged();
    PingFmt("st-pref-set?k=%s&v=%d", key.UTF8String, [toWrite intValue]);
}

@end

static id MakeGroupSpecifier(NSString *ident, NSString *title, NSString *footer)
{
    Class specCls = objc_getClass("PSSpecifier");
    if (!specCls) return nil;
    id g = nil;
    if ([specCls respondsToSelector:@selector(groupSpecifierWithID:name:)]) {
        g = ((id (*)(Class, SEL, id, id))objc_msgSend)(
            specCls, @selector(groupSpecifierWithID:name:), ident, title);
    }
    if (!g) {
        g = ((id (*)(Class, SEL, id, id, SEL, SEL, Class, long, BOOL))objc_msgSend)(
            specCls,
            @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
            title, nil, NULL, NULL, Nil, kSDGroupCell, NO);
        SpecSetProperty(g, ident, @"id");
    }
    if (footer.length) {
        SpecSetProperty(g, footer, @"footerText");
    }
    return g;
}

static id MakeSliderSpecifier(NSString *ident, NSString *key, double minVal, double maxVal, int defVal)
{
    Class specCls = objc_getClass("PSSpecifier");
    if (!specCls) return nil;
    id target = [SDAmbientPrefsTarget sharedTarget];
    id sp = ((id (*)(Class, SEL, id, id, SEL, SEL, Class, long, BOOL))objc_msgSend)(
        specCls,
        @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
        @"",
        target,
        @selector(setAmbientPref:specifier:),
        @selector(getAmbientPrefForSpecifier:),
        Nil,
        kSDSliderCell,
        NO);
    if (!sp) return nil;
    SpecSetProperty(sp, ident, @"id");
    SpecSetProperty(sp, key, @"key");
    SpecSetProperty(sp, kPrefsDomain, @"defaults");
    SpecSetProperty(sp, @(minVal), @"min");
    SpecSetProperty(sp, @(maxVal), @"max");
    SpecSetProperty(sp, @(defVal), @"default");
    SpecSetProperty(sp, @YES, @"showValue");
    return sp;
}

static id MakeSwitchSpecifier(NSString *ident, NSString *title, NSString *key, BOOL defVal)
{
    Class specCls = objc_getClass("PSSpecifier");
    if (!specCls) return nil;
    id target = [SDAmbientPrefsTarget sharedTarget];
    id sp = ((id (*)(Class, SEL, id, id, SEL, SEL, Class, long, BOOL))objc_msgSend)(
        specCls,
        @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
        title,
        target,
        @selector(setAmbientPref:specifier:),
        @selector(getAmbientPrefForSpecifier:),
        Nil,
        kSDSwitchCell,
        NO);
    if (!sp) return nil;
    SpecSetProperty(sp, ident, @"id");
    SpecSetProperty(sp, key, @"key");
    SpecSetProperty(sp, kPrefsDomain, @"defaults");
    SpecSetProperty(sp, @(defVal), @"default");
    return sp;
}

static id MakeLiveLuxSpecifier(void)
{
    Class specCls = objc_getClass("PSSpecifier");
    if (!specCls) return nil;
    id target = [SDAmbientPrefsTarget sharedTarget];
    id sp = ((id (*)(Class, SEL, id, id, SEL, SEL, Class, long, BOOL))objc_msgSend)(
        specCls,
        @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
        SDLoc(@"当前环境光", @"Current Ambient Light", @"Текущая освещенность"),
        target,
        NULL,
        @selector(getLiveLuxForSpecifier:),
        Nil,
        kSDTitleValueCell,
        NO);
    if (!sp) return nil;
    SpecSetProperty(sp, @"SD_AMB_LUX", @"id");
    return sp;
}

static const void *kAmbientSpecsAssocKey = &kAmbientSpecsAssocKey;

// 顶部增加实时光照行，每个滑块单独成组：标题明确标出选项名，组脚清晰解释作用；
// 亮度阈值聚焦低照度区间（0–100 lux），方便精细微调。
static NSArray *AmbientSpecifiersForController(id controller)
{
    NSArray *cached = objc_getAssociatedObject(controller, kAmbientSpecsAssocKey);
    if (cached) return cached;

    NSMutableArray *arr = [NSMutableArray array];
    void (^add)(id) = ^(id sp) { if (sp) [arr addObject:sp]; };

    add(MakeGroupSpecifier(@"SD_AMB_GRP_LUX", @"", nil));
    add(MakeLiveLuxSpecifier());

    add(MakeGroupSpecifier(
        @"SD_AMB_GRP_UP",
        SDLoc(@"浅色阈值（lux）", @"Light Threshold (lux)", @"Порог светлого (лк)"),
        SDLoc(@"环境光达到或高于此亮度时切换为浅色外观。应高于深色阈值，两者之间的差值为防闪烁缓冲。",
              @"Switches to Light appearance when ambient light reaches or exceeds this level. Should be higher than the Dark threshold to prevent flickering.",
              @"Переключает на светлое оформление, когда освещенность достигает или превышает это значение. Должно быть выше порога темного, чтобы избежать мерцания.")));
    add(MakeSliderSpecifier(@"SD_AMB_UP", @"upLux", 1, 100, 25));

    add(MakeGroupSpecifier(
        @"SD_AMB_GRP_DOWN",
        SDLoc(@"深色阈值（lux）", @"Dark Threshold (lux)", @"Порог темного (лк)"),
        SDLoc(@"环境光低于或等于此亮度时切换为深色外观。数值越小越暗才切换（暗室约 0–10，室内灯光约 15–50）。",
              @"Switches to Dark appearance when ambient light falls to or below this level. Lower values require darker environments (dark room ~0–10, indoor lighting ~15–50).",
              @"Переключает на темное оформление, когда освещенность падает до этого значения или ниже. Чем меньше значение, тем темнее должно быть (темная комната ~0–10, в помещении ~15–50).")));
    add(MakeSliderSpecifier(@"SD_AMB_DOWN", @"downLux", 0, 100, 10));

    add(MakeGroupSpecifier(
        @"SD_AMB_GRP_DELAY",
        SDLoc(@"切换延迟（秒）", @"Switch Delay (sec)", @"Задержка переключения (сек)"),
        SDLoc(@"光线越过阈值后需持续保持该秒数才执行切换，防止短暂遮挡传感器误触发（0 秒为立即切换）。",
              @"Ambient light must stay past the threshold for this duration before switching, preventing accidental triggers from brief shadows (0 = instant).",
              @"Освещенность должна оставаться за порогом в течение этого времени перед переключением, чтобы избежать ложных срабатываний (0 = мгновенно).")));
    add(MakeSliderSpecifier(@"SD_AMB_DELAY", @"switchDelay", 0, 15, 2));

    add(MakeGroupSpecifier(
        @"SD_AMB_GRP_INTERVAL",
        SDLoc(@"传感器采样间隔（秒）", @"Sampling Interval (sec)", @"Интервал опроса датчика (сек)"),
        SDLoc(@"环境光传感器的检测周期。数值越小响应越快，数值越大越省电。",
              @"How often the ambient light sensor is polled. Shorter intervals respond faster; longer intervals save battery.",
              @"Частота опроса датчика освещенности. Меньший интервал ускоряет отклик, больший экономит заряд.")));
    add(MakeSliderSpecifier(@"SD_AMB_INTERVAL", @"interval", 1, 15, 3));

    add(MakeGroupSpecifier(
        @"SD_AMB_GRP_BEHAVIOR",
        SDLoc(@"手动切换", @"Manual Override", @"Ручное переключение"),
        SDLoc(@"在控制中心或设置中手动切换深浅色后，暂时停止环境光自动切换，下次锁屏解锁后自动恢复。",
              @"Pauses automatic ambient switching when you manually change appearance in Control Center or Settings, resuming after the next unlock.",
              @"Приостанавливает автоматическую смену при ручном переключении в Пункте управления или Настройках и возобновляет после разблокировки.")));
    add(MakeSwitchSpecifier(
        @"SD_AMB_PAUSE",
        SDLoc(@"手动切换后暂停自动", @"Pause After Manual Switch", @"Пауза после ручной смены"),
        @"pauseOnManual",
        YES));

    NSArray *out = [arr copy];
    objc_setAssociatedObject(controller, kAmbientSpecsAssocKey, out, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return out;
}

static void SetAmbientSpecifiersVisible(id controller, BOOL show, BOOL animated)
{
    NSArray *specs = AmbientSpecifiersForController(controller);
    if (!specs.count) return;

    BOOL isShown = (IndexOfSpec(controller, specs.firstObject) != NSNotFound);
    if (show) {
        StartLiveLuxMonitor(controller);
    } else {
        StopLiveLuxMonitor();
    }
    if (show == isShown) return;

    if (show) {
        if ([controller respondsToSelector:@selector(insertContiguousSpecifiers:afterSpecifierID:animated:)] &&
            SpecForID(controller, kOurSpecID)) {
            ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(
                controller, @selector(insertContiguousSpecifiers:afterSpecifierID:animated:),
                specs, kOurSpecID, animated);
        } else if ([controller respondsToSelector:@selector(addSpecifiersFromArray:animated:)]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
                controller, @selector(addSpecifiersFromArray:animated:), specs, animated);
        }
        RefreshLiveLuxCellOnMain();
    } else {
        if ([controller respondsToSelector:@selector(removeContiguousSpecifiers:animated:)]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
                controller, @selector(removeContiguousSpecifiers:animated:), specs, animated);
        }
    }
}

static void SyncRadioGroupCheckedSpecifier(id controller, id checkedSpec)
{
    id radioGroup = SpecForID(controller, @"SCHEDULE_GROUP");
    if (radioGroup && checkedSpec) {
        SpecSetProperty(radioGroup, checkedSpec, kRadioCheckedKey);
    }
}

static void UpdateVisibleRadioCheckmarks(id controller, UITableView *tv, NSString *checkedID)
{
    if (!tv) return;
    NSArray<NSString *> *ids = @[@"FROM_SUNSET_TO_SUNRISE", @"SCHEDULE", kOurSpecID];
    for (NSString *ident in ids) {
        id sp = SpecForID(controller, ident);
        NSIndexPath *ip = IndexPathForSpec(controller, sp);
        if (!ip) continue;
        UITableViewCell *cell = [tv cellForRowAtIndexPath:ip];
        if (!cell) continue;
        cell.accessoryType = [ident isEqualToString:checkedID]
            ? UITableViewCellAccessoryCheckmark
            : UITableViewCellAccessoryNone;
    }
}

#pragma mark - DBSDeviceAppearanceScheduleController hooks（选项页）

static IMP o_loadSpecs, o_schedSpecifiers, o_schedViewWillAppear, o_schedViewWillDisappear, o_didSelect, o_cellForRow;

// 必须返回 NSMutableArray（DBSDeviceAppearanceScheduleController 随后会 addObjectsFromArray:）
static id H_loadSpecs(id self, SEL _cmd, id name, id target)
{
    id r = ((id (*)(id, SEL, id, id))o_loadSpecs)(self, _cmd, name, target);
    @try {
        const char *cn = object_getClassName(self);
        if (!cn || !strstr(cn, "DeviceAppearanceSchedule")) return r;
        if (![r isKindOfClass:[NSArray class]] || [(NSArray *)r count] == 0) return r;

        NSMutableArray *m = [r isKindOfClass:[NSMutableArray class]]
            ? (NSMutableArray *)r
            : [(NSArray *)r mutableCopy];

        for (id sp in m) {
            if ([SpecIdent(sp) isEqualToString:kOurSpecID]) return m;
        }

        id template = nil;
        NSUInteger insertAt = NSNotFound;
        for (NSUInteger i = 0; i < m.count; i++) {
            NSString *ident = SpecIdent(m[i]);
            if ([ident isEqualToString:@"SCHEDULE"]) {
                template = m[i];
                insertAt = i + 1;
                break;
            }
        }
        if (!template) {
            for (NSUInteger i = 0; i < m.count; i++) {
                NSString *ident = SpecIdent(m[i]);
                if ([ident isEqualToString:@"FROM_SUNSET_TO_SUNRISE"]) {
                    template = m[i];
                    insertAt = i + 1;
                    break;
                }
            }
        }
        if (!template || insertAt == NSNotFound) return m;

        Class specCls = objc_getClass("PSSpecifier");
        if (!specCls) return m;
        id ours = ((id (*)(Class, SEL, id, id, SEL, SEL, Class, long, BOOL))objc_msgSend)(
            specCls,
            @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
            SDTitleAmbient(), target ?: self, NULL, NULL, Nil, SpecCellType(template), NO);
        if (!ours) return m;
        SpecSetProperty(ours, kOurSpecID, @"id");

        [m insertObject:ours atIndex:insertAt];
        PingFmt("st-loadspecs-added?at=%lu&n=%lu", (unsigned long)insertAt, (unsigned long)m.count);
        return m;
    } @catch (NSException *e) {
        PingFmt("st-loadspecs-exc?n=%s", e.name.UTF8String ?: "?");
        return r;
    }
}

static NSArray *H_schedSpecifiers(id self, SEL _cmd)
{
    NSArray *r = ((NSArray *(*)(id, SEL))o_schedSpecifiers)(self, _cmd);
    if (ReadScheduleMode() == 3) {
        id ours = nil, radioGroup = nil;
        for (id sp in r) {
            NSString *ident = SpecIdent(sp);
            if ([ident isEqualToString:kOurSpecID]) ours = sp;
            else if ([ident isEqualToString:@"SCHEDULE_GROUP"]) radioGroup = sp;
        }
        if (radioGroup && ours) {
            SpecSetProperty(radioGroup, ours, kRadioCheckedKey);
        }
    }
    return r;
}

static void H_schedViewWillAppear(id self, SEL _cmd, BOOL animated)
{
    ((void (*)(id, SEL, BOOL))o_schedViewWillAppear)(self, _cmd, animated);
    if (ReadScheduleMode() == 3) {
        id ours = SpecForID(self, kOurSpecID);
        SyncRadioGroupCheckedSpecifier(self, ours);
        if ([self respondsToSelector:@selector(_showingScheduleSpecifiers)] &&
            [self respondsToSelector:@selector(showScheduleSpecifiers:animated:)]) {
            BOOL showing = ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(_showingScheduleSpecifiers));
            if (showing) {
                ((void (*)(id, SEL, BOOL, BOOL))objc_msgSend)(
                    self, @selector(showScheduleSpecifiers:animated:), NO, NO);
            }
        }
        SetAmbientSpecifiersVisible(self, YES, NO);
    } else {
        SetAmbientSpecifiersVisible(self, NO, NO);
    }
}

static void H_schedViewWillDisappear(id self, SEL _cmd, BOOL animated)
{
    StopLiveLuxMonitor();
    if (o_schedViewWillDisappear) {
        ((void (*)(id, SEL, BOOL))o_schedViewWillDisappear)(self, _cmd, animated);
    } else {
        static IMP superImp;
        if (!superImp) superImp = SuperIMPFor(objc_getClass("DBSDeviceAppearanceScheduleController"), _cmd);
        if (superImp) ((void (*)(id, SEL, BOOL))superImp)(self, _cmd, animated);
    }
}

static UITableViewCell *H_cellForRow(id self, SEL _cmd, id tv, id ip)
{
    id sp = SpecAtIndexPath(self, ip);
    NSString *ident = SpecIdent(sp);

    // 我们自己的环境光配置 cell 直接交由父类 PSListController 渲染，
    // 绕过 DBSDeviceAppearanceScheduleController 针对时间 picker 的 override，彻底杜绝越界/误转崩溃。
    if (IsAmbientConfigID(ident)) {
        static IMP superImp;
        if (!superImp) superImp = SuperIMPFor(objc_getClass("DBSDeviceAppearanceScheduleController"), _cmd);
        return superImp
            ? ((UITableViewCell *(*)(id, SEL, id, id))superImp)(self, _cmd, tv, ip)
            : nil;
    }

    UITableViewCell *cell;
    if (o_cellForRow) {
        cell = ((UITableViewCell *(*)(id, SEL, id, id))o_cellForRow)(self, _cmd, tv, ip);
    } else {
        static IMP superImp;
        if (!superImp) superImp = SuperIMPFor(objc_getClass("DBSDeviceAppearanceScheduleController"), _cmd);
        cell = superImp
            ? ((UITableViewCell *(*)(id, SEL, id, id))superImp)(self, _cmd, tv, ip)
            : nil;
    }
    if (!cell || !IsRadioItemID(ident)) return cell;

    int mode = ReadScheduleMode();
    if (mode == 3) {
        cell.accessoryType = [ident isEqualToString:kOurSpecID]
            ? UITableViewCellAccessoryCheckmark
            : UITableViewCellAccessoryNone;
    } else if ([ident isEqualToString:kOurSpecID]) {
        cell.accessoryType = UITableViewCellAccessoryNone;
    }
    return cell;
}

static void H_didSelect(id self, SEL _cmd, id tv, id ip)
{
    id sp = SpecAtIndexPath(self, ip);
    NSString *ident = SpecIdent(sp);

    // 我们插入的滑块/开关行不透传给系统调度逻辑
    if (IsAmbientConfigID(ident)) {
        [(UITableView *)tv deselectRowAtIndexPath:ip animated:YES];
        return;
    }

    if ([ident isEqualToString:kOurSpecID]) {
        [(UITableView *)tv deselectRowAtIndexPath:ip animated:YES];

        WriteKey(@"enabled", @1);
        WriteKey(@"automaticOn", @1);
        WriteScheduleMode(3);

        // 收起自定义时间段（若展开），再丝滑展开环境光设置组
        if ([self respondsToSelector:@selector(_showingScheduleSpecifiers)] &&
            [self respondsToSelector:@selector(showScheduleSpecifiers:animated:)]) {
            BOOL showing = ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(_showingScheduleSpecifiers));
            if (showing) {
                ((void (*)(id, SEL, BOOL, BOOL))objc_msgSend)(
                    self, @selector(showScheduleSpecifiers:animated:), NO, YES);
            }
        }

        SyncRadioGroupCheckedSpecifier(self, sp);
        UpdateVisibleRadioCheckmarks(self, (UITableView *)tv, kOurSpecID);
        SetAmbientSpecifiersVisible(self, YES, YES);
        Ping("st-tap-ours");
        return;
    }

    BOOL isSunset = [ident isEqualToString:@"FROM_SUNSET_TO_SUNRISE"];
    BOOL isCustom = [ident isEqualToString:@"SCHEDULE"];
    BOOL wasAmbient = (ReadScheduleMode() == 3);

    if (isSunset || isCustom) {
        // 先收起环境光设置组，再交回系统处理（含展开自定义时间组）
        SetAmbientSpecifiersVisible(self, NO, YES);
        WriteScheduleMode(isSunset ? 1 : 2);
        if (wasAmbient) {
            SyncRadioGroupCheckedSpecifier(self, sp);
        }
        PingFmt("st-tap-sys?id=%s", isSunset ? "sunset" : "custom");
    }

    ((void (*)(id, SEL, id, id))o_didSelect)(self, _cmd, tv, ip);

    if ((isSunset || isCustom) && wasAmbient) {
        UpdateVisibleRadioCheckmarks(self, (UITableView *)tv, ident);
    }
}

static void HookScheduleController(void)
{
    static int state;
    if (state) return;
    Class c = objc_getClass("DBSDeviceAppearanceScheduleController");
    if (!c) return;

    if (class_getInstanceMethod(c, @selector(specifiers)))
        MSHookMessageEx(c, @selector(specifiers), (IMP)H_schedSpecifiers, &o_schedSpecifiers);
    if (class_getInstanceMethod(c, @selector(viewWillAppear:)))
        MSHookMessageEx(c, @selector(viewWillAppear:), (IMP)H_schedViewWillAppear, &o_schedViewWillAppear);
    if (class_getInstanceMethod(c, @selector(viewWillDisappear:)))
        MSHookMessageEx(c, @selector(viewWillDisappear:), (IMP)H_schedViewWillDisappear, &o_schedViewWillDisappear);
    else
        class_addMethod(c, @selector(viewWillDisappear:), (IMP)H_schedViewWillDisappear, "v@:B");
    if (class_getInstanceMethod(c, @selector(tableView:didSelectRowAtIndexPath:)))
        MSHookMessageEx(c, @selector(tableView:didSelectRowAtIndexPath:), (IMP)H_didSelect, &o_didSelect);

    BOOL hasCell = class_getInstanceMethod(c, @selector(tableView:cellForRowAtIndexPath:)) != NULL;
    if (hasCell)
        MSHookMessageEx(c, @selector(tableView:cellForRowAtIndexPath:), (IMP)H_cellForRow, &o_cellForRow);
    else
        class_addMethod(c, @selector(tableView:cellForRowAtIndexPath:), (IMP)H_cellForRow, "@@:@@");

    Class psl = objc_getClass("PSListController");
    if (psl && class_getInstanceMethod(psl, @selector(loadSpecifiersFromPlistName:target:)))
        MSHookMessageEx(psl, @selector(loadSpecifiersFromPlistName:target:), (IMP)H_loadSpecs, &o_loadSpecs);

    state = 1;
    PingFmt("st-sched-hooked?cell=%d&ls=%d", hasCell, o_loadSpecs != NULL);
}

#pragma mark - DBSSettingsController hooks（“显示与亮度”主页）

static IMP o_setAuto, o_getAuto, o_schedStr, o_displayVWA;

static void HandleAutoSet(BOOL on, int prevMode)
{
    WriteKey(@"automaticOn", @(on ? 1 : 0));
    if (!on) {
        WriteKey(@"enabled", @0);
        WriteScheduleMode(0);
    } else {
        PostPrefsChanged();
    }
    PingFmt("st-auto-set?on=%d&prev=%d", on, prevMode);
}

static void MirrorAutoGet(BOOL on)
{
    static int last = -1;
    if (last != (int)on) {
        last = (int)on;
        WriteKey(@"automaticOn", @(on ? 1 : 0));
    }
}

static void H_setAuto_Obj(id self, SEL _cmd, id val, id spec)
{
    BOOL on = [val boolValue];
    int prevMode = ReadScheduleMode();
    HandleAutoSet(on, prevMode);
    ((void (*)(id, SEL, id, id))o_setAuto)(self, _cmd, val, spec);
}

static void H_setAuto_Bool(id self, SEL _cmd, BOOL on, id spec)
{
    int prevMode = ReadScheduleMode();
    HandleAutoSet(on, prevMode);
    ((void (*)(id, SEL, BOOL, id))o_setAuto)(self, _cmd, on, spec);
}

static id H_getAuto_Obj(id self, SEL _cmd, id spec)
{
    id v = ((id (*)(id, SEL, id))o_getAuto)(self, _cmd, spec);
    MirrorAutoGet([v boolValue]);
    return v;
}

static BOOL H_getAuto_Bool(id self, SEL _cmd, id spec)
{
    BOOL v = ((BOOL (*)(id, SEL, id))o_getAuto)(self, _cmd, spec);
    MirrorAutoGet(v);
    return v;
}

static id H_schedStr(id self, SEL _cmd)
{
    if (ReadScheduleMode() == 3) return SDTitleAmbient();
    return ((id (*)(id, SEL))o_schedStr)(self, _cmd);
}

static void H_displayVWA(id self, SEL _cmd, BOOL animated)
{
    ((void (*)(id, SEL, BOOL))o_displayVWA)(self, _cmd, animated);
    if ([self respondsToSelector:@selector(_deviceAppearanceScheduleSpecifier)] &&
        [self respondsToSelector:@selector(reloadSpecifier:animated:)]) {
        id schedSpec = ((id (*)(id, SEL))objc_msgSend)(self, @selector(_deviceAppearanceScheduleSpecifier));
        if (schedSpec && IndexOfSpec(self, schedSpec) != NSNotFound) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(self, @selector(reloadSpecifier:animated:), schedSpec, NO);
        }
    }
}

static BOOL ArgTypeIsObject(Method m, unsigned int idx)
{
    if (!m) return YES;
    char buf[32] = {0};
    method_getArgumentType(m, idx, buf, sizeof(buf));
    return buf[0] == '@';
}

static BOOL ReturnTypeIsObject(Method m)
{
    if (!m) return YES;
    char buf[32] = {0};
    method_getReturnType(m, buf, sizeof(buf));
    return buf[0] == '@';
}

static void HookDisplayController(void)
{
    static int state;
    if (state) return;
    Class c = objc_getClass("DBSSettingsController");
    if (!c) return;

    SEL s = @selector(setAutomaticAppearanceEnabled:forSpecifier:);
    SEL g = @selector(getAutomaticAppearanceEnabledForSpecifier:);
    Method ms = class_getInstanceMethod(c, s);
    Method mg = class_getInstanceMethod(c, g);

    BOOL setIsObj = ArgTypeIsObject(ms, 2);
    BOOL getIsObj = ReturnTypeIsObject(mg);

    if (ms) MSHookMessageEx(c, s, setIsObj ? (IMP)H_setAuto_Obj : (IMP)H_setAuto_Bool, &o_setAuto);
    if (mg) MSHookMessageEx(c, g, getIsObj ? (IMP)H_getAuto_Obj : (IMP)H_getAuto_Bool, &o_getAuto);

    SEL ss = @selector(_deviceAppearanceScheduleString);
    if (class_getInstanceMethod(c, ss))
        MSHookMessageEx(c, ss, (IMP)H_schedStr, &o_schedStr);

    SEL vwa = @selector(viewWillAppear:);
    if (class_getInstanceMethod(c, vwa))
        MSHookMessageEx(c, vwa, (IMP)H_displayVWA, &o_displayVWA);

    state = 1;
    PingFmt("st-display-hooked?ss=%d&so=%d&go=%d", o_schedStr != NULL, setIsObj, getIsObj);
}

%hook UIViewController
- (void)viewDidAppear:(BOOL)animated
{
    %orig;
#if SD_DIAG
    const char *cn = object_getClassName(self);
    if (cn && (strcmp(cn, "DBSSettingsController") == 0 ||
               strcmp(cn, "DBSDeviceAppearanceScheduleController") == 0)) {
        PingFmt("st-vc?c=%s&m=%d", cn, ReadScheduleMode());
    }
#endif
}
%end

%ctor
{
#if SD_DIAG
    Ping("st-loaded?ver=26");
#endif
    HookScheduleController();
    HookDisplayController();

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_global_queue(0, 0));
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW,
                              (uint64_t)(1.5 * NSEC_PER_SEC), (uint64_t)(0.3 * NSEC_PER_SEC));
    __block int ticks = 0;
    dispatch_source_set_event_handler(timer, ^{
        HookScheduleController();
        HookDisplayController();
        if ((o_loadSpecs && o_schedStr) || ++ticks > 200) {
            dispatch_source_cancel(timer);
        }
    });
    dispatch_resume(timer);

    %init;
}

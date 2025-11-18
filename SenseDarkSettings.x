#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <substrate.h>
#include <string.h>
#include <sys/time.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

// SenseDark Settings 探针 v7（0.1.0-10）
// 已确认事实（SB 侧 dump）：选项页控制器 = DBSDeviceAppearanceScheduleController，
//   PSListController 子类，自有方法含 specifiers / tableView:didSelectRowAtIndexPath: /
//   _radioGroup / _styleMode / set_styleMode: / showScheduleSpecifiers:animated:
// v4-v6 教训：hook 基类 specifiers 会被子类 override 绕过（不是 PF 架构问题）；
//   框架懒加载 → Logos %init 时类可能还没进进程 → 手动 MSHookMessageEx 延迟挂；
//   SDDiag 同步 connect 卡死主线程 → 所有日志 IO 异步化
// 日志通道：CFPreferences 域 com.nx.sensedark.debug（cfprefsd 代写，沙盒免疫）
//   读法：/var/mobile/Library/Preferences/com.nx.sensedark.debug.plist，key 前缀 st-

#pragma mark - 异步日志（后台串行队列攒批，绝不卡调用线程）

static dispatch_queue_t gLogQ;
static NSMutableDictionary<NSString *, NSString *> *gLogBuf;

static void LogFlush(void)
{
    if (gLogBuf.count == 0) return;
    [gLogBuf enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) {
        CFPreferencesSetValue((__bridge CFStringRef)k, (__bridge CFStringRef)v,
                              CFSTR("com.nx.sensedark.debug"),
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    }];
    CFPreferencesAppSynchronize(CFSTR("com.nx.sensedark.debug"));
    [gLogBuf removeAllObjects];
}

static void Ping(const char *tag)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gLogQ = dispatch_queue_create("nx.sensedark.log", DISPATCH_QUEUE_SERIAL);
        gLogBuf = [NSMutableDictionary new];
        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gLogQ);
        dispatch_source_set_timer(t, DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC, NSEC_PER_SEC);
        dispatch_source_set_event_handler(t, ^{ LogFlush(); });
        dispatch_resume(t);
    });

    static int seq;
    char key[340], val[24];
    snprintf(key, sizeof(key), "st-%06d %s", __sync_fetch_and_add(&seq, 1) + 1, tag);
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmv;
    localtime_r(&tv.tv_sec, &tmv);
    strftime(val, sizeof(val), "%H:%M:%S", &tmv);
    NSString *keyStr = @(key), *valStr = @(val);
    dispatch_async(gLogQ, ^{
        gLogBuf[keyStr] = valStr;
        if (gLogBuf.count >= 40) LogFlush();
    });
}

static void PingFmt(const char *fmt, ...)
{
    char tag[256];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(tag, sizeof(tag), fmt, ap);
    va_end(ap);
    Ping(tag);
}

#pragma mark - 类表轮询（framework 懒加载后自动 dump + 延迟挂 hook）

static void DumpNewClasses(void)
{
    static NSMutableSet<NSString *> *seen;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ seen = [NSMutableSet new]; });

    unsigned int n = 0;
    Class *classes = objc_copyClassList(&n);
    if (!classes) return;
    for (unsigned int i = 0; i < n; i++) {
        const char *cname = class_getName(classes[i]);
        if (strncmp(cname, "DBS", 3) != 0 && !strstr(cname, "DeviceAppearance")) continue;

        NSString *key = @(cname);
        @synchronized (seen) {
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
        }

        Class sup = class_getSuperclass(classes[i]);
        PingFmt("st-cls?c=%s&super=%s", cname, sup ? class_getName(sup) : "-");
        unsigned int m = 0;
        Method *ms = class_copyMethodList(classes[i], &m);
        for (unsigned int j = 0; j < m && j < 48; j++)
            PingFmt("st-m?c=%s&m=%s", cname, sel_getName(method_getName(ms[j])));
        if (ms) free(ms);
    }
    free(classes);
}

#pragma mark - DBSDeviceAppearanceScheduleController 定向 hook（手动挂，等类出现）

static IMP o_specifiers, o_didSelect, o_setStyleMode, o_readPref, o_setPref, o_showSched;

static NSArray *H_specifiers(id self, SEL _cmd)
{
    NSArray *r = ((NSArray *(*)(id, SEL))o_specifiers)(self, _cmd);
    if (!r) return r;
    PingFmt("st-specs?n=%lu", (unsigned long)r.count);
    NSUInteger i = 0;
    for (id sp in r) {
        if (i++ > 24) break;
        NSString *d = [sp description];
        if (d.length > 110) d = [d substringToIndex:110];
        PingFmt("st-spec?d=%s", d.UTF8String ?: "?");
    }
    return r;
}

static void H_didSelect(id self, SEL _cmd, id tv, id ip)
{
    PingFmt("st-tap?row=%ld&sec=%ld", (long)[ip row], (long)[ip section]);
    ((void (*)(id, SEL, id, id))o_didSelect)(self, _cmd, tv, ip);
}

static void H_setStyleMode(id self, SEL _cmd, id m)
{
    PingFmt("st-setstyle?cls=%s", m ? object_getClassName(m) : "nil");
    ((void (*)(id, SEL, id))o_setStyleMode)(self, _cmd, m);
}

static id H_readPref(id self, SEL _cmd, id spec)
{
    id v = ((id (*)(id, SEL, id))o_readPref)(self, _cmd, spec);
    NSString *d = [NSString stringWithFormat:@"%@=>%@", [spec name], v ?: (id)@"nil"];
    if (d.length > 110) d = [d substringToIndex:110];
    PingFmt("st-readpref?d=%s", d.UTF8String ?: "?");
    return v;
}

static void H_setPref(id self, SEL _cmd, id v, id spec)
{
    NSString *d = [NSString stringWithFormat:@"%@<=%@", [spec name], v ?: (id)@"nil"];
    if (d.length > 110) d = [d substringToIndex:110];
    PingFmt("st-setpref?d=%s", d.UTF8String ?: "?");
    ((void (*)(id, SEL, id, id))o_setPref)(self, _cmd, v, spec);
}

static void H_showSched(id self, SEL _cmd, BOOL b, BOOL a)
{
    PingFmt("st-showsched?b=%d&a=%d", b, a);
    ((void (*)(id, SEL, BOOL, BOOL))o_showSched)(self, _cmd, b, a);
}

static void HookDBSClass(void)
{
    static int state; // 0=未试 1=已挂 2=类没有 readPreferenceValue: 跳过该挂
    if (state) return;
    Class c = objc_getClass("DBSDeviceAppearanceScheduleController");
    if (!c) return;

    MSHookMessageEx(c, @selector(specifiers), (IMP)H_specifiers, &o_specifiers);
    MSHookMessageEx(c, @selector(tableView:didSelectRowAtIndexPath:), (IMP)H_didSelect, &o_didSelect);
    MSHookMessageEx(c, @selector(set_styleMode:), (IMP)H_setStyleMode, &o_setStyleMode);
    MSHookMessageEx(c, @selector(showScheduleSpecifiers:animated:), (IMP)H_showSched, &o_showSched);
    if (class_getInstanceMethod(c, @selector(readPreferenceValue:)))
        MSHookMessageEx(c, @selector(readPreferenceValue:), (IMP)H_readPref, &o_readPref);
    if (class_getInstanceMethod(c, @selector(setPreferenceValue:forSpecifier:)))
        MSHookMessageEx(c, @selector(setPreferenceValue:forSpecifier:), (IMP)H_setPref, &o_setPref);
    state = 1;
    Ping("st-dbshooked");
}

// 页面控制器真名兜底（hook 基类会被 override 绕过，只当存在性信号用）
%hook UIViewController
- (void)viewDidAppear:(BOOL)animated
{
    %orig;
    const char *cn = object_getClassName(self);
    if (strncmp(cn, "DBS", 3) == 0 || strstr(cn, "Schedule") || strstr(cn, "DeviceAppearance"))
        PingFmt("st-vc?c=%s", cn);
}
%end

%ctor
{
    Ping("st-loaded?ver=7");
    HookDBSClass();
    DumpNewClasses();

    // 轮询：framework 懒加载后 dump 类表 + 挂 DBS hook（约 10 分钟自停）
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                   dispatch_get_global_queue(0, 0));
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW,
                              (uint64_t)(1.5 * NSEC_PER_SEC), (uint64_t)(0.3 * NSEC_PER_SEC));
    __block int ticks = 0;
    dispatch_source_set_event_handler(timer, ^{
        HookDBSClass();
        DumpNewClasses();
        if (++ticks > 400) dispatch_suspend(timer);
    });
    dispatch_resume(timer);

    %init;
}

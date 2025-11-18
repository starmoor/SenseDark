#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#include <string.h>
#include <sys/time.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

#define SD_DIAG 0 // 诊断开关：1=CFPreferences 日志（st- 前缀）+类表轮询全开；0=零开销

// SenseDark Settings 侧正式功能（0.1.0-12）
// 已实证（探针 v7）："选项"页 = DBSDeviceAppearanceScheduleController（PSListController 子类，
//   push 页），specifiers 7 项：footer 组 / SCHEDULE_GROUP(radio,第1节) / 日落到日出(row0) /
//   自定义时段(row1) / TIME_GROUP / 浅色 / 深色；radio 选中由控制器 didSelect 自管，
//   readPreferenceValue: 不参与；显示与亮度主页 = DBSSettingsController（自动开关 get/set 所在）。
// 做法：specifiers 里 SCHEDULE 项后插第三行"根据环境光（SenseDark）"；didSelect 拦截选择；
//   cellForRow 包装管勾选；选择状态存 com.nx.sensedark 的 scheduleMode（0=无/1=日落/2=自定义/3=环境光），
//   SB 侧同域读取；自动开关镜像 automaticOn，关闭时清 scheduleMode。

#pragma mark - 异步日志（CFPreferences 域 com.nx.sensedark.debug，key 前缀 st-）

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
    if (!SD_DIAG) return; // 常量分支编译期消除；运行零开销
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
    static char launchTag[16];
    static dispatch_once_t lt;
    dispatch_once(&lt, ^{
        time_t now = time(NULL);
        struct tm tmv;
        localtime_r(&now, &tmv);
        strftime(launchTag, sizeof(launchTag), "%H%M%S", &tmv);
    });

    char key[340], val[24];
    snprintf(key, sizeof(key), "st-%s-%06d %s", launchTag, __sync_fetch_and_add(&seq, 1) + 1, tag);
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

#pragma mark - 状态读写（com.nx.sensedark 域；SB 侧 LoadPrefs 读同域文件）

static void PostPrefsChanged(void)
{
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.nx.sensedark.prefschanged"),
                                         NULL, NULL, TRUE);
}

static int ReadScheduleMode(void)
{
    CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("scheduleMode"), CFSTR("com.nx.sensedark"));
    int m = v ? [(__bridge NSNumber *)v intValue] : 0;
    if (v) CFRelease(v);
    return m;
}

static void WriteKey(NSString *key, NSNumber *value)
{
    CFPreferencesSetValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value,
                          CFSTR("com.nx.sensedark"), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    CFPreferencesAppSynchronize(CFSTR("com.nx.sensedark"));
}

static void WriteScheduleMode(int mode)
{
    WriteKey(@"scheduleMode", @(mode));
    PostPrefsChanged();
    PingFmt("st-mode-set?m=%d", mode);
}

#pragma mark - PSSpecifier 辅助（无头文件，全 msgSend/反射）

static NSString *SpecIdent(id sp)
{
    if ([sp respondsToSelector:@selector(identifier)]) return [sp identifier];
    return [sp propertyForKey:@"id"];
}

static NSString *SpecName(id sp)
{
    return [sp respondsToSelector:@selector(name)] ? [sp name] : @"";
}

static long SpecCellType(id sp)
{
    if ([sp respondsToSelector:@selector(cellType)])
        return ((long (*)(id, SEL))objc_msgSend)(sp, @selector(cellType));
    return -1;
}

static IMP SuperIMPFor(Class c, SEL sel)
{
    for (Class s = class_getSuperclass(c); s; s = class_getSuperclass(s)) {
        Method m = class_getInstanceMethod(s, sel);
        if (m) return method_getImplementation(m);
    }
    return NULL;
}

#pragma mark - 选项页布局（从 specifiers 数组动态推导 radio 节号/行号）

static NSInteger sRadioSection = -1; // radio 组节号
static NSInteger sOurRow = -1;       // 我们那一行的行号（radio 组内）

static void RecomputeLayout(NSArray *specs)
{
    sRadioSection = -1;
    sOurRow = -1;
    if (![specs count]) return;

    // items[0] 必是组（footer），拿它的 cellType 当"组类型"锚点
    long groupType = SpecCellType(specs[0]);
    NSInteger groupCount = 0, itemIdx = -1, scheduleIdx = -1;
    BOOL inRadio = NO;
    for (id sp in specs) {
        if (SpecCellType(sp) == groupType) { // 组
            if (inRadio) break; // radio 之后第一个组（TIME_GROUP）→ 收工
            if ([SpecIdent(sp) isEqualToString:@"SCHEDULE_GROUP"]) {
                inRadio = YES;
                sRadioSection = groupCount;
            } else {
                groupCount++;
            }
            continue;
        }
        if (inRadio) {
            itemIdx++;
            if ([SpecIdent(sp) isEqualToString:@"SCHEDULE"]) scheduleIdx = itemIdx;
        }
    }
    if (sRadioSection >= 0) sOurRow = (scheduleIdx >= 0) ? scheduleIdx + 1 : 2;
    if (sRadioSection < 0) { // 兜底：探针实证 radio=节1、SCHEDULE=行1 → 我们=行2
        sRadioSection = 1;
        sOurRow = 2;
    }
}

#pragma mark - DBSDeviceAppearanceScheduleController hooks

static IMP o_specifiers, o_didSelect, o_cellForRow;

static NSString *const kOurTitle = @"根据环境光（SenseDark）";

static NSArray *H_specifiers(id self, SEL _cmd)
{
    NSArray *r = ((NSArray *(*)(id, SEL))o_specifiers)(self, _cmd);
    if (![r count]) return r;

    // 幂等：已有我们那行就只重算布局
    for (id sp in r)
        if ([SpecName(sp) isEqualToString:kOurTitle]) {
            RecomputeLayout(r);
            return r;
        }

    // 找 SCHEDULE 项作模板，构造第三行（cell 类型抄它，稳）
    id template = nil;
    NSInteger insertAt = 4; // plist 结构兜底位置（footer0 组1 日落2 时段3 → 插4）
    for (NSUInteger i = 0; i < r.count; i++) {
        NSString *ident = SpecIdent(r[i]);
        if ([ident isEqualToString:@"SCHEDULE"]) {
            template = r[i];
            insertAt = i + 1;
            break;
        }
    }
    if (!template) {
        for (NSUInteger i = 0; i < r.count; i++)
            if ([SpecIdent(r[i]) isEqualToString:@"FROM_SUNSET_TO_SUNRISE"]) {
                template = r[i];
                insertAt = i + 1;
                break;
            }
    }
    if (!template) return r;

    long ct = SpecCellType(template);
    id ours = ((id (*)(Class, SEL, id, id, SEL, SEL, Class, long, BOOL))objc_msgSend)(
        objc_getClass("PSSpecifier"),
        @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
        kOurTitle, nil, NULL, NULL, Nil, ct, NO);
    if (!ours) { Ping("st-make-item-fail"); return r; }

    NSMutableArray *m = [r mutableCopy];
    [m insertObject:ours atIndex:insertAt];
    NSArray *out = [m copy];
    RecomputeLayout(out);
    PingFmt("st-item-added?at=%ld&sec=%ld&row=%ld", (long)insertAt, (long)sRadioSection, (long)sOurRow);
    return out;
}

static BOOL IsOurRow(id ip)
{
    return sOurRow >= 0 && sRadioSection >= 0 &&
           ((long(*)(id, SEL))objc_msgSend)(ip, @selector(section)) == sRadioSection &&
           ((long(*)(id, SEL))objc_msgSend)(ip, @selector(row)) == sOurRow;
}

static BOOL IsSystemRadioRow(id ip)
{
    if (sRadioSection < 0) return NO;
    long sec = ((long(*)(id, SEL))objc_msgSend)(ip, @selector(section));
    long row = ((long(*)(id, SEL))objc_msgSend)(ip, @selector(row));
    return sec == sRadioSection && (row == 0 || row == 1);
}

static void H_didSelect(id self, SEL _cmd, id tv, id ip)
{
    if (IsOurRow(ip)) {
        WriteScheduleMode(3);
        // 与选"日落到日出"同款反馈：收起时间组
        ((void (*)(id, SEL, BOOL, BOOL))objc_msgSend)(
            self, @selector(showScheduleSpecifiers:animated:), NO, YES);
        // 刷新 radio 三行的勾选（cellForRow 包装会按 scheduleMode 上勾）
        NSMutableArray *rows = [NSMutableArray new];
        for (NSInteger i = 0; i < 3; i++)
            [rows addObject:[NSIndexPath indexPathForRow:i inSection:sRadioSection]];
        [(UITableView *)tv reloadRowsAtIndexPaths:rows withRowAnimation:UITableViewRowAnimationNone];
        PingFmt("st-tap-ours");
        return; // 我们的行不走系统逻辑
    }
    if (IsSystemRadioRow(ip)) {
        // 镜像系统选择（row0=日落 1 / row1=自定义 2），让 SB 侧知道触发源换了
        long row = ((long(*)(id, SEL))objc_msgSend)(ip, @selector(row));
        WriteScheduleMode(row == 0 ? 1 : 2);
        PingFmt("st-tap-sys?row=%ld", row);
    }
    ((void (*)(id, SEL, id, id))o_didSelect)(self, _cmd, tv, ip);
    if (IsSystemRadioRow(ip) && sOurRow >= 0) {
        // 从环境光切回系统项：我们的行要去勾
        [(UITableView *)tv reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:sOurRow inSection:sRadioSection]]
                                 withRowAnimation:UITableViewRowAnimationNone];
    }
}

// 勾选管理：系统两行照旧；我们的行按 scheduleMode==3 上勾；
// scheduleMode==3 时把系统两行的勾摘掉（否则双勾）
static UITableViewCell *H_cellForRow(id self, SEL _cmd, id tv, id ip)
{
    UITableViewCell *cell;
    if (o_cellForRow) {
        cell = ((UITableViewCell *(*)(id, SEL, id, id))o_cellForRow)(self, _cmd, tv, ip);
    } else {
        static IMP superImp; // 类上原本没有该方法（继承链实现），手动调 super IMP
        if (!superImp) superImp = SuperIMPFor(objc_getClass("DBSDeviceAppearanceScheduleController"), _cmd);
        cell = superImp
            ? ((UITableViewCell *(*)(id, SEL, id, id))superImp)(self, _cmd, tv, ip)
            : nil;
    }
    if (!cell) return cell;

    long sec = ((long(*)(id, SEL))objc_msgSend)(ip, @selector(section));
    long row = ((long(*)(id, SEL))objc_msgSend)(ip, @selector(row));
    if (sec != sRadioSection || sRadioSection < 0) return cell;
    if (row < 0 || row > 2) return cell;

    int mode = ReadScheduleMode();
    if (mode == 3) {
        // 我们接管：row2 勾，系统两行去勾
        cell.accessoryType = (row == 2) ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (row == 2) {
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

static void HookScheduleController(void)
{
    static int state;
    if (state) return;
    Class c = objc_getClass("DBSDeviceAppearanceScheduleController");
    if (!c) return;

    MSHookMessageEx(c, @selector(specifiers), (IMP)H_specifiers, &o_specifiers);
    MSHookMessageEx(c, @selector(tableView:didSelectRowAtIndexPath:), (IMP)H_didSelect, &o_didSelect);
    if (class_getInstanceMethod(c, @selector(tableView:cellForRowAtIndexPath:)))
        MSHookMessageEx(c, @selector(tableView:cellForRowAtIndexPath:), (IMP)H_cellForRow, &o_cellForRow);
    else
        class_addMethod(c, @selector(tableView:cellForRowAtIndexPath:), (IMP)H_cellForRow, "@@:@@");
    state = 1;
    Ping("st-sched-hooked");
}

#pragma mark - DBSSettingsController：自动开关镜像

static IMP o_setAuto, o_getAuto;

static void H_setAuto(id self, SEL _cmd, BOOL on, id spec)
{
    ((void (*)(id, SEL, BOOL, id))o_setAuto)(self, _cmd, on, spec);
    WriteKey(@"automaticOn", @(on ? 1 : 0));
    if (!on) WriteScheduleMode(0); // 自动关了 → 环境光调度一并退场
    PostPrefsChanged();
    PingFmt("st-auto-set?on=%d", on);
}

static BOOL H_getAuto(id self, SEL _cmd, id spec)
{
    BOOL v = ((BOOL (*)(id, SEL, id))o_getAuto)(self, _cmd, spec);
    static int last = -1; // 每次渲染都会调 get，值没变就不写盘
    if (last != (int)v) {
        last = (int)v;
        WriteKey(@"automaticOn", @(v ? 1 : 0));
    }
    return v;
}

static void HookDisplayController(void)
{
    static int state;
    if (state) return;
    Class c = objc_getClass("DBSSettingsController");
    if (!c) return;
    SEL s = @selector(setAutomaticAppearanceEnabled:forSpecifier:);
    SEL g = @selector(getAutomaticAppearanceEnabledForSpecifier:);
    if (class_getInstanceMethod(c, s)) MSHookMessageEx(c, s, (IMP)H_setAuto, &o_setAuto);
    if (class_getInstanceMethod(c, g)) MSHookMessageEx(c, g, (IMP)H_getAuto, &o_getAuto);
    state = 1;
    Ping("st-display-hooked");
}

#pragma mark - 类表轮询（诊断兜底：framework 懒加载后确认类在场）

#if SD_DIAG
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
        if (strncmp(cname, "DBS", 3) != 0 || !strstr(cname, "Appearance")) continue;
        NSString *key = @(cname);
        @synchronized (seen) {
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
        }
        PingFmt("st-cls?c=%s", cname);
    }
    free(classes);
}
#endif // SD_DIAG

// 页面控制器监控（顺带让 Logos 处理本文件，%ctor 才会被生成——
// __attribute__((constructor)) 形态实测在 elleket/opainject 下不执行，原因未查）
%hook UIViewController
- (void)viewDidAppear:(BOOL)animated
{
    %orig;
    const char *cn = object_getClassName(self);
    if (strncmp(cn, "PS", 2) == 0 || strncmp(cn, "DBS", 3) == 0 ||
        strstr(cn, "Schedule") || strstr(cn, "DeviceAppearance"))
        PingFmt("st-vc?c=%s", cn);
}
%end

// ctor 入口双通道哨兵：裸 socket HTTP 直发一条（CFPreferences 之外的独立验证通道）
#if SD_DIAG
static void HttpBeacon(const char *tag)
{
    char req[256];
    snprintf(req, sizeof(req), "GET /%s HTTP/1.0\r\nHost: 192.168.2.22\r\n\r\n", tag);
    const char *copy = strdup(req);
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd >= 0) {
            struct sockaddr_in a = {0};
            a.sin_family = AF_INET;
            a.sin_port = htons(8080);
            inet_pton(AF_INET, "192.168.2.22", &a.sin_addr);
            if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0)
                write(fd, copy, strlen(copy));
            close(fd);
        }
        free((void *)copy);
    });
}
#endif // SD_DIAG

%ctor
{
#if SD_DIAG
    Ping("st-loaded?ver=14");
    HttpBeacon("st14-ctor");
#endif
    HookScheduleController(); // 实测 Settings 启动时该类已在
    HookDisplayController();

    // 懒加载兜底轮询（约 5 分钟自停；hook 装好后每 tick 只是两个静态卫兵返回）
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_global_queue(0, 0));
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW,
                              (uint64_t)(1.5 * NSEC_PER_SEC), (uint64_t)(0.3 * NSEC_PER_SEC));
    __block int ticks = 0;
    dispatch_source_set_event_handler(timer, ^{
        HookScheduleController();
        HookDisplayController();
        if (++ticks > 200) dispatch_suspend(timer);
    });
    dispatch_resume(timer);

    %init;
}

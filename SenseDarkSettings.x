#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <substrate.h>
#include <string.h>
#include <sys/time.h>
#include <unistd.h>

#define SD_DIAG 1 // 诊断开关：1=关键事件写 com.nx.sensedark.debug（st- 前缀）；0=零开销

#pragma mark - 轻量异步诊断日志（禁止在主线程同步 XPC，禁止高频轰炸 cfprefsd）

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

#pragma mark - 偏好读写（com.nx.sensedark 域；与 SpringBoard 侧共享）

static NSString *const kPrefsDomain = @"com.nx.sensedark";
static NSString *const kOurTitle = @"根据环境光";
static NSString *const kOurSpecID = @"SENSEDARK_AMBIENT";
static NSString *const kRadioCheckedKey = @"radioGroupCheckedSpecifier";

static void PostPrefsChanged(void)
{
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.nx.sensedark.prefschanged"),
                                         NULL, NULL, TRUE);
}

static int ReadScheduleMode(void)
{
    CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("scheduleMode"), (__bridge CFStringRef)kPrefsDomain);
    int m = v ? [(__bridge NSNumber *)v intValue] : 0;
    if (v) CFRelease(v);
    return m;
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

static long SpecCellType(id sp)
{
    if (sp && [sp respondsToSelector:@selector(cellType)])
        return ((long (*)(id, SEL))objc_msgSend)(sp, @selector(cellType));
    return 3; // PSListItemCell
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

static BOOL IsRadioItemID(NSString *ident)
{
    return [ident isEqualToString:@"FROM_SUNSET_TO_SUNRISE"] ||
           [ident isEqualToString:@"SCHEDULE"] ||
           [ident isEqualToString:kOurSpecID];
}

static IMP SuperIMPFor(Class c, SEL sel)
{
    for (Class s = class_getSuperclass(c); s; s = class_getSuperclass(s)) {
        Method m = class_getInstanceMethod(s, sel);
        if (m) return method_getImplementation(m);
    }
    return NULL;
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

static IMP o_loadSpecs, o_schedSpecifiers, o_schedViewWillAppear, o_didSelect, o_cellForRow;

// 关键修复：loadSpecifiersFromPlistName:target: 必须返回 NSMutableArray！
// DBSDeviceAppearanceScheduleController 的 specifiers 方法拿到后会直接调 addObjectsFromArray:
// 追加 LIGHT/DARK 时间选择器；返回不可变 NSArray (__NSFrozenArrayM) 会当场 NSInvalidArgumentException 闪退。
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
        if (!template || insertAt == NSNotFound) {
            Ping("st-loadspecs-no-template");
            return m;
        }

        Class specCls = objc_getClass("PSSpecifier");
        if (!specCls) return m;
        id ours = ((id (*)(Class, SEL, id, id, SEL, SEL, Class, long, BOOL))objc_msgSend)(
            specCls,
            @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
            kOurTitle, target ?: self, NULL, NULL, Nil, SpecCellType(template), NO);
        if (!ours) {
            Ping("st-loadspecs-make-fail");
            return m;
        }
        SpecSetProperty(ours, kOurSpecID, @"id");

        [m insertObject:ours atIndex:insertAt];
        PingFmt("st-loadspecs-added?at=%lu&n=%lu&mut=%d",
                (unsigned long)insertAt, (unsigned long)m.count,
                [m isKindOfClass:[NSMutableArray class]]);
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
        // 若系统底层仍处于自定义时段（modeValue=102），进入页面时可能展开了时间组，立即无动画收起
        if ([self respondsToSelector:@selector(_showingScheduleSpecifiers)] &&
            [self respondsToSelector:@selector(showScheduleSpecifiers:animated:)]) {
            BOOL showing = ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(_showingScheduleSpecifiers));
            if (showing) {
                ((void (*)(id, SEL, BOOL, BOOL))objc_msgSend)(
                    self, @selector(showScheduleSpecifiers:animated:), NO, NO);
            }
        }
    }
}

static UITableViewCell *H_cellForRow(id self, SEL _cmd, id tv, id ip)
{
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
    if (!cell) return nil;

    id sp = SpecAtIndexPath(self, ip);
    NSString *ident = SpecIdent(sp);
    if (!IsRadioItemID(ident)) return cell;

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

    if ([ident isEqualToString:kOurSpecID]) {
        [(UITableView *)tv deselectRowAtIndexPath:ip animated:YES];

        // 选中“根据环境光”：开启总闸与自动标记、写入 scheduleMode=3 并通知 SpringBoard 接管
        WriteKey(@"enabled", @1);
        WriteKey(@"automaticOn", @1);
        WriteScheduleMode(3);

        // 若自定义时间组正在展开，与选“日落到日出”一致，带动画收起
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
        Ping("st-tap-ours");
        return;
    }

    BOOL isSunset = [ident isEqualToString:@"FROM_SUNSET_TO_SUNRISE"];
    BOOL isCustom = [ident isEqualToString:@"SCHEDULE"];
    BOOL wasAmbient = (ReadScheduleMode() == 3);

    if (isSunset || isCustom) {
        WriteScheduleMode(isSunset ? 1 : 2);
        if (wasAmbient) {
            SyncRadioGroupCheckedSpecifier(self, sp);
        }
        PingFmt("st-tap-sys?id=%s", isSunset ? "sunset" : "custom");
    }

    ((void (*)(id, SEL, id, id))o_didSelect)(self, _cmd, tv, ip);

    if ((isSunset || isCustom) && wasAmbient) {
        // 系统底层原本就可能是同一模式（例如本来就是日落到日出），显式同步可见行勾选防双勾/无勾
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

// 运行时按真实 method encoding 分别绑定 id (NSNumber *) 或 BOOL 签名，杜绝 ABI 类型不匹配崩溃
static void H_setAuto_Obj(id self, SEL _cmd, id val, id spec)
{
    BOOL on = [val boolValue];
    int prevMode = ReadScheduleMode();
    if (!on) {
        WriteKey(@"automaticOn", @0);
        WriteKey(@"enabled", @0);
        WriteScheduleMode(0);
    } else {
        WriteKey(@"automaticOn", @1);
        PostPrefsChanged();
    }
    ((void (*)(id, SEL, id, id))o_setAuto)(self, _cmd, val, spec);
    PingFmt("st-auto-set-obj?on=%d&prev=%d", on, prevMode);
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

// “显示与亮度”页“选项”行右侧副标题：
//   - 选中“根据环境光”(scheduleMode==3) -> 固定显示“根据环境光”
//   - 其余情况 -> 完全透传原生实现（根据日落到日出/自定义时段 + 当前深浅色动态显示）
static id H_schedStr(id self, SEL _cmd)
{
    if (ReadScheduleMode() == 3) return kOurTitle;
    return ((id (*)(id, SEL))o_schedStr)(self, _cmd);
}

// 从“定时切换外观”页返回“显示与亮度”页时，强制刷新“选项”行副标题，避免切环境光后旧文案残留
static void H_displayVWA(id self, SEL _cmd, BOOL animated)
{
    ((void (*)(id, SEL, BOOL))o_displayVWA)(self, _cmd, animated);
    if ([self respondsToSelector:@selector(_deviceAppearanceScheduleSpecifier)] &&
        [self respondsToSelector:@selector(reloadSpecifier:animated:)]) {
        id schedSpec = ((id (*)(id, SEL))objc_msgSend)(self, @selector(_deviceAppearanceScheduleSpecifier));
        if (schedSpec && [self respondsToSelector:@selector(indexOfSpecifier:)]) {
            NSInteger idx = ((NSInteger (*)(id, SEL, id))objc_msgSend)(self, @selector(indexOfSpecifier:), schedSpec);
            if (idx != NSNotFound) {
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(self, @selector(reloadSpecifier:animated:), schedSpec, NO);
            }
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

// 保留一个极简 Logos %hook，确保 Logos 生成 %ctor（此前实测裸 constructor 在 ellekit 下不触发）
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
    Ping("st-loaded?ver=23");
#endif
    HookScheduleController();
    HookDisplayController();

    // DisplayAndBrightnessSettings.framework 懒加载兜底轮询，装完 hook 即自动停止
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

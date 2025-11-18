#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <substrate.h>
#include <string.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

// SenseDark Settings 侧探针：摸清显示与亮度"选项"页的控制器类与 radio 机制
// （DisplayAndBrightnessSettings.framework 二进制在 dyld 缓存里看不到，只能运行时抓）

static void PingFmt(const char *fmt, ...)
{
    char tag[256];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(tag, sizeof(tag), fmt, ap);
    va_end(ap);

    char req[384];
    snprintf(req, sizeof(req), "GET /%s?pid=%d HTTP/1.0\r\nHost: 192.168.2.22\r\n\r\n",
             tag, getpid());
    const char *reqCopy = strdup(req);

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

static void DumpPrefs(void);

// 系统调度状态在 cfprefsd 内存态（不落盘）——进程内直接问 CFPreferences，
// 把候选域里含 dark/appearance/schedule/sunset 的键值全报回来
static NSArray *const kDomains = @[
    @"com.apple.Preferences",
    @"com.apple.springboard",
    @"com.apple.backboardd",
    @"com.apple.UIKit",
    @"com.apple.mobileTimer",
];
static void DumpPrefs(void)
{
    static NSTimeInterval last;
    if ([NSDate timeIntervalSinceReferenceDate] - last < 5) return;
    last = [NSDate timeIntervalSinceReferenceDate];

    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (NSString *domain in kDomains) {
            CFArrayRef keys = CFPreferencesCopyKeyList(
                (__bridge CFStringRef)domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
            if (!keys) continue;
            NSArray *all = (__bridge_transfer NSArray *)keys;
            NSRegularExpression *re = [NSRegularExpression
                regularExpressionWithPattern:@"(?i)autodark|darkmode|appearance|schedule|sunset"
                                     options:0 error:nil];
            for (NSString *key in all) {
                if ([re numberOfMatchesInString:key options:0 range:NSMakeRange(0, key.length)] == 0)
                    continue;
                CFPropertyListRef v = CFPreferencesCopyAppValue(
                    (__bridge CFStringRef)key, (__bridge CFStringRef)domain);
                NSString *val = v ? [(__bridge id)v description] : @"(null)";
                if ([val length] > 60) val = [val substringToIndex:60];
                const char *kd = [key UTF8String], *dd = [domain UTF8String],
                           *vd = [val UTF8String];
                PingFmt("sdset-pref?d=%s&k=%s&v=%s", dd ? dd : "?", kd ? kd : "?", vd ? vd : "?");
                if (v) CFRelease(v);
            }
        }
    });
}

// 每个设置页构建 specifiers 时回报宿主类名——进到"选项"页即可看到 DBS 控制器真名
%hook PSListController
- (NSArray *)specifiers
{
    NSArray *r = %orig;
    const char *cls = object_getClassName(self);
    PingFmt("sdset-specs?cls=%s&n=%lu", cls, (unsigned long)r.count);
    DumpPrefs();
    // DBS 控制器：dump 关键方法签名（radio 读写、调度选择全在这里）
    if (strstr(cls, "DBS")) {
        Class c = object_getClass(self);
        unsigned int n = 0;
        Method *ms = class_copyMethodList(c, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *name = sel_getName(method_getName(ms[i]));
            if (strstr(name, "adio") || strstr(name, "chedule") ||
                strstr(name, "ark") || strstr(name, "ppearance") ||
                strstr(name, "elect") || strstr(name, "alue"))
                PingFmt("sdset-method?cls=%s&m=%s", cls, name);
        }
        if (ms) free(ms);
    }
    return r;
}
%end

// iOS 17 系统页面走 PF 架构，不调 -[PSListController specifiers]；
// 改拦底层：每个 specifier 构造必经的 +[PSSpecifier preferenceSpecifierNamed:...]
%hook PSSpecifier
+ (instancetype)preferenceSpecifierNamed:(id)name target:(id)target
                                      set:(SEL)set get:(SEL)get
                                   detail:(Class)detail cell:(NSString *)cell edit:(BOOL)edit
{
    id r = %orig;
    NSString *n = [name description];
    if ([n rangeOfString:@"SUNSET" options:NSCaseInsensitiveSearch].length ||
        [n rangeOfString:@"SCHEDULE" options:NSCaseInsensitiveSearch].length ||
        [n rangeOfString:@"APPEARANCE" options:NSCaseInsensitiveSearch].length ||
        [cell rangeOfString:@"ListItem" options:NSCaseInsensitiveSearch].length) {
        PingFmt("sdset-spec?n=%s&cell=%s&set=%s&get=%s",
                n.UTF8String ?: "?", cell.UTF8String ?: "?",
                sel_getName(set) ?: "?", sel_getName(get) ?: "?");
    }
    return r;
}
%end

%ctor { PingFmt("sdset-loaded"); DumpPrefs(); %init; }

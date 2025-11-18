#import <Foundation/Foundation.h>
#import <Preferences/Preferences.h>
#import <objc/runtime.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

// 加载验证信号：裸 socket 直发 HTTP GET（绕开 ATS），Settings 沙盒写不了文件
static void Ping(const char *tag)
{
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return;
        struct sockaddr_in addr = {0};
        addr.sin_family = AF_INET;
        addr.sin_port = htons(8080);
        inet_pton(AF_INET, "192.168.2.22", &addr.sin_addr);
        if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
            char req[256];
            snprintf(req, sizeof(req),
                     "GET /%s?pid=%d HTTP/1.0\r\nHost: 192.168.2.22\r\n\r\n", tag, getpid());
            write(fd, req, strlen(req));
        }
        close(fd);
    });
}

static NSString *const kDomain = @"com.nx.sensedark";
static NSString *const kPrefsChanged = @"com.nx.sensedark.prefschanged";

@interface SenseDarkPrefsListController : PSListController
@end

@implementation SenseDarkPrefsListController {
    NSArray *_mySpecifiers;
}

+ (void)load { Ping("sdprefs-loaded"); }

- (instancetype)init
{
    Ping("sdprefs-init");
    return [super init];
}

// 写完立即广播，SpringBoard 侧热更新阈值/间隔
// （setPreferenceValue:forSpecifier: 是 PSListController 私有实现，头文件没声明，
//   直接 super 调编译不过，取 IMP 调父类实现避免递归）
- (void)setPreferenceValue:(id)value forSpecifier:(PSSpecifier *)specifier
{
    IMP imp = class_getMethodImplementation([PSListController class],
                                            @selector(setPreferenceValue:forSpecifier:));
    if (imp) ((void (*)(id, SEL, id, id))imp)(self, @selector(setPreferenceValue:forSpecifier:),
                                              value, specifier);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (CFStringRef)kPrefsChanged, NULL, NULL, TRUE);
}

- (PSSpecifier *)switchSpec:(NSString *)name key:(NSString *)key def:(BOOL)def
{
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name
                                                    target:self
                                                       set:@selector(setPreferenceValue:forSpecifier:)
                                                       get:@selector(readPreferenceValue:)
                                                    detail:nil
                                                       cell:PSSwitchCell
                                                      edit:nil];
    [s setProperty:kDomain forKey:@"defaults"];
    [s setProperty:key forKey:@"key"];
    [s setProperty:@(def) forKey:@"default"];
    return s;
}

- (PSSpecifier *)sliderSpec:(NSString *)name key:(NSString *)key def:(int)def min:(int)min max:(int)max
{
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name
                                                    target:self
                                                       set:@selector(setPreferenceValue:forSpecifier:)
                                                       get:@selector(readPreferenceValue:)
                                                    detail:nil
                                                    cell:PSSliderCell
                                                      edit:nil];
    [s setProperty:kDomain forKey:@"defaults"];
    [s setProperty:key forKey:@"key"];
    [s setProperty:@(def) forKey:@"default"];
    [s setProperty:@(min) forKey:@"min"];
    [s setProperty:@(max) forKey:@"max"];
    [s setProperty:@YES forKey:@"showValue"];
    return s;
}

- (PSSpecifier *)groupSpec:(NSString *)label
{
    PSSpecifier *g = [PSSpecifier preferenceSpecifierNamed:nil
                                                    target:nil
                                                       set:nil
                                                       get:nil
                                                    detail:nil
                                                    cell:PSGroupCell
                                                      edit:nil];
    [g setProperty:label forKey:@"label"];
    return g;
}

- (NSArray *)specifiers
{
    Ping(_mySpecifiers ? "sdprefs-specs-cached" : "sdprefs-specs-building");
    if (!_mySpecifiers) {
        NSMutableArray *specs = [NSMutableArray array];

        [specs addObject:[self groupSpec:@"环境光自动切换深浅色（需 Settings 已注入，见 README）"]];
        [specs addObject:[self switchSpec:@"启用" key:@"enabled" def:YES]];

        [specs addObject:[self groupSpec:@"阈值（lux，变亮阈值应大于变暗阈值，中间为滞回区防抖动）"]];
        [specs addObject:[self sliderSpec:@"变亮 ≥ 切浅色" key:@"upLux" def:50 min:0 max:300]];
        [specs addObject:[self sliderSpec:@"变暗 ≤ 切深色" key:@"downLux" def:40 min:0 max:300]];

        [specs addObject:[self groupSpec:@"时序（防抖=越限后持续满足才切换；采样间隔=传感器读取频率）"]];
        [specs addObject:[self sliderSpec:@"切换防抖（秒，0=立即）" key:@"switchDelay" def:2 min:0 max:30]];
        [specs addObject:[self sliderSpec:@"采样间隔（秒）" key:@"interval" def:3 min:1 max:30]];

        [specs addObject:[self groupSpec:@"行为"]];
        [specs addObject:[self switchSpec:@"手动切换后暂停（解锁恢复自动）" key:@"pauseOnManual" def:YES]];

        _mySpecifiers = specs;
        Ping(specs.count ? "sdprefs-specs-ok" : "sdprefs-specs-zero");
    }
    return _mySpecifiers;
}

@end

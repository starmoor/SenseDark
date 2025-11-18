#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>

// 面板模式对齐 sf3mod（本机实证可用）：entry 不带 detail，bundle 由 NSPrincipalClass 指定；
// specifiers 走 bundle 内 plist 资源（SenseDark.plist），不程序化拼 PSSpecifier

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

// 私有框架接口自声明（SDK 只有 tbd 无头文件；签名与 Preferences.framework 实装一致）
@interface PSListController : UIViewController {
@protected
    NSArray *_specifiers;
}
- (NSArray *)specifiers;
- (void)setSpecifiers:(NSArray *)specifiers;
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)reloadSpecifiers;
@end

@interface SenseDarkPrefsListController : PSListController
@end

@implementation SenseDarkPrefsListController

+ (void)load { Ping("sdprefs-loaded"); }

- (instancetype)init
{
    Ping("sdprefs-init");
    return [super init];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"SenseDark";
    Ping("sdprefs-viewdidload");
}

// libprefs 写入后广播，SpringBoard 侧热更新
// （setPreferenceValue:forSpecifier: 是 PSListController 私有实装，头文件没声明，
//   直接 super 调编译不过，取 IMP 调父类实现避免递归）
- (void)setPreferenceValue:(id)value forSpecifier:(id)specifier
{
    IMP imp = class_getMethodImplementation([PSListController class],
                                            @selector(setPreferenceValue:forSpecifier:));
    if (imp) ((void (*)(id, SEL, id, id))imp)(self, @selector(setPreferenceValue:forSpecifier:),
                                              value, specifier);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.nx.sensedark.prefschanged"), NULL, NULL, TRUE);
}

- (NSArray *)specifiers
{
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"SenseDark" target:self];
        Ping(_specifiers.count ? "sdprefs-specs-ok" : "sdprefs-specs-zero");
    }
    return _specifiers;
}

@end

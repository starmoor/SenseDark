// SenseDark UI 本地化与通用弹窗（仅 Preferences 侧引用，绝不进入 SpringBoard）：
//   - 完整支持 简体中文（zh）/ 英语（en）/ 俄语（ru），默认跟随系统语言
//   - 支持设置内即时切换语言（存入 com.starmoor.sensedark 域 language 键）
//   - 提供统一的语言选择 ActionSheet 与简洁“关于”弹窗（版本、简介、GitHub 链接）

#pragma once

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NSString *SDReadLangPref(void);
void SDInvalidateLangCache(void);
int SDResolvedLangCode(void);
void SDWriteLangPref(NSString *code);
NSString *SDLoc(NSString *zh, NSString *en, NSString *ru);
NSString *SDCurrentLangDisplayName(void);
void SDPresentLanguagePicker(UIViewController *vc, UIView *sourceView, void (^onChanged)(void));
void SDPresentAboutAlert(UIViewController *vc, NSString *version);

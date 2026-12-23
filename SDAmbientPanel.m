#import "SDAmbientPanel.h"
#include <math.h>
#import <objc/runtime.h>
#import <objc/message.h>

#define SDLOG_TAG_PREFIX "st"
#include "SDLog.h"
#include "SDCommon.h"
#include "SDLoc.h"
#include "SDPSSpec.h"
#import "SDPrefsStore.h"
#import "SDAmbientViews.h"
#import "SDLiveStatusMonitor.h"

static void SDReloadSpecifierAnimated(id controller, id sp, BOOL animated)
{
    if (controller && sp && [controller respondsToSelector:@selector(reloadSpecifier:animated:)]) {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(controller, @selector(reloadSpecifier:animated:), sp, animated);
    }
}

#pragma mark - 环境光设置项 Target

@interface SDAmbientPrefsTarget : NSObject
+ (instancetype)sharedTarget;
- (id)getLiveLuxForSpecifier:(id)specifier;
- (id)getStatusForSpecifier:(id)specifier;
- (id)getLowPowerPolicyForSpecifier:(id)specifier;
- (id)getAmbientPrefForSpecifier:(id)specifier;
- (void)setAmbientPref:(id)value specifier:(id)specifier;
- (void)onSliderDragging:(UISlider *)slider;
- (void)onSliderTouchEnded:(UISlider *)slider;
- (void)onTapSliderValueButton:(UIButton *)btn;
- (double)readSliderValueForSpecifier:(id)specifier;
@end

@implementation SDAmbientPrefsTarget {
    BOOL _hasDragOrigDown;
    double _dragOrigDown;
}

+ (instancetype)sharedTarget
{
    static SDAmbientPrefsTarget *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [SDAmbientPrefsTarget new]; });
    return inst;
}

- (id)getLiveLuxForSpecifier:(id)specifier { return SDFormatLiveLux(SDLiveLuxValue()); }
- (id)getStatusForSpecifier:(id)specifier { return SDFormatCurrentStatus(); }
- (id)getLowPowerPolicyForSpecifier:(id)specifier { return SDLowPowerPolicyTitle(SDReadLowPowerPolicy()); }

- (double)readSliderValueForSpecifier:(id)specifier
{
    NSString *key = SpecProp(specifier, @"key");
    double defVal = [SpecProp(specifier, @"default") doubleValue];
    BOOL allowDec = [SpecProp(specifier, @"sdDecimal") boolValue];
    double minV = [SpecProp(specifier, @"min") doubleValue];
    double maxV = [SpecProp(specifier, @"max") doubleValue];
    double raw = key ? SDReadPrefDouble(key, defVal) : defVal;
    double v = allowDec ? SDRoundOneDecimal(raw) : round(raw);
    v = SDClampDouble(v, minV, maxV);
    if ([key isEqualToString:@SDKEY_DOWN]) {
        double upVal = SDClampDouble(SDRoundOneDecimal(SDReadPrefDouble(@SDKEY_UP, SDDEF_UP)), SDMIN_UP, SDMAX_UP);
        double maxDown = SDClampDouble(SDRoundOneDecimal(upVal - SDMIN_LUX_GAP), SDMIN_DOWN, SDMAX_DOWN);
        if (v > maxDown) v = maxDown;
    }
    return v;
}

- (id)getAmbientPrefForSpecifier:(id)specifier
{
    NSString *key = SpecProp(specifier, @"key");
    id defVal = SpecProp(specifier, @"default");
    id raw = key ? SDReadPrefObj(key) : nil;
    return @([(raw ?: defVal) boolValue]);
}

- (void)setAmbientPref:(id)value specifier:(id)specifier
{
    NSString *key = SpecProp(specifier, @"key");
    if (!key) return;
    NSNumber *toWrite = @([value boolValue]);
    SDWritePrefNumber(key, toWrite);
    SDPostPrefsChanged();
    PingFmt("st-pref-set?k=%s&v=%d", key.UTF8String, [toWrite intValue]);
}

// 统一钳制 + 双向联动 + 写盘广播 + 同步滑块与多色关系条
- (void)commitSliderValue:(double)rawVal forSpecifier:(id)specifier
{
    _hasDragOrigDown = NO;
    NSString *key = SpecProp(specifier, @"key");
    NSString *ident = SpecIdent(specifier);
    if (!key) return;

    BOOL allowDec = [SpecProp(specifier, @"sdDecimal") boolValue];
    NSString *unit = SpecProp(specifier, @"sdUnit");
    double minV = [SpecProp(specifier, @"min") doubleValue];
    double maxV = [SpecProp(specifier, @"max") doubleValue];
    double val = allowDec ? SDRoundOneDecimal(rawVal) : round(rawVal);
    val = SDClampDouble(val, minV, maxV);

    id ctrl = SDLiveController();
    NSMutableDictionary<NSString *, NSNumber *> *batch = [NSMutableDictionary dictionaryWithCapacity:2];

    if ([key isEqualToString:@SDKEY_UP]) {
        double curDown = SDClampDouble(SDRoundOneDecimal(SDReadPrefDouble(@SDKEY_DOWN, SDDEF_DOWN)), SDMIN_DOWN, SDMAX_DOWN);
        double maxDown = SDClampDouble(SDRoundOneDecimal(val - SDMIN_LUX_GAP), SDMIN_DOWN, SDMAX_DOWN);
        if (curDown > maxDown + 1e-6) {
            batch[@SDKEY_DOWN] = @(maxDown);
            if (ctrl) SDSyncSliderCellVisual(ctrl, kSDSpecIDDown, maxDown, @"lux", YES);
        }
    } else if ([key isEqualToString:@SDKEY_DOWN]) {
        double maxDown = SDCurrentMaxAllowedDownLux(ctrl);
        if (val > maxDown + 1e-6) val = maxDown;
    }

    batch[key] = allowDec ? @(val) : @((int)lround(val));
    SDWritePrefNumbers(batch);
    SDPostPrefsChanged();
    PingFmt("st-pref-set?k=%s&v=%.1f", key.UTF8String, val);

    if (ctrl) {
        SDSyncSliderCellVisual(ctrl, ident, val, unit, allowDec);
        if ([key isEqualToString:@SDKEY_UP] || [key isEqualToString:@SDKEY_DOWN]) {
            SDRefreshHysteresisBarVisual(ctrl, SDCurrentLiveDownLux(ctrl), SDCurrentLiveUpLux(ctrl));
        } else if ([key isEqualToString:@SDKEY_INTERVAL] || [key isEqualToString:@SDKEY_LP_INTERVAL]) {
            SDRefreshDetailTextForSpecID(ctrl, kSDSpecIDStatus, SDFormatCurrentStatus());
        }
    }
}

// 拖动时 60fps 实时更新数字胶囊、联动限制浅/深阈值并实时重绘多色条（零写盘/零 XPC）
- (void)onSliderDragging:(UISlider *)slider
{
    SDCompactSliderView *sv = [slider.superview isKindOfClass:[SDCompactSliderView class]]
        ? (SDCompactSliderView *)slider.superview : nil;
    if (!sv || !sv.specID) return;

    id ctrl = SDLiveController();
    id sp = SpecForID(ctrl, sv.specID);
    if (!sp) return;

    BOOL allowDec = [SpecProp(sp, @"sdDecimal") boolValue];
    NSString *unit = SpecProp(sp, @"sdUnit");
    double val = allowDec ? SDRoundOneDecimal(slider.value) : round(slider.value);

    if ([sv.specID isEqualToString:kSDSpecIDDown]) {
        double maxDown = SDCurrentMaxAllowedDownLux(ctrl);
        if (val > maxDown + 1e-6) {
            val = maxDown;
            slider.value = (float)val;
        }
        SDUpdateCompactSliderButton(sv, val, unit, allowDec);
        SDRefreshHysteresisBarVisual(ctrl, val, SDCurrentLiveUpLux(ctrl));
        return;
    }

    if ([sv.specID isEqualToString:kSDSpecIDUp]) {
        double maxDown = SDClampDouble(SDRoundOneDecimal(val - SDMIN_LUX_GAP), SDMIN_DOWN, SDMAX_DOWN);
        if (!_hasDragOrigDown) {
            _dragOrigDown = SDClampDouble(SDRoundOneDecimal(SDReadPrefDouble(@SDKEY_DOWN, SDDEF_DOWN)), SDMIN_DOWN, SDMAX_DOWN);
            _hasDragOrigDown = YES;
        }
        double visualDown = _dragOrigDown > maxDown ? maxDown : _dragOrigDown;
        SDSyncSliderCellVisual(ctrl, kSDSpecIDDown, visualDown, @"lux", YES);
        SDUpdateCompactSliderButton(sv, val, unit, allowDec);
        SDRefreshHysteresisBarVisual(ctrl, visualDown, val);
        return;
    }

    SDUpdateCompactSliderButton(sv, val, unit, allowDec);
}

- (void)onSliderTouchEnded:(UISlider *)slider
{
    _hasDragOrigDown = NO;
    SDCompactSliderView *sv = [slider.superview isKindOfClass:[SDCompactSliderView class]]
        ? (SDCompactSliderView *)slider.superview : nil;
    if (!sv || !sv.specID) return;
    id sp = SpecForID(SDLiveController(), sv.specID);
    if (sp) [self commitSliderValue:slider.value forSpecifier:sp];
}

- (void)onTapSliderValueButton:(UIButton *)btn
{
    id ctrl = SDLiveController();
    if (![ctrl isKindOfClass:[UIViewController class]]) return;
    SDCompactSliderView *sv = [btn.superview isKindOfClass:[SDCompactSliderView class]]
        ? (SDCompactSliderView *)btn.superview : nil;
    if (!sv || !sv.specID) return;
    id sp = SpecForID(ctrl, sv.specID);
    if (!sp) return;

    BOOL allowDec = [SpecProp(sp, @"sdDecimal") boolValue];
    NSString *title = SpecProp(sp, @"sdTitle") ?: @"";
    double minV = [SpecProp(sp, @"min") doubleValue];
    double maxV = [SpecProp(sp, @"max") doubleValue];
    if ([sv.specID isEqualToString:kSDSpecIDDown]) {
        maxV = SDCurrentMaxAllowedDownLux(ctrl);
    }
    double curV = [self readSliderValueForSpecifier:sp];

    NSString *hint = [NSString stringWithFormat:
        SDLoc(@"允许范围：%@ – %@", @"Allowed range: %@ – %@", @"Допустимый диапазон: %@ – %@"),
        SDFormatNumberStr(minV, allowDec), SDFormatNumberStr(maxV, allowDec)];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:hint
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.keyboardType = allowDec ? UIKeyboardTypeDecimalPad : UIKeyboardTypeNumberPad;
        tf.text = SDFormatNumberStr(curV, allowDec);
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:SDLoc(@"取消", @"Cancel", @"Отмена")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:SDLoc(@"确定", @"OK", @"ОК")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *action) {
        NSString *txt = [weakAlert.textFields.firstObject.text
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!txt.length) return;
        txt = [txt stringByReplacingOccurrencesOfString:@"," withString:@"."];
        NSScanner *sc = [NSScanner scannerWithString:txt];
        double parsed = 0;
        if ([sc scanDouble:&parsed] && sc.isAtEnd) {
            [weakSelf commitSliderValue:parsed forSpecifier:sp];
        }
    }]];
    [(UIViewController *)ctrl presentViewController:alert animated:YES completion:nil];
}

@end

#pragma mark - Cell 配置与高度

CGFloat SDHeightForAmbientSpecifier(id specifier)
{
    NSString *kind = SpecProp(specifier, @"sdKind");
    BOOL isA11y = UIContentSizeCategoryIsAccessibilityCategory(
        [UIApplication sharedApplication].preferredContentSizeCategory);
    if ([kind isEqualToString:@"bar"]) return isA11y ? 72.0 : 62.0;
    if ([kind isEqualToString:@"slider"]) return isA11y ? 80.0 : 68.0;
    return -1.0; // 使用原生默认行高
}

void SDConfigureAmbientCell(UITableViewCell *cell, id specifier)
{
    if (!cell || !specifier) return;
    NSString *ident = SpecIdent(specifier);
    NSString *kind = SpecProp(specifier, @"sdKind");

    if ([kind isEqualToString:@"bar"]) {
        UIView *oldSl = [cell.contentView viewWithTag:kSDCompactSliderTag];
        if (oldSl) [oldSl removeFromSuperview];

        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.textLabel.text = nil;
        cell.detailTextLabel.text = nil;

        SDHysteresisBarView *bar = (SDHysteresisBarView *)[cell.contentView viewWithTag:kSDHysteresisBarTag];
        if (![bar isKindOfClass:[SDHysteresisBarView class]]) {
            bar = [[SDHysteresisBarView alloc] initWithFrame:cell.contentView.bounds];
            bar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [cell.contentView addSubview:bar];
        }
        double upV = SDClampDouble(SDRoundOneDecimal(SDReadPrefDouble(@SDKEY_UP, SDDEF_UP)), SDMIN_UP, SDMAX_UP);
        double downV = SDClampDouble(SDRoundOneDecimal(SDReadPrefDouble(@SDKEY_DOWN, SDDEF_DOWN)), SDMIN_DOWN, SDMAX_DOWN);
        [bar updateDownLux:downV upLux:upV liveLux:(SDIsLowPowerPausedNow() ? -1 : SDLiveLuxValue())];
        return;
    }

    if ([kind isEqualToString:@"slider"]) {
        UIView *oldBar = [cell.contentView viewWithTag:kSDHysteresisBarTag];
        if (oldBar) [oldBar removeFromSuperview];

        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.textLabel.text = nil;
        cell.detailTextLabel.text = nil;

        SDCompactSliderView *sv = SDCompactSliderViewInCell(cell);
        SDAmbientPrefsTarget *target = [SDAmbientPrefsTarget sharedTarget];
        if (!sv) {
            sv = [[SDCompactSliderView alloc] initWithFrame:cell.contentView.bounds];
            sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [sv.valueButton addTarget:target action:@selector(onTapSliderValueButton:) forControlEvents:UIControlEventTouchUpInside];
            [sv.slider addTarget:target action:@selector(onSliderDragging:) forControlEvents:UIControlEventValueChanged];
            UIControlEvents endEvs = UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel;
            [sv.slider addTarget:target action:@selector(onSliderTouchEnded:) forControlEvents:endEvs];
            [cell.contentView addSubview:sv];
        }

        sv.specID = ident;
        NSString *title = SpecProp(specifier, @"sdTitle") ?: @"";
        sv.titleLabel.text = title;
        sv.slider.accessibilityLabel = title;
        sv.valueButton.accessibilityLabel = title;
        sv.valueButton.accessibilityHint = SDLoc(@"点按手动输入数值", @"Double-tap to type a value", @"Нажмите для ввода значения");
        sv.slider.minimumValue = [SpecProp(specifier, @"min") floatValue];
        sv.slider.maximumValue = [SpecProp(specifier, @"max") floatValue];
        double curVal = [target readSliderValueForSpecifier:specifier];
        sv.slider.value = (float)curVal;
        SDUpdateCompactSliderButton(sv, curVal, SpecProp(specifier, @"sdUnit"), [SpecProp(specifier, @"sdDecimal") boolValue]);
        return;
    }

    SDCleanupCustomAmbientViews(cell);
    if ([ident isEqualToString:kSDSpecIDLPPolicy]) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (SpecCellType(specifier) == kSDTitleValueCell) {
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
}

#pragma mark - Specifier 构造（3 组紧凑排布 + 重置）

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
    if (footer.length) SpecSetProperty(g, footer, @"footerText");
    return g;
}

static id MakeBarSpecifier(void)
{
    Class specCls = objc_getClass("PSSpecifier");
    if (!specCls) return nil;
    id sp = ((id (*)(Class, SEL, id, id, SEL, SEL, Class, long, BOOL))objc_msgSend)(
        specCls,
        @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
        @"", nil, NULL, NULL, Nil, kSDTitleValueCell, NO);
    if (!sp) return nil;
    SpecSetProperty(sp, kSDSpecIDBar, @"id");
    SpecSetProperty(sp, @"bar", @"sdKind");
    return sp;
}

static id MakeCompactSliderSpecifier(NSString *ident, NSString *title, NSString *key, NSString *unit,
                                     double minVal, double maxVal, double defVal, BOOL allowDecimal)
{
    Class specCls = objc_getClass("PSSpecifier");
    if (!specCls) return nil;
    id sp = ((id (*)(Class, SEL, id, id, SEL, SEL, Class, long, BOOL))objc_msgSend)(
        specCls,
        @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
        @"", nil, NULL, NULL, Nil, kSDTitleValueCell, NO);
    if (!sp) return nil;
    SpecSetProperty(sp, ident, @"id");
    SpecSetProperty(sp, @"slider", @"sdKind");
    SpecSetProperty(sp, key, @"key");
    SpecSetProperty(sp, @(minVal), @"min");
    SpecSetProperty(sp, @(maxVal), @"max");
    SpecSetProperty(sp, @(defVal), @"default");
    SpecSetProperty(sp, @(allowDecimal), @"sdDecimal");
    if (unit) SpecSetProperty(sp, unit, @"sdUnit");
    if (title) SpecSetProperty(sp, title, @"sdTitle");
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
        title, target, @selector(setAmbientPref:specifier:), @selector(getAmbientPrefForSpecifier:),
        Nil, kSDSwitchCell, NO);
    if (!sp) return nil;
    SpecSetProperty(sp, ident, @"id");
    SpecSetProperty(sp, key, @"key");
    SpecSetProperty(sp, @(SD_PREFS_DOMAIN), @"defaults");
    SpecSetProperty(sp, @(defVal), @"default");
    return sp;
}

static id MakeTitleValueSpecifier(NSString *ident, NSString *title, SEL getter)
{
    Class specCls = objc_getClass("PSSpecifier");
    if (!specCls) return nil;
    id target = [SDAmbientPrefsTarget sharedTarget];
    id sp = ((id (*)(Class, SEL, id, id, SEL, SEL, Class, long, BOOL))objc_msgSend)(
        specCls,
        @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
        title, target, NULL, getter, Nil, kSDTitleValueCell, NO);
    if (!sp) return nil;
    SpecSetProperty(sp, ident, @"id");
    return sp;
}

static id MakeButtonSpecifier(NSString *ident, NSString *title)
{
    Class specCls = objc_getClass("PSSpecifier");
    if (!specCls) return nil;
    id sp = ((id (*)(Class, SEL, id, id, SEL, SEL, Class, long, BOOL))objc_msgSend)(
        specCls,
        @selector(preferenceSpecifierNamed:target:set:get:detail:cell:edit:),
        title, nil, NULL, NULL, Nil, 13, NO);
    if (!sp) return nil;
    SpecSetProperty(sp, ident, @"id");
    return sp;
}

static id MakeLowPowerIntervalSpecifier(void)
{
    return MakeCompactSliderSpecifier(
        kSDSpecIDLPInterval,
        SDLoc(@"低电量采样间隔", @"Low Power Interval", @"Интервал при экономии"),
        @SDKEY_LP_INTERVAL, @"sec", SDMIN_LP_INTERVAL, SDMAX_LP_INTERVAL, SDDEF_LP_INTERVAL, NO);
}

void SDSyncResumeButtonRow(id controller, BOOL show, BOOL animated)
{
    if (!controller) return;
    id existing = SpecForID(controller, kSDSpecIDResume);
    if (show == (existing != nil)) return;

    if (show) {
        id btn = MakeButtonSpecifier(kSDSpecIDResume, SDLoc(@"立即恢复", @"Resume Now", @"Возобновить сейчас"));
        if (btn &&
            [controller respondsToSelector:@selector(insertContiguousSpecifiers:afterSpecifierID:animated:)] &&
            SpecForID(controller, kSDSpecIDStatus)) {
            ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(
                controller, @selector(insertContiguousSpecifiers:afterSpecifierID:animated:),
                @[btn], kSDSpecIDStatus, animated);
        }
    } else if (existing && [controller respondsToSelector:@selector(removeContiguousSpecifiers:animated:)]) {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
            controller, @selector(removeContiguousSpecifiers:animated:), @[existing], animated);
    }
}

void SDSyncLowPowerIntervalRow(id controller, BOOL show, BOOL animated)
{
    if (!controller) return;
    id existing = SpecForID(controller, kSDSpecIDLPInterval);
    if (show == (existing != nil)) return;

    if (show) {
        id slider = MakeLowPowerIntervalSpecifier();
        if (slider &&
            [controller respondsToSelector:@selector(insertContiguousSpecifiers:afterSpecifierID:animated:)] &&
            SpecForID(controller, kSDSpecIDLPPolicy)) {
            ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(
                controller, @selector(insertContiguousSpecifiers:afterSpecifierID:animated:),
                @[slider], kSDSpecIDLPPolicy, animated);
        }
    } else if (existing && [controller respondsToSelector:@selector(removeContiguousSpecifiers:animated:)]) {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
            controller, @selector(removeContiguousSpecifiers:animated:), @[existing], animated);
    }
}

NSArray *SDBuildAmbientSpecifiers(void)
{
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:14];
    void (^add)(id) = ^(id sp) { if (sp) [arr addObject:sp]; };

    // 组 1：实时环境光与状态
    add(MakeGroupSpecifier(@"SD_AMB_GRP_LUX", @"", nil));
    add(MakeTitleValueSpecifier(
        kSDSpecIDLux,
        SDLoc(@"当前环境光", @"Current Ambient Light", @"Текущая освещенность"),
        @selector(getLiveLuxForSpecifier:)));
    add(MakeTitleValueSpecifier(
        kSDSpecIDStatus,
        SDLoc(@"状态", @"Status", @"Статус"),
        @selector(getStatusForSpecifier:)));
    if (SDIsPausedByManual() && !SDIsLowPowerPausedNow()) {
        add(MakeButtonSpecifier(kSDSpecIDResume, SDLoc(@"立即恢复", @"Resume Now", @"Возобновить сейчас")));
    }

    // 组 2：亮度阈值（多色滞回关系条 + 浅色/深色滑块紧凑同组）
    add(MakeGroupSpecifier(
        @"SD_AMB_GRP_THRESH",
        SDLoc(@"亮度阈值", @"Brightness Thresholds", @"Пороги освещенности"),
        SDLoc(@"点击数值可手动输入。",
              @"Tap a value to type.",
              @"Нажмите на число для ввода.")));
    add(MakeBarSpecifier());
    add(MakeCompactSliderSpecifier(
        kSDSpecIDUp,
        SDLoc(@"浅色阈值", @"Light Threshold", @"Порог светлого"),
        @SDKEY_UP, @"lux", SDMIN_UP, SDMAX_UP, SDDEF_UP, YES));
    add(MakeCompactSliderSpecifier(
        kSDSpecIDDown,
        SDLoc(@"深色阈值", @"Dark Threshold", @"Порог темного"),
        @SDKEY_DOWN, @"lux", SDMIN_DOWN, SDMAX_DOWN, SDDEF_DOWN, YES));

    // 组 3：响应与省电
    add(MakeGroupSpecifier(
        @"SD_AMB_GRP_BEHAVIOR",
        SDLoc(@"响应与省电", @"Timing & Power", @"Отклик и питание"),
        nil));
    add(MakeCompactSliderSpecifier(
        kSDSpecIDDelay,
        SDLoc(@"切换延迟", @"Switch Delay", @"Задержка переключения"),
        @SDKEY_DELAY, @"sec", SDMIN_DELAY, SDMAX_DELAY, SDDEF_DELAY, NO));
    add(MakeCompactSliderSpecifier(
        kSDSpecIDInterval,
        SDLoc(@"采样间隔", @"Sampling Interval", @"Интервал опроса"),
        @SDKEY_INTERVAL, @"sec", SDMIN_INTERVAL, SDMAX_INTERVAL, SDDEF_INTERVAL, NO));
    add(MakeTitleValueSpecifier(
        kSDSpecIDLPPolicy,
        SDLoc(@"低电量策略", @"Low Power Policy", @"Стратегия экономии"),
        @selector(getLowPowerPolicyForSpecifier:)));
    if (SDReadLowPowerPolicy() == SDLP_SLOW) {
        add(MakeLowPowerIntervalSpecifier());
    }
    add(MakeSwitchSpecifier(
        kSDSpecIDPause,
        SDLoc(@"手动切换后暂停自动", @"Pause After Manual Switch", @"Пауза после ручной смены"),
        @SDKEY_PAUSE,
        SDDEF_PAUSE));

    // 组 4：恢复默认参数
    add(MakeGroupSpecifier(@"SD_AMB_GRP_RESET", @"", nil));
    add(MakeButtonSpecifier(kSDSpecIDReset, SDLoc(@"恢复默认参数", @"Restore Defaults", @"Сбросить параметры")));

    return arr;
}

static NSArray *SDCurrentDisplayedAmbientSpecifiers(id controller)
{
    if (!controller || ![controller respondsToSelector:@selector(specifiers)]) return @[];
    NSArray *all = ((NSArray *(*)(id, SEL))objc_msgSend)(controller, @selector(specifiers));
    NSMutableArray *found = [NSMutableArray array];
    for (id sp in all) {
        if (SDIsAmbientConfigID(SpecIdent(sp))) [found addObject:sp];
    }
    return found;
}

void SDSetAmbientSpecifiersVisible(id controller, BOOL show, BOOL animated)
{
    NSArray *existing = SDCurrentDisplayedAmbientSpecifiers(controller);
    BOOL isShown = (existing.count > 0);
    if (show) SDStartLiveLuxMonitor(controller);
    else SDStopLiveLuxMonitor();
    if (show == isShown) return;

    if (show) {
        NSArray *specs = SDBuildAmbientSpecifiers();
        if (!specs.count) return;
        if ([controller respondsToSelector:@selector(insertContiguousSpecifiers:afterSpecifierID:animated:)] &&
            SpecForID(controller, kSDOurSpecID)) {
            ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(
                controller, @selector(insertContiguousSpecifiers:afterSpecifierID:animated:),
                specs, kSDOurSpecID, animated);
        } else if ([controller respondsToSelector:@selector(addSpecifiersFromArray:animated:)]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
                controller, @selector(addSpecifiersFromArray:animated:), specs, animated);
        }
        SDRefreshLiveStatusCellsOnMain();
    } else if ([controller respondsToSelector:@selector(removeContiguousSpecifiers:animated:)]) {
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
            controller, @selector(removeContiguousSpecifiers:animated:), existing, animated);
    }
}

void SDRebuildAmbientPanelForLanguageChange(id controller)
{
    if (!controller) return;
    id ours = SpecForID(controller, kSDOurSpecID);
    if (ours && [ours respondsToSelector:@selector(setName:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(ours, @selector(setName:), SDTitleAmbient());
        SDReloadSpecifierAnimated(controller, ours, NO);
    }

    NSArray *existing = SDCurrentDisplayedAmbientSpecifiers(controller);
    if (existing.count > 0) {
        if ([controller respondsToSelector:@selector(removeContiguousSpecifiers:animated:)]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
                controller, @selector(removeContiguousSpecifiers:animated:), existing, NO);
        }
        NSArray *fresh = SDBuildAmbientSpecifiers();
        if (fresh.count &&
            [controller respondsToSelector:@selector(insertContiguousSpecifiers:afterSpecifierID:animated:)] &&
            SpecForID(controller, kSDOurSpecID)) {
            ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(
                controller, @selector(insertContiguousSpecifiers:afterSpecifierID:animated:),
                fresh, kSDOurSpecID, NO);
        }
        SDRefreshLiveStatusCellsOnMain();
    }
}

#pragma mark - 点击菜单项处理（立即恢复 / 恢复默认 / 低电量策略）

void SDHandleAmbientRowTap(id controller, UITableView *tv, NSIndexPath *ip, NSString *ident)
{
    if (![controller isKindOfClass:[UIViewController class]]) return;
    UIViewController *vc = (UIViewController *)controller;
    UITableViewCell *cell = (tv && ip) ? [tv cellForRowAtIndexPath:ip] : nil;

    if ([ident isEqualToString:kSDSpecIDResume]) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFSTR(SD_NOTE_RESUME),
                                             NULL, NULL, TRUE);
        SDSetPausedByManual(NO);
        SDRefreshLiveStatusCellsOnMain();
        return;
    }

    if ([ident isEqualToString:kSDSpecIDReset]) {
        UIAlertController *ask = [UIAlertController
            alertControllerWithTitle:SDLoc(@"恢复默认参数", @"Restore Defaults", @"Сбросить параметры")
                             message:SDLoc(@"语言设置不变。",
                                           @"Language setting is kept.",
                                           @"Язык останется прежним.")
                      preferredStyle:UIAlertControllerStyleAlert];
        [ask addAction:[UIAlertAction actionWithTitle:SDLoc(@"取消", @"Cancel", @"Отмена")
                                                style:UIAlertActionStyleCancel handler:nil]];
        __weak id weakCtrl = controller;
        [ask addAction:[UIAlertAction actionWithTitle:SDLoc(@"恢复", @"Restore", @"Сбросить")
                                                style:UIAlertActionStyleDestructive
                                              handler:^(__unused UIAlertAction *action) {
            SDWritePrefNumbers(@{
                @SDKEY_UP: @(SDDEF_UP),
                @SDKEY_DOWN: @(SDDEF_DOWN),
                @SDKEY_DELAY: @(SDDEF_DELAY),
                @SDKEY_INTERVAL: @(SDDEF_INTERVAL),
                @SDKEY_PAUSE: @(SDDEF_PAUSE),
                @SDKEY_LP_POLICY: @(SDDEF_LP_POLICY),
                @SDKEY_LP_INTERVAL: @(SDDEF_LP_INTERVAL),
            });
            SDPostPrefsChanged();
            id strongCtrl = weakCtrl;
            if (strongCtrl) SDRebuildAmbientPanelForLanguageChange(strongCtrl);
        }]];
        [vc presentViewController:ask animated:YES completion:nil];
        return;
    }

    if ([ident isEqualToString:kSDSpecIDLPPolicy]) {
        int cur = SDReadLowPowerPolicy();
        UIAlertController *sheet = [UIAlertController
            alertControllerWithTitle:SDLoc(@"低电量策略", @"Low Power Policy", @"Стратегия экономии")
                             message:nil
                      preferredStyle:UIAlertControllerStyleActionSheet];

        __weak id weakCtrl = controller;
        int policies[3] = { SDLP_KEEP, SDLP_SLOW, SDLP_PAUSE };
        for (int i = 0; i < 3; i++) {
            int p = policies[i];
            NSString *label = SDLowPowerPolicyTitle(p);
            NSString *title = (cur == p) ? [NSString stringWithFormat:@"✓ %@", label] : label;
            [sheet addAction:[UIAlertAction actionWithTitle:title
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(__unused UIAlertAction *action) {
                if (cur == p) return;
                SDWritePrefNumber(@SDKEY_LP_POLICY, @(p));
                SDPostPrefsChanged();
                id strongCtrl = weakCtrl;
                if (strongCtrl) {
                    SDRefreshDetailTextForSpecID(strongCtrl, kSDSpecIDLPPolicy, SDLowPowerPolicyTitle(p));
                    SDSyncLowPowerIntervalRow(strongCtrl, p == SDLP_SLOW, YES);
                    SDRefreshLiveStatusCellsOnMain();
                }
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:SDLoc(@"取消", @"Cancel", @"Отмена")
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
        UIPopoverPresentationController *pop = sheet.popoverPresentationController;
        if (pop) {
            pop.sourceView = cell ?: vc.view;
            pop.sourceRect = cell ? cell.bounds : CGRectMake(CGRectGetMidX(vc.view.bounds), CGRectGetMidY(vc.view.bounds), 1, 1);
        }
        [vc presentViewController:sheet animated:YES completion:nil];
    }
}

void SDSetRadioCellChecked(UITableViewCell *cell, BOOL checked)
{
    if (!cell) return;
    // PSTableCell 内部维护 _checked 与 accessoryType；若只改 accessoryType 会导致
    // 后续 PSListController 调用 setChecked:NO 时因 _checked==NO 早退而残留双勾。
    if ([cell respondsToSelector:@selector(setChecked:)]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(cell, @selector(setChecked:), checked);
    }
    UITableViewCellAccessoryType want = checked
        ? UITableViewCellAccessoryCheckmark
        : UITableViewCellAccessoryNone;
    if (cell.accessoryType != want) {
        cell.accessoryType = want;
    }
}

void SDSyncRadioSelection(id controller, UITableView *tv, NSString *checkedID)
{
    if (!controller || !checkedID) return;
    id radioGroup = SpecForID(controller, @"SCHEDULE_GROUP");
    id checkedSpec = SpecForID(controller, checkedID);
    if (radioGroup && checkedSpec) {
        SpecSetProperty(radioGroup, checkedSpec, kSDRadioCheckedKey);
    }

    UITableView *table = tv;
    if (!table && [controller respondsToSelector:@selector(table)]) {
        id candidate = ((id (*)(id, SEL))objc_msgSend)(controller, @selector(table));
        if ([candidate isKindOfClass:[UITableView class]]) {
            table = (UITableView *)candidate;
        }
    }
    if (!table) return;

    NSArray<NSString *> *ids = @[@"FROM_SUNSET_TO_SUNRISE", @"SCHEDULE", kSDOurSpecID];
    for (NSString *ident in ids) {
        id sp = SpecForID(controller, ident);
        NSIndexPath *ip = IndexPathForSpec(controller, sp);
        if (!ip) continue;
        UITableViewCell *cell = [table cellForRowAtIndexPath:ip];
        if (!cell) continue;
        SDSetRadioCellChecked(cell, [ident isEqualToString:checkedID]);
    }
}

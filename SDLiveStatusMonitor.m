#import "SDLiveStatusMonitor.h"
#include <dispatch/dispatch.h>
#include <math.h>
#include <notify.h>
#import <objc/message.h>

#include "SDCommon.h"
#include "SDLoc.h"
#include "SDPSSpec.h"
#import "SDPrefsStore.h"
#import "SDAmbientViews.h"
#import "SDAmbientPanel.h"

static long long sLiveLux = -1; // -1=尚未读到
static BOOL sPausedByManual = NO;
static __weak id sLiveController = nil;
static dispatch_source_t sNotifyPollTimer = nil;
static id sLowPowerObserver = nil;
static id sBackgroundObserver = nil;
static int sLuxNotifyToken = -1;
static int sStateNotifyToken = -1;

long long SDLiveLuxValue(void) { return sLiveLux; }
BOOL SDIsPausedByManual(void) { return sPausedByManual; }
void SDSetPausedByManual(BOOL paused) { sPausedByManual = paused; }
id SDLiveController(void) { return sLiveController; }

NSString *SDFormatCurrentStatus(void)
{
    if (SDIsLowPowerPausedNow()) {
        return SDLoc(@"低电量已暂停", @"Paused (Low Power)", @"Пауза (Энергосбережение)");
    }
    if (sPausedByManual) {
        return SDLoc(@"已暂停（手动切换）", @"Paused (Manual Switch)", @"Пауза (ручная смена)");
    }
    if ([NSProcessInfo processInfo].isLowPowerModeEnabled && SDReadLowPowerPolicy() == SDLP_SLOW) {
        int normalIv = SDReadPrefInt(@SDKEY_INTERVAL, SDDEF_INTERVAL);
        int lpIv = SDReadPrefInt(@SDKEY_LP_INTERVAL, SDDEF_LP_INTERVAL);
        int eff = lpIv > normalIv ? lpIv : normalIv;
        return [NSString stringWithFormat:
            SDLoc(@"低电量降频（%d 秒）", @"Low Power (%ds)", @"Экономия (%dс)"), eff];
    }
    return SDLoc(@"运行中", @"Active", @"Активно");
}

NSString *SDFormatLiveLux(long long lux)
{
    if (SDIsLowPowerPausedNow() || lux < 0) return @"--";
    return [NSString stringWithFormat:@"%lld %@", lux, SDLoc(@"lux", @"lux", @"лк")];
}

UITableViewCell *SDVisibleCellForSpecID(id ctrl, NSString *specID)
{
    if (!ctrl || !specID) return nil;
    id sp = SpecForID(ctrl, specID);
    if (!sp) return nil;
    NSIndexPath *ip = IndexPathForSpec(ctrl, sp);
    if (!ip) return nil;
    UITableView *tv = [ctrl respondsToSelector:@selector(table)]
        ? ((UITableView *(*)(id, SEL))objc_msgSend)(ctrl, @selector(table))
        : nil;
    return tv ? [tv cellForRowAtIndexPath:ip] : nil;
}

void SDRefreshDetailTextForSpecID(id ctrl, NSString *specID, NSString *text)
{
    UITableViewCell *cell = SDVisibleCellForSpecID(ctrl, specID);
    if (cell) {
        cell.detailTextLabel.text = text;
        [cell setNeedsLayout];
    }
}

void SDRefreshHysteresisBarVisual(id ctrl, double downLux, double upLux)
{
    UITableViewCell *cell = SDVisibleCellForSpecID(ctrl, kSDSpecIDBar);
    if (!cell) return;
    SDHysteresisBarView *bar = (SDHysteresisBarView *)[cell.contentView viewWithTag:kSDHysteresisBarTag];
    if ([bar isKindOfClass:[SDHysteresisBarView class]]) {
        [bar updateDownLux:downLux upLux:upLux liveLux:(SDIsLowPowerPausedNow() ? -1 : sLiveLux)];
    }
}

void SDSyncSliderCellVisual(id ctrl, NSString *specID, double val, NSString *unit, BOOL allowDecimal)
{
    SDCompactSliderView *sv = SDCompactSliderViewInCell(SDVisibleCellForSpecID(ctrl, specID));
    if (!sv) return;
    if (fabs((double)sv.slider.value - val) > 1e-4) {
        sv.slider.value = (float)val;
    }
    SDUpdateCompactSliderButton(sv, val, unit, allowDecimal);
}

double SDCurrentLiveUpLux(id ctrl)
{
    SDCompactSliderView *sv = SDCompactSliderViewInCell(SDVisibleCellForSpecID(ctrl, kSDSpecIDUp));
    if (sv) return SDClampDouble(SDRoundOneDecimal(sv.slider.value), SDMIN_UP, SDMAX_UP);
    return SDClampDouble(SDRoundOneDecimal(SDReadPrefDouble(@SDKEY_UP, SDDEF_UP)), SDMIN_UP, SDMAX_UP);
}

double SDCurrentLiveDownLux(id ctrl)
{
    SDCompactSliderView *sv = SDCompactSliderViewInCell(SDVisibleCellForSpecID(ctrl, kSDSpecIDDown));
    if (sv) return SDClampDouble(SDRoundOneDecimal(sv.slider.value), SDMIN_DOWN, SDMAX_DOWN);
    return SDClampDouble(SDRoundOneDecimal(SDReadPrefDouble(@SDKEY_DOWN, SDDEF_DOWN)), SDMIN_DOWN, SDMAX_DOWN);
}

double SDCurrentMaxAllowedDownLux(id ctrl)
{
    double curUp = SDCurrentLiveUpLux(ctrl);
    return SDClampDouble(SDRoundOneDecimal(curUp - SDMIN_LUX_GAP), SDMIN_DOWN, SDMAX_DOWN);
}

void SDRefreshLiveStatusCellsOnMain(void)
{
    id ctrl = sLiveController;
    if (!ctrl) return;
    SDRefreshDetailTextForSpecID(ctrl, kSDSpecIDLux, SDFormatLiveLux(sLiveLux));
    SDRefreshDetailTextForSpecID(ctrl, kSDSpecIDStatus, SDFormatCurrentStatus());
    SDRefreshHysteresisBarVisual(ctrl, SDCurrentLiveDownLux(ctrl), SDCurrentLiveUpLux(ctrl));
    SDSyncResumeButtonRow(ctrl, sPausedByManual && !SDIsLowPowerPausedNow(), YES);
}

static void SDOnLiveLuxSample(long long lux)
{
    if (lux < 0) lux = 0;
    if (sLiveLux == lux) return;
    sLiveLux = lux;
    dispatch_block_t upd = ^{
        id ctrl = sLiveController;
        if (!ctrl) return;
        SDRefreshDetailTextForSpecID(ctrl, kSDSpecIDLux, SDFormatLiveLux(sLiveLux));
        SDRefreshHysteresisBarVisual(ctrl, SDCurrentLiveDownLux(ctrl), SDCurrentLiveUpLux(ctrl));
    };
    if ([NSThread isMainThread]) upd();
    else dispatch_async(dispatch_get_main_queue(), upd);
}

static void SDPollSpringBoardStateOnce(void)
{
    if (sStateNotifyToken < 0) {
        notify_register_check(SD_NOTE_STATE, &sStateNotifyToken);
    }
    if (sStateNotifyToken < 0) return;
    uint64_t bits = 0;
    if (notify_get_state(sStateNotifyToken, &bits) == NOTIFY_STATUS_OK) {
        BOOL paused = (bits & SDSTATE_PAUSED_MANUAL) != 0;
        if (paused != sPausedByManual) {
            sPausedByManual = paused;
            if ([NSThread isMainThread]) SDRefreshLiveStatusCellsOnMain();
            else dispatch_async(dispatch_get_main_queue(), ^{ SDRefreshLiveStatusCellsOnMain(); });
        }
    }
}

void SDPollSpringBoardLuxOnce(void)
{
    if (sLuxNotifyToken < 0) {
        notify_register_check(SD_NOTE_LUX, &sLuxNotifyToken);
    }
    if (sLuxNotifyToken >= 0) {
        uint64_t state = 0;
        if (notify_get_state(sLuxNotifyToken, &state) == NOTIFY_STATUS_OK && state > 0) {
            SDOnLiveLuxSample((long long)(state - 1));
        }
    }
    SDPollSpringBoardStateOnce();
}

static void SDStopPollTimerOnly(void)
{
    if (sNotifyPollTimer) {
        dispatch_source_cancel(sNotifyPollTimer);
        sNotifyPollTimer = nil;
    }
}

void SDStopLiveLuxMonitor(void)
{
    SDStopPollTimerOnly();
    if (sLowPowerObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:sLowPowerObserver];
        sLowPowerObserver = nil;
    }
    if (sBackgroundObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:sBackgroundObserver];
        sBackgroundObserver = nil;
    }
    if (sLuxNotifyToken >= 0) {
        notify_cancel(sLuxNotifyToken);
        sLuxNotifyToken = -1;
    }
    if (sStateNotifyToken >= 0) {
        notify_cancel(sStateNotifyToken);
        sStateNotifyToken = -1;
    }
    sLiveController = nil;
}

void SDStartLiveLuxMonitor(id controller)
{
    sLiveController = controller;
    SDPollSpringBoardLuxOnce();

    if (!sNotifyPollTimer) {
        sNotifyPollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(sNotifyPollTimer, DISPATCH_TIME_NOW,
                                  (uint64_t)(1 * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(sNotifyPollTimer, ^{
            SDPollSpringBoardLuxOnce();
        });
        dispatch_resume(sNotifyPollTimer);
    }

    if (!sLowPowerObserver) {
        sLowPowerObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:NSProcessInfoPowerStateDidChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            dispatch_async(dispatch_get_main_queue(), ^{ SDRefreshLiveStatusCellsOnMain(); });
        }];
    }

    if (!sBackgroundObserver) {
        sBackgroundObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
            dispatch_async(dispatch_get_main_queue(), ^{ SDStopPollTimerOnly(); });
        }];
    }
}

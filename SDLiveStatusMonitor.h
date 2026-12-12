#pragma once

#import <UIKit/UIKit.h>

long long SDLiveLuxValue(void);
BOOL SDIsPausedByManual(void);
void SDSetPausedByManual(BOOL paused);
id SDLiveController(void);

NSString *SDFormatCurrentStatus(void);
NSString *SDFormatLiveLux(long long lux);

UITableViewCell *SDVisibleCellForSpecID(id ctrl, NSString *specID);
void SDRefreshDetailTextForSpecID(id ctrl, NSString *specID, NSString *text);
void SDRefreshHysteresisBarVisual(id ctrl, double downLux, double upLux);
void SDSyncSliderCellVisual(id ctrl, NSString *specID, double val, NSString *unit, BOOL allowDecimal);

double SDCurrentLiveUpLux(id ctrl);
double SDCurrentLiveDownLux(id ctrl);
double SDCurrentMaxAllowedDownLux(id ctrl);

void SDRefreshLiveStatusCellsOnMain(void);
void SDPollSpringBoardLuxOnce(void);
void SDStartLiveLuxMonitor(id controller);
void SDStopLiveLuxMonitor(void);

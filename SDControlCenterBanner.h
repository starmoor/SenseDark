#pragma once

#import <Foundation/Foundation.h>

BOOL SDCCIsManualToggleInProgress(void);
BOOL SDCCIsControlCenterVisible(void);
BOOL SDCCCurrentTargetDark(void);

void SDCCBeginManualToggle(BOOL selected, double toggleAt);
void SDCCEndManualToggle(void);
void SDCCRecordStyleChange(BOOL targetDark);

void SDCCScheduleFallbackBannerIfNeeded(id moduleSelf, BOOL selected, double toggleAt);
NSString *SDCCSanitizeAppearanceBanner(NSString *msg);
void SDCCInvalidateStringsCache(void);

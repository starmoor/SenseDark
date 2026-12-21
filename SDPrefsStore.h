#pragma once

#import <Foundation/Foundation.h>

extern NSString *const kSDOurSpecID;
extern NSString *const kSDAmbientPrefix;
extern NSString *const kSDRadioCheckedKey;

extern NSString *const kSDSpecIDLux;
extern NSString *const kSDSpecIDStatus;
extern NSString *const kSDSpecIDResume;
extern NSString *const kSDSpecIDBar;
extern NSString *const kSDSpecIDUp;
extern NSString *const kSDSpecIDDown;
extern NSString *const kSDSpecIDDelay;
extern NSString *const kSDSpecIDInterval;
extern NSString *const kSDSpecIDLPPolicy;
extern NSString *const kSDSpecIDLPInterval;
extern NSString *const kSDSpecIDPause;
extern NSString *const kSDSpecIDReset;

NSString *SDTitleAmbient(void);

id SDReadPrefObj(NSString *key);
int SDReadPrefInt(NSString *key, int defVal);
double SDReadPrefDouble(NSString *key, double defVal);
int SDReadScheduleMode(void);
int SDReadLowPowerPolicy(void);

void SDWritePrefNumber(NSString *key, NSNumber *value);
void SDWritePrefNumbers(NSDictionary<NSString *, NSNumber *> *kv);
void SDPostPrefsChanged(void);
void SDWriteScheduleMode(int mode);
void SDHandleAutoAppearanceSet(BOOL on, int prevMode);
void SDMirrorAutoAppearanceGet(BOOL on);

BOOL SDIsRadioItemID(NSString *ident);
BOOL SDIsAmbientConfigID(NSString *ident);

double SDRoundOneDecimal(double v);
double SDClampDouble(double v, double lo, double hi);
NSString *SDFormatNumberStr(double val, BOOL allowDecimal);
NSString *SDFormatSliderValue(double val, NSString *unit, BOOL allowDecimal);
NSString *SDLowPowerPolicyTitle(int policy);
BOOL SDIsLowPowerPausedNow(void);

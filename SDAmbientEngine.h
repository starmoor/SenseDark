#pragma once

#import <Foundation/Foundation.h>

typedef struct {
    long long style;  // 0=none, 1=light, 2=dark
    long long timing; // 0=none, 1=until next transition
} SDStyleOverride;

double SDMonotonicNow(void);
BOOL SDAmbientIsActive(void);
BOOL SDAmbientIsDarkNow(void);
BOOL SDAmbientSupportsStyleOverride(Class styleClass);

void SDAmbientEngineBoot(void);
void SDAmbientEngineShutdown(void);

BOOL SDAmbientShouldSuppressDBSSchedule(void);
void SDAmbientOnModeValueSet(long long value);
BOOL SDAmbientShouldAllowSetOverride(SDStyleOverride ov, BOOL *outFromCC);
void SDAmbientDidApplySetOverride(SDStyleOverride ov, BOOL fromCC);
void SDAmbientOnScreenUnlocked(void);

// 按需将当前完整状态机快照异步写入 SD_DEBUG_DOMAIN/~snapshot（平时零开销）
void SDAmbientDumpSnapshotAsync(void);

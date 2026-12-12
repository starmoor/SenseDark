#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <objc/objc.h>
#include <stdint.h>

typedef void (*SDALSEventCallback)(void *target, void *refcon, void *queue, void *event);

BOOL SDALSIsRunning(void);
BOOL SDALSEventLux(void *event, long long *luxOut);
BOOL SDALSStart(uint32_t intervalUs, SDALSEventCallback cb);
void SDALSStop(void);
void SDALSDestroy(void);

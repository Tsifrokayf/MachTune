#ifndef MACHTUNE_SMART_BRIDGE_H
#define MACHTUNE_SMART_BRIDGE_H

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    bool valid;
    uint8_t criticalWarning;
    uint8_t availableSpare;
    uint8_t availableSpareThreshold;
    uint8_t percentageUsed;
    double temperatureC;
    double tbRead;
    double tbWritten;
    uint64_t powerCycles;
    uint64_t powerOnHours;
    uint64_t unsafeShutdowns;
    uint64_t mediaErrors;
} MachSmartInfo;

MachSmartInfo mach_read_nvme_smart(void);

#ifdef __cplusplus
}
#endif

#endif

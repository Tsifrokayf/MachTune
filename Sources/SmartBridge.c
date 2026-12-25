#include "SmartBridge.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/storage/NVMe/NVMeSMARTLibExternal.h>
#include <string.h>

static double u128_to_double(const uint64_t v[2]) {
    return (double)v[0] + (double)v[1] * 18446744073709551616.0;
}

MachSmartInfo mach_read_nvme_smart(void) {
    MachSmartInfo info;
    memset(&info, 0, sizeof(info));

    CFMutableDictionaryRef matching = IOServiceMatching("IONVMeBlockStorageDevice");
    if (!matching) {
        return info;
    }

    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) {
        return info;
    }

    io_service_t svc = 0;
    while ((svc = IOIteratorNext(iter)) != 0) {
        IOCFPlugInInterface **plugIn = NULL;
        SInt32 score = 0;
        kern_return_t kr = IOCreatePlugInInterfaceForService(
            svc,
            kIONVMeSMARTUserClientTypeID,
            kIOCFPlugInInterfaceID,
            &plugIn,
            &score
        );
        IOObjectRelease(svc);

        if (kr != KERN_SUCCESS || !plugIn) {
            continue;
        }

        IONVMeSMARTInterface **smartIf = NULL;
        HRESULT hr = (*plugIn)->QueryInterface(
            plugIn,
            CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID),
            (LPVOID *)&smartIf
        );

        if (hr == S_OK && smartIf) {
            NVMeSMARTData raw;
            memset(&raw, 0, sizeof(raw));
            IOReturn ret = (*smartIf)->SMARTReadData(smartIf, &raw);
            if (ret == kIOReturnSuccess) {
                info.valid = true;
                info.criticalWarning = raw.CRITICAL_WARNING;
                info.availableSpare = raw.AVAILABLE_SPARE;
                info.availableSpareThreshold = raw.AVAILABLE_SPARE_THRESHOLD;
                info.percentageUsed = raw.PERCENTAGE_USED;
                if (raw.TEMPERATURE > 200) {
                    info.temperatureC = (double)raw.TEMPERATURE - 273.15;
                }
                // NVMe data units are reported in units of 1000 * 512 bytes = 512,000 bytes
                info.tbRead = (u128_to_double(raw.DATA_UNITS_READ) * 512000.0) / 1e12;
                info.tbWritten = (u128_to_double(raw.DATA_UNITS_WRITTEN) * 512000.0) / 1e12;
                info.powerCycles = raw.POWER_CYCLES[0];
                info.powerOnHours = raw.POWER_ON_HOURS[0];
                info.unsafeShutdowns = raw.UNSAFE_SHUTDOWNS[0];
                info.mediaErrors = raw.MEDIA_ERRORS[0];
                (*smartIf)->Release(smartIf);
                IODestroyPlugInInterface(plugIn);
                break;
            }
            (*smartIf)->Release(smartIf);
        }
        IODestroyPlugInInterface(plugIn);
    }

    IOObjectRelease(iter);
    return info;
}

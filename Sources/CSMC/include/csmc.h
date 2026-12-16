// Thin C wrapper around the AppleSMC IOKit user client.
// Kept in C so that the kernel struct layout is guaranteed to match.
#ifndef CSMC_H
#define CSMC_H

#include <IOKit/IOKitLib.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Returned (in addition to IOKit errors) when the SMC answers with a non-zero result byte.
static const kern_return_t CSMC_ERR_SMC_RESULT = (kern_return_t)0xE00002F0;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;   // FourCC, e.g. 'flt '
    uint8_t  attributes;
} CSMCKeyInfo;

kern_return_t CSMCOpen(io_connect_t *outConn);
kern_return_t CSMCClose(io_connect_t conn);

/// Number of keys exposed by the SMC (reads the '#KEY' key).
kern_return_t CSMCKeyCount(io_connect_t conn, uint32_t *outCount);
kern_return_t CSMCKeyAtIndex(io_connect_t conn, uint32_t index, uint32_t *outKey);
kern_return_t CSMCGetKeyInfo(io_connect_t conn, uint32_t key, CSMCKeyInfo *outInfo, uint8_t *outSMCResult);

/// Reads `size` bytes (<= 32) of `key` into `outBytes`.
kern_return_t CSMCReadKey(io_connect_t conn, uint32_t key, uint32_t size, uint8_t *outBytes, uint8_t *outSMCResult);
/// Writes `size` bytes (<= 32) to `key`. Requires root.
kern_return_t CSMCWriteKey(io_connect_t conn, uint32_t key, uint32_t size, const uint8_t *bytes, uint8_t *outSMCResult);

#ifdef __cplusplus
}
#endif

#endif

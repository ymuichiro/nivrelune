#pragma once
#include <CoreFoundation/CoreFoundation.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include "../Core/include/audio.h"

static inline CFUUIDRef nl_hal_type_uuid(void) { return kAudioServerPlugInTypeUUID; }
static inline CFUUIDRef nl_hal_interface_uuid(void) { return kAudioServerPlugInDriverInterfaceUUID; }
static inline CFUUIDRef nl_hal_unknown_uuid(void) { return IUnknownUUID; }
static const uint32_t NL_HAL_CLOCK_RAW = kAudioDeviceClockAlgorithmRaw;
static const uint32_t NL_HAL_READ_INPUT = kAudioServerPlugInIOOperationReadInput;
static const uint32_t NL_HAL_PROCESS_OUTPUT = kAudioServerPlugInIOOperationProcessOutput;
static const uint32_t NL_HAL_WRITE_MIX = kAudioServerPlugInIOOperationWriteMix;
static inline HRESULT nl_hal_pointer_error(void) { return E_POINTER; }
static inline HRESULT nl_hal_interface_error(void) { return E_NOINTERFACE; }

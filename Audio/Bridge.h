#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct NLEngine NLEngine;
typedef struct NLDevices NLDevices;
typedef struct NLRegistrationJob NLRegistrationJob;
typedef struct {
    int32_t mode;      /* 0 off, 1 loading, 2 ready, 3 active, <0 fault */
    int32_t recording; /* 0 idle, 1...80001 progress+1 */
    int32_t inputFailed; /* capture error or watchdog timeout */
    uint64_t inputs, outputs, missing, overdue, discarded, inputErrors;
    uint64_t measured, meanMicros, p95Micros, earlyFades;
    double inputRate;
} NLStats;
NLDevices *nl_devices(void);
void nl_free_devices(NLDevices *);
int32_t nl_count(const NLDevices *);
const char *nl_uid(const NLDevices *,int32_t index);
const char *nl_name(const NLDevices *,int32_t index);
int32_t nl_has_driver(const NLDevices *);
NLEngine *nl_create(const char *workerPath);
void nl_destroy(NLEngine *);
// Open returns 0, or 1 missing input, 2 missing driver, 3 input error, 4 output error.
int32_t nl_open(NLEngine *,const char *uid,int32_t muted);
int32_t nl_check_devices(NLEngine *);
void nl_mute(NLEngine *,int32_t muted);
/* Choose the backend for the next separation. Enrollment always uses CPU. */
void nl_use_mlx(NLEngine *,int32_t enabled);
/* Effective backend of the current separation attempt, including a latched fault. */
int32_t nl_using_mlx(NLEngine *);
/* Dedicated native MLX worker exists on supported hardware and OS. */
int32_t nl_mlx_available(NLEngine *);
void nl_separate(NLEngine *, const uint8_t *profile, int32_t length);
void nl_bypass(NLEngine *);
NLStats nl_stats(NLEngine *);
void nl_record(NLEngine *);
void nl_cancel(NLEngine *);
int32_t nl_take_recording(NLEngine *, float *dst,int32_t capacity);
// User-initiated in-memory comparison. Private mode suppresses the virtual
// microphone while leaving the aligned comparison samples available.
// Once enabled, private mode lasts until engine destruction.
void nl_comparison_private(NLEngine *,int32_t enabled);
int32_t nl_debug_record(NLEngine *);
int32_t nl_debug_recording(NLEngine *); /* 0 idle, 1..240001 progress+1 */
void nl_debug_cancel(NLEngine *);
int32_t nl_debug_take_recording(NLEngine *,float *raw,float *output,int32_t capacity);
/* Absolute, normalized peaks of aligned raw/rendered tracks since last poll. */
void nl_debug_levels(NLEngine *,float *raw,float *wet);
// Run synchronously on a background queue only. Returned memory belongs to caller.
uint8_t *nl_enroll(const char *path, const float *samples, int32_t length,int32_t *size);
// Caller retains the job until the background function has returned.
NLRegistrationJob *nl_registration_create(void);
void nl_registration_cancel(NLRegistrationJob *);
void nl_registration_destroy(NLRegistrationJob *);
uint8_t *nl_enroll_job(NLRegistrationJob *,const char *path,const float *samples,int32_t length,int32_t *size);
void nl_free_profile(uint8_t *profile,int32_t length);
#ifdef __cplusplus
}
#endif
#ifdef NL_MAC_APP
#include "MacAudio.h"
#endif

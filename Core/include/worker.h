#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define NL_WORKER_RATE 16000u
#define NL_WORKER_FFT 512u
#define NL_WORKER_HOP 128u

typedef struct NLWorkerOla NLWorkerOla;

// Valid input is finite PCM/feature values strictly below 1e6 in magnitude.
int32_t nl_worker_values_valid(const float *values, size_t count);
// Return 0 on success, 2 for invalid samples, 3 for unusable voice duration/energy.
int32_t nl_worker_select_enrollment(const float *pcm, size_t count, size_t *offset);
int32_t nl_worker_reflect_padding(float *buffer, size_t count);
int32_t nl_worker_advance_input(float *buffer, size_t count, size_t frames);

NLWorkerOla *nl_worker_ola_create(void);
void nl_worker_ola_destroy(NLWorkerOla *state);
// Output count 0 primes without emission; otherwise output one complete hop.
// State, frame and output storage must be disjoint and valid for the call.
int32_t nl_worker_ola_push(NLWorkerOla *state, const float *frame, size_t frame_count,
                           float *output, size_t output_count);

#ifdef __cplusplus
}
#endif

#include "ControllerLifecycleBridge.h"
#include <assert.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

struct NLEngine {
    bool muted;
    bool privateComparison;
    bool mlxRequested;
    bool mlxSelected;
    int32_t mode;
    int32_t enrollment;
    int32_t comparison;
};
struct NLDevices { int unused; };
struct NLRegistrationJob { int unused; };
static NLEngine *engine = NULL;
static int32_t engineCreations = 0, workerLaunches = 0;
static bool mlxAvailable = true;

int32_t fixture_engine_count(void) { return engine ? 1 : 0; }
int32_t fixture_engine_creations(void) { return engineCreations; }
int32_t fixture_worker_launches(void) { return workerLaunches; }
int32_t fixture_engine_muted(void) { return engine && engine->muted; }
int32_t fixture_comparison_private(void) { return engine && engine->privateComparison; }
int32_t fixture_worker_requested(void) { return engine && engine->mode != 0; }
int32_t fixture_debug_armed(void) { return engine && engine->comparison; }
void fixture_set_mlx_available(int32_t available) { mlxAvailable = available != 0; }
void fixture_mark_live(void) { assert(engine); engine->mode = 3; }
void fixture_mark_fault(int32_t mode) { assert(engine && engine->mode != 0 && mode < 0); engine->mode = mode; }
void fixture_finish_enrollment(void) { assert(engine && engine->muted); engine->enrollment = 80001; }
void fixture_finish_comparison(void) {
    assert(engine && !engine->muted && engine->privateComparison && engine->comparison);
    engine->comparison = 240001;
}

NLDevices *nl_devices(void) { return calloc(1, sizeof(NLDevices)); }
void nl_free_devices(NLDevices *devices) { free(devices); }
int32_t nl_count(const NLDevices *devices) { (void)devices; return 1; }
const char *nl_uid(const NLDevices *devices, int32_t index) { (void)devices; (void)index; return "test-input"; }
const char *nl_name(const NLDevices *devices, int32_t index) { (void)devices; (void)index; return "Test Input"; }
int32_t nl_has_driver(const NLDevices *devices) { (void)devices; return 1; }
NLEngine *nl_create(const char *workerPath) {
    (void)workerPath;
    assert(!engine);
    ++engineCreations;
    engine = calloc(1, sizeof(NLEngine));
    return engine;
}
void nl_destroy(NLEngine *e) { assert(e == engine); free(e); engine = NULL; }
int32_t nl_open(NLEngine *e, const char *uid, int32_t muted) { (void)uid; e->muted = muted != 0; return 0; }
int32_t nl_check_devices(NLEngine *e) { (void)e; return 0; }
void nl_mute(NLEngine *e, int32_t muted) { e->muted = muted != 0; }
void nl_comparison_private(NLEngine *e, int32_t enabled) { e->privateComparison = enabled != 0; }
void nl_use_mlx(NLEngine *e, int32_t enabled) { e->mlxRequested = enabled != 0; }
int32_t nl_using_mlx(NLEngine *e) { return e && e->mlxSelected; }
int32_t nl_mlx_available(NLEngine *e) { (void)e; return mlxAvailable; }
void nl_separate(NLEngine *e, const uint8_t *profile, int32_t length) {
    assert(profile && length == 10151408 && !memcmp(profile, "VoxLock-1.2.0-v2", 16));
    ++workerLaunches;
    e->mlxSelected = e->mlxRequested && mlxAvailable;
    e->mode = 1;
}
void nl_bypass(NLEngine *e) { e->mode = 0; e->mlxSelected = false; }
NLStats nl_stats(NLEngine *e) {
    static uint64_t frames = 0;
    NLStats stats = {0};
    stats.mode = e->mode;
    stats.recording = e->enrollment;
    stats.inputRate = 48000;
    stats.inputs = stats.outputs = ++frames;
    return stats;
}
void nl_record(NLEngine *e) { assert(e->muted); e->enrollment = 1; }
void nl_cancel(NLEngine *e) { e->enrollment = 0; }
int32_t nl_take_recording(NLEngine *e, float *audio, int32_t capacity) {
    assert(e->muted && e->enrollment == 80001 && capacity == 80000);
    for (int32_t index = 0; index < capacity; ++index) { audio[index] = 0.1f; }
    return capacity;
}
int32_t nl_debug_record(NLEngine *e) {
    assert(!e->muted && e->mode == 3 && e->privateComparison);
    e->comparison = 1;
    return 1;
}
int32_t nl_debug_recording(NLEngine *e) { return e->comparison; }
void nl_debug_levels(NLEngine *e, float *raw, float *wet) {
    *raw = e && !e->muted ? 0.5f : 0.f;
    *wet = e && !e->muted ? 0.25f : 0.f;
}
void nl_debug_cancel(NLEngine *e) { e->comparison = 0; }
int32_t nl_debug_take_recording(NLEngine *e, float *raw, float *output, int32_t capacity) {
    assert(e->comparison == 240001 && capacity == 240000 && e->privateComparison);
    for (int32_t index = 0; index < capacity; ++index) {
        raw[index] = 0.2f;
        output[index] = 0.1f;
    }
    return capacity;
}
NLRegistrationJob *nl_registration_create(void) { return calloc(1, sizeof(NLRegistrationJob)); }
void nl_registration_cancel(NLRegistrationJob *job) { (void)job; }
void nl_registration_destroy(NLRegistrationJob *job) { free(job); }
uint8_t *nl_enroll_job(NLRegistrationJob *job, const char *path, const float *samples, int32_t length, int32_t *size) {
    (void)job;
    (void)path;
    (void)samples;
    (void)length;
    *size = 10151408;
    uint8_t *profile = calloc((size_t)*size, 1);
    if (!profile) { return NULL; }
    const char signature[] = "VoxLock-1.2.0-v2";
    const float sample = 0.1f;
    memcpy(profile, signature, sizeof(signature) - 1);
    memcpy(profile + sizeof(signature) - 1, &sample, sizeof(sample));
    return profile;
}
void nl_free_profile(uint8_t *profile, int32_t length) { (void)length; free(profile); }

// This test connects both directions of one AUHAL unit to the installed
// Nivrelune virtual device. It has no path to a physical input or output.
#ifdef NL_FILE_HAL_WORKER
#include "Fixture.h"
void nl_swift_close_hardware(void *context) { (void)context; }
void nl_test_closed(NLEngine *engine) { (void)engine; }
#endif
#import <AVFoundation/AVFoundation.h>
#include <AudioUnit/AudioUnit.h>
#include <CommonCrypto/CommonDigest.h>
#include <CoreAudio/CoreAudio.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <poll.h>
#include <unistd.h>
#include <time.h>

enum {
    sampleRate = 48000,
    sourceRate = 16000,
    maxQuantum = 16384,
    fixtureFrames = 3 * sampleRate,
    guard = sampleRate / 2,
    captureFrames = fixtureFrames + 3 * guard,
    splitStartAllowance = 2 * sampleRate,
    frames = 384,
    loading = 1,
    ready = 2,
    live = 3
};
static const float signalThreshold = 1.e-4f;

static void require(bool ok, const char *reason) {
    if (!ok)
        @throw [NSException exceptionWithName:@"FileHALTest"
                                       reason:[NSString stringWithUTF8String:reason]
                                     userInfo:nil];
}
typedef struct {
    float *samples;
    size_t count;
} Audio;
static Audio audioCreate(size_t count) {
    Audio audio = {count ? calloc(count, sizeof(float)) : NULL, count};
    require(!count || audio.samples, "allocate fixture audio");
    return audio;
}
static void audioDestroy(Audio *audio) {
    free(audio->samples);
    *audio = (Audio){0};
}
static size_t minSize(size_t a, size_t b) { return a < b ? a : b; }
static uint64_t micros(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000; }
static void delayMicros(unsigned int amount) { usleep(amount); }
static float fixtureSample(const unsigned char *data, size_t index) {
    const size_t byte = 44 + 2 * index;
    const int value = data[byte] | (int)data[byte + 1] << 8;
    return (float)(value < 32768 ? value : value - 65536) / 32768.f;
}
static Audio loadFixture(const char *path) {
    // Pin the same published 16 kHz mono PCM WAV used by the worker tests.
    static const char expected[] = "a3cd4eba63f33ae1001a73144286e877802c141f8189c84ea1461b332817255f";
    enum { header = 44, samples = 3 * sourceRate };
    unsigned char data[header + 2 * samples] = {0};
    FILE *stream = fopen(path, "rb");
    require(stream != NULL, "open WAV");
    const bool validSize = fread(data, 1, sizeof data, stream) == sizeof data && fgetc(stream) == EOF;
    fclose(stream);
    require(validSize, "unexpected WAV size");
    unsigned char hash[CC_SHA256_DIGEST_LENGTH] = {0};
    CC_SHA256(data, (CC_LONG)sizeof data, hash);
    static const char hex[] = "0123456789abcdef";
    for (size_t i = 0; i < sizeof hash; ++i)
        require(hex[hash[i] >> 4] == expected[2 * i] && hex[hash[i] & 15] == expected[2 * i + 1],
                "public WAV SHA-256 mismatch");

    Audio source = audioCreate(captureFrames);
    for (size_t i = 0; i < fixtureFrames; ++i) {
        const size_t index = i / 3;
        const float a = fixtureSample(data, index), b = fixtureSample(data, minSize(index + 1, samples - 1));
        source.samples[guard + i] = a + (b - a) * ((float)(i % 3) / 3.f);
    }
    return source;
}

// Score the same anchored portion of the public WAV at possible HAL offsets.
// The signed correlation rejects silence and unrelated signals.
static double correlation(Audio source, Audio captured, size_t startAllowance) {
    const size_t margin = sampleRate / 4, lagStep = 3, sampleStep = 12;
    const size_t begin = guard + margin, end = begin + sampleRate / 2;
    double energy = 0;
    for (size_t i = begin; i < end; i += sampleStep)
        energy += source.samples[i] * source.samples[i];
    require(energy > 1.e-5, "silent fixture window");
    require(captured.count >= end + margin + startAllowance, "short captured WAV window");
    double best = 0;
    for (size_t start = begin - margin; start <= begin + margin + startAllowance; start += lagStep) {
        double dot = 0, observed = 0;
        for (size_t offset = 0; offset < end - begin; offset += sampleStep) {
            const float input = source.samples[begin + offset], output = captured.samples[start + offset];
            dot += input * output;
            observed += output * output;
        }
        if (observed > 1.e-5)
            best = fmax(best, dot / sqrt(energy * observed));
    }
    return best;
}

#ifdef NL_FILE_HAL_WORKER
static void destroyEngine(NLEngine **engine) {
    if (*engine) {
        nl_destroy(*engine);
        *engine = NULL;
    }
}
static NLEngine *startWorker(Audio source, const char *worker, int target) {
    Audio enrollment = audioCreate(fixtureFrames / 3);
    NLEngine *engine = NULL;
    @try {
        for (size_t i = 0; i < enrollment.count; ++i)
            enrollment.samples[i] = source.samples[guard + 3 * i];
        engine = nl_create(worker);
        require(engine != NULL, "create worker engine");
        nl_test_configure(engine, target);
        int32_t size = 0;
        uint8_t *profile = nl_enroll(worker, enrollment.samples, (int32_t)enrollment.count, &size);
        require(profile && size > 0, "enroll pinned WAV");
        nl_separate(engine, profile, size);
        nl_free_profile(profile, size);
        const uint64_t startup = micros() + 16000000;
        while (nl_stats(engine).mode == loading && micros() < startup)
            delayMicros(2000);
        require(nl_stats(engine).mode == ready, "worker not ready");
    } @catch (NSException *error) {
        destroyEngine(&engine);
        @throw;
    } @finally {
        audioDestroy(&enrollment);
    }
    return engine;
}
static void renderWorker(NLEngine *engine, const float *source, float *output, UInt32 count) {
    if (count) {
        nl_test_ingest(engine, source, (int)count);
        nl_test_play(engine, output, (int)count);
    }
}
static void checkRealtimeWorker(NLEngine *engine) {
    const NLStats stats = nl_stats(engine);
    printf("realtime_worker_mode=%d worker_output_blocks=%llu missing=%llu overdue=%llu\n", stats.mode,
           (unsigned long long)stats.measured, (unsigned long long)stats.missing, (unsigned long long)stats.overdue);
    require(stats.mode == live && stats.measured > 0 && !stats.missing && !stats.overdue && !stats.inputFailed,
            "real-time file worker inactive or missed audio");
}
static Audio processFixture(Audio source, const char *worker) {
    const int target = nl_target_blocks(sampleRate, frames, frames, NL_BATCH);
    NLEngine *engine = startWorker(source, worker, target);
    Audio processed = {0};
    @try {
        processed = audioCreate(source.count);
        const size_t blocks = source.count / frames;
        for (size_t block = 0; block < blocks; ++block) {
            const size_t offset = block * frames;
            nl_test_ingest(engine, source.samples + offset, frames);
            const size_t submitted = block + 1;
            if (submitted > 3 && (submitted - 3) % NL_BATCH == 0) {
                const uint64_t deadline = micros() + 4000000;
                while (nl_stats(engine).measured < submitted - 3) {
                    require(micros() < deadline && nl_stats(engine).mode >= ready, "offline worker stalled");
                    delayMicros(200);
                }
            }
            nl_test_play(engine, processed.samples + offset, frames);
        }
        const NLStats stats = nl_stats(engine);
        const size_t expected = (blocks - 3) / NL_BATCH * NL_BATCH;
        printf("worker_input_blocks=%zu worker_output_blocks=%llu missing=%llu overdue=%llu\n", blocks,
               (unsigned long long)stats.measured, (unsigned long long)stats.missing,
               (unsigned long long)stats.overdue);
        require(stats.mode == live && stats.measured == expected && !stats.missing && !stats.overdue &&
                    !stats.inputFailed,
                "file processing interrupted");
        const double score = correlation(source, processed, 0);
        printf("processed_file_correlation=%.4f\n", score);
        require(score > .35, "processed output does not retain the public WAV signal");
    } @catch (NSException *error) {
        audioDestroy(&processed);
        @throw;
    } @finally {
        destroyEngine(&engine);
    }
    return processed;
}
#endif

static void hardwareProperty(AudioDeviceID device, AudioObjectPropertySelector selector, UInt32 qualifierSize,
                             const void *qualifier, void *value, UInt32 expectedSize) {
    const AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal,
                                                kAudioObjectPropertyElementMain};
    UInt32 size = expectedSize;
    require(!AudioObjectGetPropertyData(device, &address, qualifierSize, qualifier, &size, value) &&
                size == expectedSize,
            "Core Audio device property unavailable");
}
static UInt32 property32(AudioDeviceID device, AudioObjectPropertySelector selector) {
    UInt32 value = 0;
    hardwareProperty(device, selector, 0, NULL, &value, sizeof value);
    return value;
}
static Float64 propertyDouble(AudioDeviceID device, AudioObjectPropertySelector selector) {
    Float64 value = 0;
    hardwareProperty(device, selector, 0, NULL, &value, sizeof value);
    return value;
}
static AudioDeviceID checkedDevice(void) {
    const CFStringRef uid = CFSTR("jp.nivrelune.mic");
    const AudioDeviceID system = kAudioObjectSystemObject;
    AudioDeviceID id = 0;
    hardwareProperty(system, kAudioHardwarePropertyTranslateUIDToDevice, sizeof uid, &uid, &id, sizeof id);
    require(id && property32(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeVirtual &&
                propertyDouble(id, kAudioDevicePropertyNominalSampleRate) == sampleRate &&
                property32(id, kAudioDevicePropertyDeviceIsAlive),
            "Nivrelune virtual device unavailable");
    CFStringRef actual = NULL;
    hardwareProperty(id, kAudioDevicePropertyDeviceUID, 0, NULL, &actual, sizeof actual);
    const bool same = actual && CFEqual(actual, uid);
    if (actual)
        CFRelease(actual);
    require(same, "virtual device UID mismatch");
    const AudioObjectPropertySelector selectors[] = {kAudioHardwarePropertyDefaultInputDevice,
                                                     kAudioHardwarePropertyDefaultOutputDevice,
                                                     kAudioHardwarePropertyDefaultSystemOutputDevice};
    for (size_t i = 0; i < sizeof selectors / sizeof selectors[0]; ++i)
        require(property32(system, selectors[i]) != id, "Nivrelune is a system default device");
    require(!property32(id, kAudioDevicePropertyDeviceIsRunningSomewhere), "Nivrelune virtual device is in use");
    return id;
}
void awaitSplitStart(AudioDeviceID id, const char *role) {
    require(!property32(id, kAudioDevicePropertyDeviceIsRunningSomewhere),
            "Nivrelune virtual device became busy before split test start");
    printf("READY %s\n", role);
    fflush(stdout);
    struct pollfd gate = {STDIN_FILENO, POLLIN, 0};
    require(poll(&gate, 1, 20000) == 1 && (gate.revents & POLLIN), "split test start timed out");
    char command = 0;
    require(read(STDIN_FILENO, &command, 1) == 1 && command == 'G', "split test start rejected");
}

typedef struct {
    Audio source;
    Audio captured;
    AudioUnit unit;
    bool running;
    float scratch[maxQuantum];
    atomic_size_t received, sent, sentSignal, receivedSignal;
    atomic_uint faults;
#ifdef NL_FILE_HAL_WORKER
    NLEngine *realtimeWorker;
#endif
} Duplex;

static size_t signalCount(const float *samples, size_t count) {
    size_t result = 0;
    for (size_t i = 0; i < count; ++i)
        result += fabsf(samples[i]) > signalThreshold;
    return result;
}

static OSStatus render(void *context, AudioUnitRenderActionFlags *unusedFlags, const AudioTimeStamp *unusedTime,
                       UInt32 unusedBus, UInt32 count, AudioBufferList *out) {
    (void)unusedFlags;
    (void)unusedTime;
    (void)unusedBus;
    Duplex *test = context;
    if (count > maxQuantum || !out || out->mNumberBuffers != 1 || !out->mBuffers[0].mData ||
        out->mBuffers[0].mNumberChannels != 1 || out->mBuffers[0].mDataByteSize < count * sizeof(float)) {
        ++test->faults;
        return kAudio_ParamError;
    }
    const size_t offset = atomic_load_explicit(&test->sent, memory_order_relaxed);
    const size_t copied = minSize((size_t)count, test->source.count - offset);
    float *pcm = out->mBuffers[0].mData;
#ifdef NL_FILE_HAL_WORKER
    if (test->realtimeWorker)
        renderWorker(test->realtimeWorker, test->source.samples + offset, pcm, (UInt32)copied);
    else
#endif
        if (copied)
        memcpy(pcm, test->source.samples + offset, copied * sizeof(float));
    memset(pcm + copied, 0, (count - copied) * sizeof(float));
    atomic_fetch_add_explicit(&test->sentSignal, signalCount(pcm, copied), memory_order_relaxed);
    atomic_store_explicit(&test->sent, offset + copied, memory_order_release);
    return noErr;
}

static OSStatus capture(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32 bus,
                        UInt32 count, AudioBufferList *unused) {
    (void)unused;
    Duplex *test = context;
    if (count > maxQuantum || !time) {
        ++test->faults;
        return kAudio_ParamError;
    }
    AudioBufferList buffers = {0};
    buffers.mNumberBuffers = 1;
    buffers.mBuffers[0] = (AudioBuffer){1, (UInt32)(count * sizeof(float)), test->scratch};
    const OSStatus status = AudioUnitRender(test->unit, flags, time, bus, count, &buffers);
    const AudioBuffer buffer = buffers.mBuffers[0];
    if (status || buffers.mNumberBuffers != 1 || buffer.mNumberChannels != 1 || !buffer.mData ||
        buffer.mDataByteSize < count * sizeof(float)) {
        ++test->faults;
        return status ? status : kAudio_ParamError;
    }
    const size_t offset = atomic_load_explicit(&test->received, memory_order_relaxed);
    const size_t copied = minSize((size_t)count, test->captured.count - offset);
    const float *pcm = buffer.mData;
    for (size_t i = 0; i < copied; ++i) {
        if (!isfinite(pcm[i]) || fabsf(pcm[i]) > 1.001f) {
            ++test->faults;
            return kAudio_ParamError;
        }
        test->captured.samples[offset + i] = pcm[i];
    }
    atomic_fetch_add_explicit(&test->receivedSignal, signalCount(pcm, copied), memory_order_relaxed);
    atomic_store_explicit(&test->received, offset + copied, memory_order_release);
    return noErr;
}

static void duplexStop(Duplex *test) {
    if (test->running) {
        AudioOutputUnitStop(test->unit);
        test->running = false;
    }
    if (test->unit) {
        AudioUnitUninitialize(test->unit);
        AudioComponentInstanceDispose(test->unit);
        test->unit = NULL;
    }
}
static void verifyRoute(Duplex *test, AudioDeviceID id) {
    AudioDeviceID actual = 0;
    UInt32 bytes = sizeof actual;
    require(!AudioUnitGetProperty(test->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                  &actual, &bytes) &&
                bytes == sizeof actual && actual == id,
            "AUHAL is not explicitly bound to Nivrelune virtual device");
}
static void duplexRun(Duplex *test, AudioDeviceID id, const char *splitRole) {
    const bool input = test->captured.count != 0, output = test->source.count != 0;
#define SET(key, scope, bus, value)                                                                                    \
    do {                                                                                                               \
        __typeof__(value) configured = (value);                                                                        \
        require(!AudioUnitSetProperty(test->unit, key, scope, bus, &configured, sizeof configured),                    \
                "configure virtual AUHAL");                                                                            \
    } while (0)
    const AudioComponentDescription description = {kAudioUnitType_Output, kAudioUnitSubType_HALOutput,
                                                   kAudioUnitManufacturer_Apple, 0, 0};
    const AudioComponent component = AudioComponentFindNext(NULL, &description);
    require(component && !AudioComponentInstanceNew(component, &test->unit), "create virtual AUHAL");
    SET(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, ((UInt32)input));
    SET(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, ((UInt32)output));
    SET(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, id);
    const AudioStreamBasicDescription format = {(Float64)sampleRate,
                                                kAudioFormatLinearPCM,
                                                kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                                                sizeof(float),
                                                1,
                                                sizeof(float),
                                                1,
                                                32,
                                                0};
    if (input) {
        SET(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, format);
        SET(kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
            ((AURenderCallbackStruct){capture, test}));
    }
    if (output) {
        SET(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, format);
        SET(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, ((AURenderCallbackStruct){render, test}));
    }
#undef SET
    verifyRoute(test, id);
    require(!AudioUnitInitialize(test->unit), "initialize virtual AUHAL");
    verifyRoute(test, id);
    if (splitRole) {
        awaitSplitStart(id, splitRole);
        verifyRoute(test, id);
    }
    require(!AudioOutputUnitStart(test->unit), "start virtual AUHAL");
    test->running = true;

    const uint64_t deadline = micros() + (splitRole ? 9000000 : 7000000);
    while (!atomic_load(&test->faults) &&
           (atomic_load(&test->received) < test->captured.count || atomic_load(&test->sent) < test->source.count) &&
           micros() < deadline) {
        delayMicros(20000);
        verifyRoute(test, id);
    }
    duplexStop(test);
    printf("virtual_tx_frames=%zu tx_signal_frames=%zu virtual_rx_frames=%zu rx_signal_frames=%zu faults=%u\n",
           atomic_load(&test->sent), atomic_load(&test->sentSignal), atomic_load(&test->received),
           atomic_load(&test->receivedSignal), atomic_load(&test->faults));
#ifdef NL_FILE_HAL_WORKER
    if (test->realtimeWorker)
        checkRealtimeWorker(test->realtimeWorker);
#endif
    require(!atomic_load(&test->faults) && atomic_load(&test->received) == test->captured.count &&
                atomic_load(&test->sent) == test->source.count,
            "incomplete virtual AUHAL transfer");
    require(!output || atomic_load(&test->sentSignal) > 1000, "no WAV signal at virtual writer");
    require(!input || atomic_load(&test->receivedSignal) > 1000, "no WAV signal at virtual reader");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        Audio source = {0}, captured = {0};
        Duplex test = {0};
#ifdef NL_FILE_HAL_WORKER
        NLEngine *realtime = NULL;
#endif
        @try {
            const bool selfTest = argc == 3 && !strcmp(argv[1], "--self-test");
            const bool splitRead = argc == 3 && !strcmp(argv[1], "--split-read");
            const bool splitRawWrite = argc == 3 && !strcmp(argv[1], "--split-write");
#ifdef NL_FILE_HAL_WORKER
            const bool processOnly = argc == 4 && !strcmp(argv[1], "--process-only");
            const bool withWorker = argc == 4 && !strcmp(argv[1], "--with-worker");
            const bool splitWorkerWrite = argc == 4 && !strcmp(argv[1], "--split-write-worker");
            const bool splitRealtimeWrite = argc == 4 && !strcmp(argv[1], "--split-write-realtime");
#else
            const bool processOnly = false, withWorker = false, splitWorkerWrite = false, splitRealtimeWrite = false;
#endif
            const bool splitWrite = splitRawWrite || splitWorkerWrite || splitRealtimeWrite;
            require(argc == 2 || selfTest || splitRead || splitWrite || processOnly || withWorker,
                    "usage: file-hal [--self-test | --split-read | --split-write | --process-only WORKER |"
                    " --with-worker WORKER | --split-write-worker WORKER | --split-write-realtime WORKER] "
                    "PINNED_VOICE_WAV");
            source = loadFixture(argv[argc - 1]);
            captured = audioCreate(splitWrite ? 0 : captureFrames + (splitRead ? splitStartAllowance : 0));
            if (selfTest) {
                const size_t delay = 384;
                memcpy(captured.samples + delay, source.samples, (source.count - delay) * sizeof(float));
                Audio silent = audioCreate(captureFrames);
                const bool valid = correlation(source, captured, 0) > .999 && correlation(source, silent, 0) == 0;
                audioDestroy(&silent);
                require(valid, "fixture correlation self-test failed");
                Audio splitCapture = audioCreate(captureFrames + splitStartAllowance);
                memcpy(splitCapture.samples + sampleRate, source.samples, source.count * sizeof(float));
                const bool splitValid = correlation(source, splitCapture, splitStartAllowance) > .999;
                audioDestroy(&splitCapture);
                require(splitValid, "split fixture correlation self-test failed");
                puts("PASS pinned WAV, delayed signal and silence rejection (no audio units)");
                return 0;
            }
#ifdef NL_FILE_HAL_WORKER
            if (processOnly || withWorker || splitWorkerWrite) {
                puts("OFFLINE worker pre-render on a sample clock");
                Audio processed = processFixture(source, argv[2]);
                audioDestroy(&source);
                source = processed;
                if (processOnly) {
                    puts("PASS production Timeline and worker (no audio units)");
                    return 0;
                }
            }
#endif
            const CFStringRef identifier = CFBundleGetIdentifier(CFBundleGetMainBundle());
            const CFStringRef expected = splitRead ? CFSTR("jp.nivrelune.test.reader") : CFSTR("jp.nivrelune.app");
            require(identifier && CFEqual(identifier, expected), "run inside the corresponding local test bundle");
            const AudioDeviceID device = checkedDevice();
            require([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] ==
                        AVAuthorizationStatusAuthorized,
                    "virtual input microphone permission is unavailable; this test does not request it");
#ifdef NL_FILE_HAL_WORKER
            if (splitRealtimeWrite) {
                const UInt32 quantum = property32(device, kAudioDevicePropertyBufferFrameSize);
                require(quantum && quantum <= maxQuantum, "invalid virtual output quantum");
                realtime = startWorker(source, argv[2], nl_target_blocks(sampleRate, quantum, quantum, NL_BATCH));
            }
            test.realtimeWorker = realtime;
#endif
            test.source = splitRead ? (Audio){0} : source;
            test.captured = captured;
            duplexRun(&test, device, splitRead ? "split-read" : (splitWrite ? "split-write" : NULL));
            if (splitWrite) {
                puts(splitRealtimeWrite ? "PASS real-time worker through installed virtual-only split writer"
                                        : "PASS installed virtual-only split writer");
                return 0;
            }
            const double score = correlation(source, captured, splitRead ? splitStartAllowance : 0);
            printf("file_correlation=%.4f\n", score);
            require(score > .90, "captured audio does not match the WAV");
            if (splitRead)
                puts("PASS installed virtual-only split reader");
            else
                puts(withWorker ? "PASS sample-clock worker output through installed virtual-only HAL"
                                : "PASS installed virtual-only file loopback");
            return 0;
        } @catch (NSException *error) {
            fprintf(stderr, "FAIL file-hal: %s\n", error.reason.UTF8String);
            return 1;
        } @finally {
            duplexStop(&test);
#ifdef NL_FILE_HAL_WORKER
            destroyEngine(&realtime);
#endif
            audioDestroy(&source);
            audioDestroy(&captured);
        }
    }
}

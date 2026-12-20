// In-process driver ABI smoke test of the actual bundle. No driver install or mic.
#include <CoreFoundation/CoreFoundation.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <assert.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

typedef void *(*Factory)(CFAllocatorRef, CFUUIDRef);
typedef float Audio[256];

static OSStatus properties_changed(AudioServerPlugInHostRef host, AudioObjectID id, UInt32 count,
                                    const AudioObjectPropertyAddress *addresses) {
    (void)host; (void)id; (void)count; (void)addresses;
    return noErr;
}
static void fetch(AudioServerPlugInDriverRef driver, AudioObjectID id, UInt32 selector, UInt32 scope,
                  void *result, UInt32 expectedSize) {
    AudioObjectPropertyAddress address = {selector, scope, 0};
    assert((*driver)->HasProperty(driver, id, getpid(), &address));
    UInt32 size = 0;
    assert(!(*driver)->GetPropertyDataSize(driver, id, getpid(), &address, 0, NULL, &size));
    assert(size == expectedSize);
    assert(!(*driver)->GetPropertyData(driver, id, getpid(), &address, 0, NULL, size, &size, result));
    assert(size == expectedSize);
}
#define FETCH(driver, id, selector, scope, result) fetch(driver, id, selector, scope, &(result), sizeof(result))

static void operation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 stream, UInt32 client,
                      UInt32 op, AudioServerPlugInIOCycleInfo *io, Audio buffer) {
    Boolean handles = false, inPlace = false;
    assert(!(*driver)->WillDoIOOperation(driver, device, client, op, &handles, &inPlace) && handles && inPlace);
    assert(!(*driver)->BeginIOOperation(driver, device, client, op, 256, io));
    assert(!(*driver)->DoIOOperation(driver, device, stream, client, op, 256, io, buffer, NULL));
    assert(!(*driver)->EndIOOperation(driver, device, client, op, 256, io));
}
static void expect(AudioServerPlugInDriverRef driver, AudioObjectID device, AudioObjectID mic, UInt32 client,
                   AudioServerPlugInIOCycleInfo *io, double stamp, const Audio expected) {
    Audio received;
    for (size_t i = 0; i < 256; ++i) received[i] = -1.0f;
    io->mInputTime.mSampleTime = stamp;
    operation(driver, device, mic, client, kAudioServerPlugInIOOperationReadInput, io, received);
    assert(!memcmp(received, expected, sizeof received));
}

int main(int argc, char **argv) {
    assert(argc == 2);
    void *bundle = dlopen(argv[1], RTLD_LOCAL | RTLD_NOW);
    if (!bundle) { fprintf(stderr, "%s\n", dlerror()); return 1; }
    Factory factory = (Factory)dlsym(bundle, "NivreluneFactory");
    assert(factory);
    AudioServerPlugInDriverRef d = factory(NULL, kAudioServerPlugInTypeUUID);
    assert(d && *d);
    assert(!factory(NULL, kAudioServerPlugInDriverInterfaceUUID));
    void *iface = NULL;
    assert((*d)->QueryInterface(d, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &iface) == S_OK);
    assert(iface == d);
    AudioServerPlugInHostInterface fake = {0};
    fake.PropertiesChanged = properties_changed;
    assert(!(*d)->Initialize(d, &fake));

    const UInt32 global = kAudioObjectPropertyScopeGlobal;
    const UInt32 input = kAudioObjectPropertyScopeInput, output = kAudioObjectPropertyScopeOutput;
    AudioObjectID device, mic, sink;
    FETCH(d, kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList, global, device);
    FETCH(d, device, kAudioDevicePropertyStreams, input, mic);
    FETCH(d, device, kAudioDevicePropertyStreams, output, sink);
    assert(mic && sink && mic != sink);
    UInt32 allowed = 1;
    FETCH(d, device, kAudioDevicePropertyDeviceCanBeDefaultDevice, output, allowed);
    assert(!allowed);
    UInt32 period = 0;
    FETCH(d, device, kAudioDevicePropertyZeroTimeStampPeriod, global, period);
    assert(period >= 10923);
    CFStringRef uid;
    FETCH(d, device, kAudioDevicePropertyDeviceUID, global, uid);
    assert(CFEqual(uid, CFSTR("jp.nivrelune.mic")));
    CFRelease(uid);
    AudioStreamBasicDescription format;
    FETCH(d, mic, kAudioStreamPropertyPhysicalFormat, global, format);
    assert(format.mSampleRate == 48000 && format.mChannelsPerFrame == 1 &&
           format.mBitsPerChannel == 32 && format.mFormatFlags == kAudioFormatFlagsNativeFloatPacked);

    AudioServerPlugInClientInfo writer = {8, getpid(), 1, CFSTR("jp.nivrelune.app")};
    AudioServerPlugInClientInfo other = {9, getpid(), 1, CFSTR("example.unrelated")};
    AudioServerPlugInClientInfo *clients[] = {&other, &writer};
    for (size_t i = 0; i < 2; ++i) {
        assert(!(*d)->AddDeviceClient(d, device, clients[i]));
        assert(!(*d)->StartIO(d, device, clients[i]->mClientID));
    }
    AudioServerPlugInClientInfo second = {10, getpid(), 1, CFSTR("jp.nivrelune.app")};
    assert(!(*d)->AddDeviceClient(d, device, &second));
    assert((*d)->StartIO(d, device, second.mClientID) != noErr);
    assert(!(*d)->RemoveDeviceClient(d, device, &second));
    Float64 sample;
    UInt64 tick, seed;
    assert(!(*d)->GetZeroTimeStamp(d, device, writer.mClientID, &sample, &tick, &seed));
    assert(tick && seed && sample >= 0 && (uint64_t)sample % period == 0);

    Audio signal, noise, silence = {0};
    for (size_t i = 0; i < 256; ++i) { signal[i] = 0.25f; noise[i] = 0.75f; }
    AudioServerPlugInIOCycleInfo io = {0};
    io.mInputTime.mFlags = io.mOutputTime.mFlags = kAudioTimeStampSampleTimeValid;
    io.mOutputTime.mSampleTime = 512;
#define WRITE(sender, buffer, op) operation(d, device, sink, sender, op, &io, buffer)
#define EXPECT(stamp, buffer) expect(d, device, mic, other.mClientID, &io, stamp, buffer)
    WRITE(other.mClientID, noise, kAudioServerPlugInIOOperationProcessOutput);
    EXPECT(512, silence);
    WRITE(writer.mClientID, signal, kAudioServerPlugInIOOperationProcessOutput);
    WRITE(other.mClientID, noise, kAudioServerPlugInIOOperationProcessOutput);
    WRITE(0, noise, kAudioServerPlugInIOOperationWriteMix);
    float guard = 0.25f;
    assert((*d)->DoIOOperation(d, device, mic, other.mClientID, kAudioServerPlugInIOOperationReadInput,
                               UINT32_MAX, &io, &guard, NULL) != noErr);
    assert(guard == 0.25f);
    // Defensive malformed C callers must receive silence and errors.
    const AudioServerPlugInIOCycleInfo *volatile missingCycle = NULL;
    Audio invalidTime;
    for (size_t i = 0; i < 256; ++i) invalidTime[i] = 0.25f;
    assert(!(*d)->DoIOOperation(d, device, mic, other.mClientID, kAudioServerPlugInIOOperationReadInput,
                                256, missingCycle, invalidTime, NULL));
    assert(!memcmp(invalidTime, silence, sizeof invalidTime));
    const AudioObjectPropertyAddress *volatile missingAddress = NULL;
    assert(!(*d)->HasProperty(d, mic, getpid(), missingAddress));
    UInt32 badPropertySize = 0;
    assert((*d)->GetPropertyDataSize(d, mic, getpid(), missingAddress, 0, NULL, &badPropertySize) != noErr);
    io.mInputTime.mFlags = 0;
    EXPECT(512, silence);
    io.mInputTime.mFlags = kAudioTimeStampSampleTimeValid;
    EXPECT(256, silence);
    EXPECT(512, signal);
    EXPECT(512, signal);
    EXPECT(768, silence);
    assert(!(*d)->StopIO(d, device, writer.mClientID));
    EXPECT(512, silence);
    assert(!(*d)->StartIO(d, device, writer.mClientID));
    EXPECT(512, silence);
    WRITE(writer.mClientID, signal, kAudioServerPlugInIOOperationProcessOutput);
    EXPECT(512, signal);
    AudioObjectPropertyAddress enabled = {kAudioStreamPropertyIsActive, global, 0};
    for (UInt32 value = 0; value <= 1; ++value) {
        assert(!(*d)->SetPropertyData(d, mic, getpid(), &enabled, 0, NULL, sizeof(value), &value));
        EXPECT(512, silence);
    }
    for (size_t i = 0; i < 2; ++i) {
        assert(!(*d)->StopIO(d, device, clients[i]->mClientID));
        assert(!(*d)->RemoveDeviceClient(d, device, clients[i]));
    }
    (*d)->Release(d);
    (*d)->Release(d);
    puts("PASS actual HAL bundle export and ABI: properties, clock, writer filter, timeline and IO lifecycle");
    return 0;
}

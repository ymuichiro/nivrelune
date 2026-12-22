// Live acceptance harness. Never linked into the app. Public fixture playback,
// accessibility actions on one app and AUHAL reads on one virtual device.
// No raw audio, accessibility content, diagnostics or device IDs are logged.
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <AudioUnit/AudioUnit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <Security/Security.h>
#include <libproc.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdatomic.h>
#include <errno.h>
#include <math.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <stdbool.h>

NSString *const bundleID = @"jp.nivrelune.app";
NSString *const appPath = @"/Applications/Nivrelune.app";
volatile sig_atomic_t interrupted = 0;
void onSignal(int unused) {
    (void)unused;
    interrupted = 1;
}
void require(bool ok, const char *reason) {
    if (!ok)
        @throw [NSException exceptionWithName:@"LiveTest" reason:[NSString stringWithUTF8String:reason] userInfo:nil];
}
double now() { return NSProcessInfo.processInfo.systemUptime; }
void pump(double seconds) {
    double until = now() + seconds;
    while (now() < until) {
        require(!interrupted, "interrupted");
        @autoreleasepool {
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.03]];
        }
    }
}
static void waitFor(bool (^predicate)(void), const char *reason, double timeout) {
    double until = now() + timeout;
    do {
        @autoreleasepool {
            if (predicate())
                return;
        }
        pump(0.08);
    } while (now() < until);
    require(false, reason);
}

static bool getProperty(AudioObjectID id, AudioObjectPropertySelector selector, void *value, UInt32 size) {
    UInt32 bytes = size;
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(id, &address, 0, NULL, &bytes, value) == noErr && bytes == size;
}
#define getProp(id, sel, value) getProperty(id, sel, &(value), sizeof(value))
static UInt32 prop32(AudioObjectID id, AudioObjectPropertySelector selector) {
    UInt32 value = 0;
    require(getProp(id, selector, value), "Core Audio property unavailable");
    return value;
}
static Float64 propDouble(AudioObjectID id, AudioObjectPropertySelector selector) {
    Float64 value = 0;
    require(getProp(id, selector, value), "Core Audio property unavailable");
    return value;
}
AudioDeviceID virtualMic() {
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal,
                                    kAudioObjectPropertyElementMain};
    CFStringRef uid = CFSTR("jp.nivrelune.mic");
    AudioDeviceID id = kAudioObjectUnknown;
    UInt32 bytes = sizeof(id);
    require(!AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof(uid), &uid, &bytes, &id) &&
                bytes == sizeof(id),
            "HAL UID query failed");
    return id;
}
UInt32 speakerTransport(AudioDeviceID id) {
    UInt32 alive = 0, transport = 0, bytes = 0;
    const AudioObjectPropertyAddress streams = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput,
                                                kAudioObjectPropertyElementMain};
    if (!id || !getProp(id, kAudioDevicePropertyDeviceIsAlive, alive) || !alive ||
        !getProp(id, kAudioDevicePropertyTransportType, transport) ||
        (transport != kAudioDeviceTransportTypeBuiltIn && transport != kAudioDeviceTransportTypeUSB) ||
        AudioObjectGetPropertyDataSize(id, &streams, 0, NULL, &bytes) != noErr || bytes == 0)
        return 0;
    return transport;
}
AudioDeviceID fixtureOutput() {
    AudioDeviceID primary = kAudioObjectUnknown;
    require(getProp(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, primary) &&
                speakerTransport(primary),
            "select local built-in or USB speakers before playing the test fixture");
    return primary;
}
NSString *outputUID(AudioDeviceID device) {
    CFStringRef uid = NULL;
    return getProp(device, kAudioDevicePropertyDeviceUID, uid) ? CFBridgingRelease(uid) : nil;
}
bool fixtureRouteAvailable(AVAudioPlayer *player, AudioDeviceID device, NSString *uid) {
    return speakerTransport(device) && [outputUID(device) isEqualToString:uid] &&
           [player.currentDevice isEqualToString:uid];
}
@interface FixturePlayback : NSObject
- (void)start:(NSString *)audio;
- (void)verify;
- (void)stop;
@end

@implementation FixturePlayback {
    AudioDeviceID device;
    NSString *uid;
    AVAudioPlayer *player;
    NSTimer *monitor;
}
- (instancetype)init {
    self = [super init];
    if (self) {
        device = fixtureOutput();
        uid = outputUID(device);
    }
    return self;
}
- (void)dealloc {
    [self stop];
}
- (void)start:(NSString *)audio {
    require(uid.length, "local audio output UID unavailable");
    player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:audio] error:NULL];
    player.numberOfLoops = -1;
    player.volume = 0.7f;
    player.currentDevice = uid;
    require(fixtureRouteAvailable(player, device, uid) && [player prepareToPlay] &&
                fixtureRouteAvailable(player, device, uid) && [player play],
            "fixture playback unavailable on local output");
    AVAudioPlayer *watchedPlayer = player;
    AudioDeviceID watchedDevice = device;
    NSString *watchedUID = uid;
    monitor =
        [NSTimer scheduledTimerWithTimeInterval:0.1
                                        repeats:YES
                                          block:^(NSTimer *timer) {
                                            if (!fixtureRouteAvailable(watchedPlayer, watchedDevice, watchedUID)) {
                                                [watchedPlayer stop];
                                                [timer invalidate];
                                            }
                                          }];
}
- (void)verify {
    require(monitor.isValid && player.playing && fixtureRouteAvailable(player, device, uid),
            "fixture playback stopped or local output unavailable");
}
- (void)stop {
    [monitor invalidate];
    [player stop];
}
@end

// SPSC counters. The callback retains aggregate counts only.
typedef struct {
    uint64_t frames, audible, nonzero, faults, gaps;
} Counts;
enum { readerLimit = 16384 };
typedef struct {
    AudioUnit unit;
    float pcm[readerLimit];
    atomic_uint_fast64_t frames, audible, nonzero, faults, gaps;
    double next;
} Reader;

static Counts readerCounts(const Reader *r) {
    return (Counts){atomic_load(&r->frames), atomic_load(&r->audible), atomic_load(&r->nonzero),
                    atomic_load(&r->faults), atomic_load(&r->gaps)};
}
static void readerStop(Reader *r) {
    if (r->unit) {
        AudioOutputUnitStop(r->unit);
        AudioUnitUninitialize(r->unit);
        AudioComponentInstanceDispose(r->unit);
        r->unit = NULL;
    }
}
static OSStatus readerRead(void *ctx, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *stamp, UInt32 bus,
                           UInt32 count, AudioBufferList *unused) {
    (void)unused;
    Reader *r = ctx;
    if (count > readerLimit || !stamp) {
        ++r->faults;
        return kAudio_ParamError;
    }
    AudioBufferList buffers = {0};
    buffers.mNumberBuffers = 1;
    buffers.mBuffers[0] = (AudioBuffer){1, (UInt32)(count * sizeof(float)), r->pcm};
    OSStatus status = AudioUnitRender(r->unit, flags, stamp, bus, count, &buffers);
    AudioBuffer b = buffers.mBuffers[0];
    if (status || !b.mData || b.mDataByteSize < count * sizeof(float)) {
        ++r->faults;
        return status ? status : kAudio_ParamError;
    }
    if ((stamp->mFlags & kAudioTimeStampSampleTimeValid) && isfinite(stamp->mSampleTime)) {
        if (r->next >= 0 && fabs(stamp->mSampleTime - r->next) > 0.5)
            ++r->gaps;
        r->next = stamp->mSampleTime + count;
    } else
        ++r->faults;
    const float *samples = b.mData;
    uint64_t signal = 0, unmuted = 0;
    for (UInt32 i = 0; i < count; ++i) {
        float v = fabsf(samples[i]);
        if (!isfinite(v) || v > 1.001f)
            ++r->faults;
        if (v > 1.e-4f)
            ++signal;
        if (v > 0.f)
            ++unmuted;
    }
    r->audible += signal;
    r->nonzero += unmuted;
    r->frames += count;
    return noErr;
}
static void readerStart(Reader *r, AudioDeviceID id, Float64 rate, bool physical);
static void readerStartVirtual(Reader *r, AudioDeviceID id) {
    require(id && prop32(id, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeVirtual &&
                propDouble(id, kAudioDevicePropertyNominalSampleRate) == 48000,
            "missing 48 kHz virtual mic, check driver installation");
    readerStart(r, id, 48000, false);
    waitFor(
        ^bool {
          return atomic_load(&r->frames) > 12000;
        },
        "no virtual mic callbacks, check Terminal microphone access", 10);
}
static bool readerStartPhysicalDefault(Reader *r) {
    @try {
        const AudioDeviceID id = prop32(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice);
        if (!id)
            return false;
        const UInt32 transport = prop32(id, kAudioDevicePropertyTransportType);
        if (transport != kAudioDeviceTransportTypeBuiltIn && transport != kAudioDeviceTransportTypeUSB)
            return false;
        const Float64 rate = propDouble(id, kAudioDevicePropertyNominalSampleRate);
        if (!isfinite(rate) || rate < 8000 || rate > 192000)
            return false;
        readerStart(r, id, rate, true);
        return true;
    } @catch (NSException *exception) {
        (void)exception;
        readerStop(r);
        return false;
    }
}
static void readerStart(Reader *r, AudioDeviceID id, Float64 rate, bool physical) {
    AudioComponentDescription desc = {kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple,
                                      0, 0};
    AudioComponent c = AudioComponentFindNext(NULL, &desc);
    require(c && !AudioComponentInstanceNew(c, &r->unit), "create AUHAL receiver");
    r->next = -1;
#define SET(key, scope, element, value)                                                                                \
    do {                                                                                                               \
        __typeof__(value) configured = (value);                                                                        \
        require(!AudioUnitSetProperty(r->unit, key, scope, element, &configured, sizeof(configured)),                  \
                "configure AUHAL receiver");                                                                           \
    } while (0)
    SET(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, ((UInt32)1));
    SET(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, ((UInt32)0));
    SET(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, id);
    AudioStreamBasicDescription fmt = {0};
    fmt.mSampleRate = rate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    fmt.mBytesPerPacket = fmt.mBytesPerFrame = sizeof(float);
    fmt.mFramesPerPacket = fmt.mChannelsPerFrame = 1;
    fmt.mBitsPerChannel = 32;
    SET(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, fmt);
    if (physical) {
        AudioStreamBasicDescription native = {0};
        UInt32 bytes = sizeof(native);
        require(
            !AudioUnitGetProperty(r->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &native, &bytes),
            "read physical mic format");
        if (native.mChannelsPerFrame > 1)
            SET(kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1, ((SInt32)0));
    }
    SET(kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
        ((AURenderCallbackStruct){readerRead, r}));
#undef SET
    require(!AudioUnitInitialize(r->unit) && !AudioOutputUnitStart(r->unit), "start AUHAL receiver");
}
static void readerObserve(Reader *r, bool silence, unsigned seconds, FixturePlayback *fixture, const Reader *physical) {
    pump(0.4); // Allow already submitted HAL quanta to drain.
    Counts initial = readerCounts(r), previous = initial;
    Counts previousPhysical = physical ? readerCounts(physical) : ((Counts){0});
    double begin = now(), nextReport = begin + 60;
    while (now() - begin < (double)seconds) {
        pump(1.0);
        if (fixture)
            [fixture verify];
        const Counts current = readerCounts(r);
        const Counts currentPhysical = physical ? readerCounts(physical) : ((Counts){0});
        @try {
            require(current.frames - previous.frames >= 40000, "virtual mic callbacks stalled");
            require(!current.faults && current.gaps == initial.gaps, "AUHAL sample discontinuity or invalid output");
            if (silence)
                require(current.nonzero == initial.nonzero, "audio leak while muted or app inactive");
            else
                require(current.audible - previous.audible > 100,
                        "no signal, check playback volume, input selection and mic permissions");
        } @catch (NSException *exception) {
            (void)exception;
            if (fixture) {
                printf("DIAG virtual_frames=%llu virtual_audible=%llu\n",
                       (unsigned long long)(current.frames - previous.frames),
                       (unsigned long long)(current.audible - previous.audible));
                if (physical)
                    printf("DIAG physical_frames=%llu physical_audible=%llu physical_faults=%llu\n",
                           (unsigned long long)(currentPhysical.frames - previousPhysical.frames),
                           (unsigned long long)(currentPhysical.audible - previousPhysical.audible),
                           (unsigned long long)(currentPhysical.faults - previousPhysical.faults));
                else
                    puts("DIAG physical_input=unavailable");
            }
            @throw;
        }
        previous = current;
        previousPhysical = currentPhysical;
        if (now() >= nextReport) {
            printf("soak seconds=%d / %u\n", (int)(now() - begin), seconds);
            nextReport += 60;
        }
    }
    printf("PASS virtual input %s seconds=%u frames=%llu gaps=0\n", silence ? "silent" : "active", seconds,
           (unsigned long long)(previous.frames - initial.frames));
}

id attr(id element, CFStringRef key) {
    if (!element)
        return nil;
    CFTypeRef result = NULL;
    if (AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element, key, &result) != kAXErrorSuccess)
        return nil;
    return CFBridgingRelease(result);
}
bool matches(id element, NSString *key) {
    if ([key hasPrefix:@"nl."])
        return [attr(element, kAXIdentifierAttribute) isEqual:key];
    return [attr(element, kAXTitleAttribute) isEqual:key] || [attr(element, kAXDescriptionAttribute) isEqual:key] ||
           [attr(element, kAXValueAttribute) isEqual:key];
}
id lookup(id element, NSString *key, int depth) {
    if (!element || depth > 14)
        return nil;
    if (matches(element, key))
        return element;
    for (id child in attr(element, kAXChildrenAttribute)) {
        id found = lookup(child, key, depth + 1);
        if (found)
            return found;
    }
    return nil;
}
bool enabled(id element) {
    id value = attr(element, kAXEnabledAttribute);
    return value && [value boolValue];
}
void press(id element) {
    require(element && AXUIElementPerformAction((__bridge AXUIElementRef)element, kAXPressAction) == kAXErrorSuccess,
            "control could not be pressed");
    pump(.25);
}
void launch() {
    NSURL *url = [NSURL fileURLWithPath:appPath isDirectory:YES];
    [NSWorkspace.sharedWorkspace openApplicationAtURL:url
                                        configuration:NSWorkspaceOpenConfiguration.configuration
                                    completionHandler:nil];
}
bool expectedAppLocation(NSRunningApplication *app) {
    NSString *personal = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/jp.nivrelune.app/Updates/Nivrelune.app"];
    return app && [app.bundleIdentifier isEqual:bundleID] &&
        ([app.bundleURL.path isEqual:appPath] || [app.bundleURL.path isEqual:personal]);
}
bool validAppLocation(NSRunningApplication *app) {
    if (!expectedAppLocation(app))
        return false;
    if ([app.bundleURL.path isEqual:appPath])
        return true;
    NSBundle *seed = [NSBundle bundleWithPath:appPath];
    NSBundle *copy = [NSBundle bundleWithURL:app.bundleURL];
    if (![copy.bundleIdentifier isEqual:bundleID] ||
        ![[copy objectForInfoDictionaryKey:@"CFBundleVersion"] isEqual:[seed objectForInfoDictionaryKey:@"CFBundleVersion"]])
        return false;
    SecStaticCodeRef original = NULL;
    SecStaticCodeRef candidate = NULL;
    SecRequirementRef requirement = NULL;
    bool valid = SecStaticCodeCreateWithPath((__bridge CFURLRef)seed.bundleURL, kSecCSDefaultFlags, &original) == errSecSuccess &&
        SecCodeCopyDesignatedRequirement(original, kSecCSDefaultFlags, &requirement) == errSecSuccess &&
        SecStaticCodeCreateWithPath((__bridge CFURLRef)app.bundleURL, kSecCSDefaultFlags, &candidate) == errSecSuccess &&
        SecStaticCodeCheckValidity(candidate, kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSNoNetworkAccess, requirement) == errSecSuccess;
    if (requirement) CFRelease(requirement);
    if (candidate) CFRelease(candidate);
    if (original) CFRelease(original);
    return valid;
}
NSRunningApplication *running() {
    NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:bundleID];
    require(apps.count <= 1, "multiple copies of Nivrelune are running");
    NSRunningApplication *app = apps.firstObject;
    require(!app || validAppLocation(app), "unexpected application location or identity");
    return app;
}
bool isWorker(pid_t pid, pid_t parent) {
    if (pid < 2 || parent < 2)
        return false;
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:parent];
    if (!expectedAppLocation(app))
        return false;
    NSString *cpu = [app.bundleURL.path stringByAppendingPathComponent:@"Contents/MacOS/NivreluneWorker"];
    NSString *mlx = [app.bundleURL.path stringByAppendingPathComponent:@"Contents/MacOS/NivreluneWorkerMLX"];
    struct proc_bsdinfo p = {0};
    char path[PROC_PIDPATHINFO_MAXSIZE] = {0};
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &p, sizeof(p)) == sizeof(p) && p.pbi_ppid == (uint32_t)parent &&
           p.pbi_uid == geteuid() && proc_pidpath(pid, path, sizeof(path)) > 0 &&
           (!strcmp(path, cpu.fileSystemRepresentation) || !strcmp(path, mlx.fileSystemRepresentation));
}
pid_t childWorker(pid_t parent) {
    pid_t children[128] = {0};
    int count = proc_listchildpids(parent, children, sizeof(children));
    require(count >= 0, "cannot inspect test app children");
    pid_t result = 0;
    for (size_t i = 0; i < 128; ++i) {
        pid_t pid = children[i];
        if (!isWorker(pid, parent))
            continue;
        require(!result, "ambiguous worker process");
        result = pid;
    }
    return result;
}
@interface UI : NSObject
- (id)find:(NSString *)key;
- (id)get:(NSString *)key;
- (id)get:(NSString *)key timeout:(double)timeout;
- (void)controls;
- (void)start;
- (void)stop;
- (void)streaming:(bool)value;
- (pid_t)worker;
- (void)live;
- (void)resume;
- (pid_t)crash;
- (void)cancelRecovery;
- (void)cleanup;
@end
@implementation UI {
    NSRunningApplication *app;
    id ax;
}
- (void)dealloc {
    [self cleanup];
}
- (void)cleanup {
    if (app && !app.terminated)
        [app terminate];
    app = nil;
    ax = nil;
}
- (id)find:(NSString *)key {
    for (id window in attr(ax, kAXWindowsAttribute)) {
        id hit = lookup(window, key, 0);
        if (hit)
            return hit;
    }
    id hit = lookup(attr(ax, kAXFocusedWindowAttribute), key, 0);
    if (hit)
        return hit;
    hit = lookup(attr(ax, kAXExtrasMenuBarAttribute), key, 0);
    if (hit)
        return hit;
    return lookup(ax, key, 0);
}
- (id)get:(NSString *)key {
    return [self get:key timeout:10];
}
- (id)get:(NSString *)key timeout:(double)timeout {
    __block id target = nil;
    waitFor(
        ^bool {
          target = [self find:key];
          return target != nil;
        },
        "expected accessibility label missing", timeout);
    return target;
}
- (void)controls {
    if (![self find:@"nl.separate"])
        launch();
    [self get:@"nl.separate"];
}
- (void)start {
    require(!running(), "quit Nivrelune before live testing");
    launch();
    waitFor(
        ^bool {
          self->app = running();
          return self->app && self->app.finishedLaunching;
        },
        "app launch", 30);
    ax = CFBridgingRelease(AXUIElementCreateApplication(app.processIdentifier));
    require(ax != nil, "AX application unavailable");
    puts("Allow microphone access for Nivrelune. Do not click other controls while testing.");
    pump(1);
    launch();
    waitFor(
        ^bool {
          return [self find:@"nl.separate"] != nil;
        },
        "application controls not found", 60);
    [self controls];
}
- (void)stop {
    [self controls];
    press([self get:@"終了"]);
    waitFor(
        ^bool {
          return self->app.terminated && !running();
        },
        "application did not exit", 10);
    app = nil;
    ax = nil;
}
- (void)streaming:(bool)value {
    NSString *expected = value ? @"音声処理を停止" : @"音声処理を開始";
    id button = [self get:@"nl.streaming"];
    if (!matches(button, expected))
        press(button);
    waitFor(
        ^bool {
          return matches([self find:@"nl.streaming"], expected);
        },
        "streaming state did not change", 90);
}
- (pid_t)worker {
    return childWorker(app.processIdentifier);
}
- (void)live {
    waitFor(
        ^bool {
          return matches([self find:@"nl.separate"], @"分離をオフにする") && [self worker] > 1;
        },
        "separation did not become active", 25);
}
- (void)resume {
    id button = [self get:@"nl.separate"];
    require(matches(button, @"分離を再開") && enabled(button), "manual resume unavailable");
    press(button);
    [self live];
}
- (pid_t)crash {
    [self live];
    pid_t pid = [self worker];
    require(!app.terminated && isWorker(pid, app.processIdentifier) && kill(pid, SIGKILL) == 0,
            "failed to kill verified test worker");
    waitFor(
        ^bool {
          return matches([self find:@"nl.separate"], @"自動復旧を中止");
        },
        "failed to enter automatic recovery on worker exit", 10);
    return pid;
}
- (void)cancelRecovery {
    id button = [self get:@"nl.separate"];
    require(matches(button, @"自動復旧を中止") && enabled(button), "automatic recovery cancel unavailable");
    press(button);
    waitFor(
        ^bool {
          return ![self worker] && matches([self find:@"nl.separate"], @"分離を再開");
        },
        "failed to cancel automatic recovery", 10);
}
@end

void permissions() {
    NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt : @YES};
    require(AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts),
            "enable Accessibility for the terminal and restart it");
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                                 completionHandler:^(BOOL granted) {
                                   (void)granted;
                                 }];
        waitFor(
            ^bool {
              return [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] !=
                     AVAuthorizationStatusNotDetermined;
            },
            "microphone permission timed out", 60);
    }
    require([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized,
            "allow microphone access for the test terminal");
}
// Query existence only, never ask for the key bytes. A locked or unavailable
// keychain is a failure, not evidence that the user's existing key is absent.
bool hasKey(NSString *service, NSString *account) {
    NSDictionary *query = @{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : service,
        (__bridge id)kSecAttrAccount : account
    };
    OSStatus code = SecItemCopyMatching((__bridge CFDictionaryRef)query, NULL);
    require(code == errSecSuccess || code == errSecItemNotFound, "cannot verify voice Keychain item");
    return code == errSecSuccess;
}
bool hasVoiceKey() { return hasKey(@"jp.nivrelune.app.voice", @"v2"); }
void execute(NSString *audio, unsigned duration) {
    NSString *profile =
        [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/jp.nivrelune.app/voice.v2"];
    bool (^absent)(void) = ^bool {
      struct stat s = {0};
      return lstat(profile.fileSystemRepresentation, &s) != 0 && errno == ENOENT;
    };
    require(absent() && !running() && !hasVoiceKey(),
            "use a test user with no existing voice profile or key and quit Nivrelune");
    permissions();
    FixturePlayback *fixture = [FixturePlayback new];
    Reader capture = {0}, physical = {0};
    UI *ui = [UI new];
    @try {
        readerStartVirtual(&capture, virtualMic());
        readerObserve(&capture, true, 1, nil, NULL);
        [ui start];
        require(absent() && ![ui find:@"nl.delete"], "existing enrollment detected, stopping");
        require(matches([ui get:@"nl.streaming"], @"音声処理を開始") && ![ui worker],
                "streaming started before explicit consent");
        readerObserve(&capture, true, 1, nil, NULL);
        [ui streaming:true];
        waitFor(
            ^bool {
              return [ui find:@"周囲の声も届きます"] != nil;
            },
            "check input permissions and physical microphone", 90);
        require(!enabled([ui get:@"nl.separate"]), "separation enabled before enrollment");
        [fixture start:audio];
        const bool physicalAvailable = readerStartPhysicalDefault(&physical);
        Reader *capturePtr = &capture;
        Reader *physicalPtr = physicalAvailable ? &physical : NULL;
        void (^observe)(bool, unsigned) = ^(bool silence, unsigned seconds) {
          readerObserve(capturePtr, silence, seconds, fixture, physicalPtr);
        };
        observe(false, 3);
        [ui streaming:false];
        observe(true, 2);
        require(![ui worker], "worker remained after streaming stop");
        puts("PASS unregistered raw route and stopped silence");
        press([ui get:@"nl.register"]);
        press([ui get:@"開始"]);
        press([ui get:@"中止"]);
        require(absent(), "cancelled registration saved a profile");
        press([ui get:@"開始"]);
        observe(true, 1);
        press([ui get:@"完了" timeout:90]);
        require(!absent() && hasVoiceKey(), "registration or voice key did not persist");
        [ui controls];
        require(![ui worker] && matches([ui get:@"nl.streaming"], @"音声処理を開始"),
                "registration left streaming running");
        observe(true, 1);
        [ui streaming:true];
        // A previous failed enrollment can leave the manual-resume latch set.
        if (matches([ui get:@"nl.separate"], @"分離を再開"))
            [ui resume];
        [ui live];
        observe(false, 3);
        pid_t failedWorker = [ui crash];
        observe(false, 3);
        [ui live];
        require([ui worker] != failedWorker, "worker was not replaced during recovery");
        [ui crash];
        [ui cancelRecovery];
        observe(false, 3);
        require(![ui worker], "unexpected restart after cancellation");
        [ui resume];
        [ui crash];
        [ui streaming:false];
        observe(true, 5);
        require(![ui worker], "worker remained after streaming stop");
        [ui streaming:true];
        if (matches([ui get:@"nl.separate"], @"分離を再開"))
            [ui resume];
        [ui live];
        observe(false, 2);
        [ui stop];
        observe(true, 1);
        [ui start];
        require(![ui worker] && matches([ui get:@"nl.streaming"], @"音声処理を開始"), "stream resumed on launch");
        observe(true, 1);
        [ui streaming:true];
        if (matches([ui get:@"nl.separate"], @"分離を再開"))
            [ui resume];
        [ui live];
        pid_t pid = [ui worker];
        require(pid > 1, "missing worker before soak");
        puts("PASS enrollment persistence, raw fallback, automatic CPU recovery, manual cancellation and explicit "
             "start and stop");
        observe(false, duration);
        require([ui worker] == pid, "worker stopped during soak");
        [ui controls];
        [ui live];
        [ui streaming:false];
        press([ui get:@"nl.delete"]);
        [ui get:@"キャンセル"];
        press([ui get:@"削除"]);
        waitFor(absent, "test profile still present", 10);
        waitFor(
            ^bool {
              return !hasVoiceKey();
            },
            "test key remains after deletion", 10);
        [ui controls];
        require(!enabled([ui get:@"nl.separate"]) && ![ui worker], "separation active after deletion");
        [ui stop];
        [fixture stop];
        readerStop(&physical);
        readerObserve(&capture, true, 1, nil, NULL);
        [ui start];
        require(![ui find:@"nl.delete"] && !enabled([ui get:@"nl.separate"]) && ![ui worker],
                "deleted registration still available after relaunch");
        [ui stop];
        puts("PASS profile deletion, relaunch and silent shutdown");
    } @finally {
        [fixture stop];
        readerStop(&physical);
        readerStop(&capture);
        [ui cleanup];
    }
}
int main(int argc, char **argv) {
    @autoreleasepool {
        @try {
            setbuf(stdout, NULL);
            struct rlimit noCore = {0, 0};
            require(setrlimit(RLIMIT_CORE, &noCore) == 0, "cannot disable core dumps");
            signal(SIGINT, onSignal);
            signal(SIGTERM, onSignal);
            if (argc == 2 && !strcmp(argv[1], "check-uninstalled")) {
                require(!virtualMic(), "virtual mic remains after driver removal");
                require(!hasVoiceKey(), "voice key remains after uninstall");
                require(!hasKey(@"jp.nivrelune.app.development", @"enrollment") &&
                            !hasKey(@"jp.nivrelune.app.development", @"comparison"),
                        "legacy recording key remains after uninstall");
                puts("PASS virtual mic removed");
                return 0;
            }
            require(argc == 4 && (!strcmp(argv[1], "full") || !strcmp(argv[1], "quick")) &&
                        !strcmp(argv[2], "--live") && getuid() != 0,
                    "explicit live test mode required");
            execute([NSString stringWithUTF8String:argv[3]], !strcmp(argv[1], "full") ? 1800 : 10);
            return 0;
        } @catch (NSException *error) {
            fprintf(stderr, "FAIL live: %s\n", error.reason.UTF8String);
            return 1;
        }
    }
}

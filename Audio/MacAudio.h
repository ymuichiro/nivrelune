#pragma once
#include <AudioUnit/AudioUnit.h>
#include <CoreAudio/CoreAudio.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NLEngine NLEngine;
#define NL_MAC_MAX_FRAMES 16384u

// Swift configures the device and AUHAL instances. The engine then retains the
// opaque Swift session while Rust services native real-time callbacks.
int32_t nl_mac_attach(NLEngine *engine, AudioUnit mic, void *session,
                      double inputRate, uint32_t inputFrames, uint32_t outputFrames,
                      int32_t muted, void (*close)(void *session));
void *nl_mac_session(NLEngine *engine);
int32_t nl_mac_rate_changed(NLEngine *engine);
int32_t nl_mac_input_failed(NLEngine *engine);
AURenderCallback nl_mac_capture_callback(void);
AURenderCallback nl_mac_render_callback(void);
AudioObjectPropertyListenerProc nl_mac_rate_callback(void);

// Called once on the control thread before the Rust hardware state is freed.
void nl_swift_close_hardware(void *session);

#ifdef __cplusplus
}
#endif

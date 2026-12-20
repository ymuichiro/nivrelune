#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NLRustResampler NLRustResampler;
typedef struct NLRustLoopback NLRustLoopback;

/* Immutable voice taps and history are valid only during the emit callback. */
typedef void (*NLResamplerEmit)(void *context,float raw,const float *voice_taps,const float *history);
NLRustResampler *nl_resampler_create(void);
void nl_resampler_destroy(NLRustResampler *resampler);
int32_t nl_resampler_configure(NLRustResampler *resampler,double rate);
void nl_resampler_feed(NLRustResampler *resampler,const float *pcm,size_t count,void *context,NLResamplerEmit emit);
float nl_resampler_voice_sample(const float *voice_taps,const float *history);

typedef struct {
    float raw;
    float rendered;
    float gain;
} NLRustMixSample;
NLRustMixSample nl_mix_sample(float raw,float raw_next,float wet,float wet_next,
                              int32_t position,double fraction,float gain,int32_t use_wet,int32_t has_wet);
double nl_playout_filter(double filtered,double position,uint32_t depth,int32_t target,int32_t quantum);
double nl_playout_ratio(double filtered);
int32_t nl_target_blocks(double rate,uint32_t input_size,uint32_t output_size,int32_t batch);

int32_t nl_wire_valid_profile(const uint8_t *bytes,size_t length);
int32_t nl_wire_valid_pcm(const float *samples,size_t count);
void nl_wire_wipe(uint8_t *bytes,size_t count);

NLRustLoopback *nl_loopback_create(void);
void nl_loopback_destroy(NLRustLoopback *loopback);
void nl_loopback_select(NLRustLoopback *loopback,uint32_t client);
uint32_t nl_loopback_writer(const NLRustLoopback *loopback);
void nl_loopback_write(NLRustLoopback *loopback,uint32_t client,int64_t first,const float *pcm,uint32_t count,uint64_t now);
uint32_t nl_loopback_read(const NLRustLoopback *loopback,int64_t first,float *pcm,uint32_t count,uint64_t now,uint64_t max_age);

#ifdef __cplusplus
}
#endif

#pragma once
#include "../../Audio/Bridge.h"
#include "../../Core/include/audio.h"
void nl_test_configure(NLEngine *, int32_t);
void nl_test_ingest(NLEngine *, const float *, int32_t);
void nl_test_play(NLEngine *, float *, int32_t);
uint64_t nl_test_generation(NLEngine *);
uint64_t nl_test_histogram(NLEngine *,int32_t);

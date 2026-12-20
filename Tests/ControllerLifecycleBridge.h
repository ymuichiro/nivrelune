#pragma once
#include "../Audio/Bridge.h"
#ifdef __cplusplus
extern "C" {
#endif
int32_t fixture_engine_count(void);
int32_t fixture_engine_creations(void);
int32_t fixture_worker_launches(void);
int32_t fixture_engine_muted(void);
int32_t fixture_comparison_private(void);
int32_t fixture_worker_requested(void);
int32_t fixture_debug_armed(void);
void fixture_set_mlx_available(int32_t available);
void fixture_mark_live(void);
void fixture_mark_fault(int32_t mode);
void fixture_finish_enrollment(void);
void fixture_finish_comparison(void);
#ifdef __cplusplus
}
#endif

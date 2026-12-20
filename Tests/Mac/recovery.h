#pragma once
#include "../../Audio/Bridge.h"
#ifdef __cplusplus
extern "C" {
#endif
int32_t recovery_selected_mlx(void);
int32_t recovery_backend(void);
int32_t recovery_kill_child(void);
int32_t recovery_step(void);
int32_t recovery_mode(void);
typedef struct {
    double targetBefore, targetAfter, otherBefore, otherAfter;
    uint64_t blocks, measured;
} RecoveryQuality;
// Sample-clock quality replay in the already recovered engine; returns 1 on pass.
int32_t recovery_quality(const float *samples,int32_t count,RecoveryQuality *result);
#ifdef __cplusplus
}
#endif

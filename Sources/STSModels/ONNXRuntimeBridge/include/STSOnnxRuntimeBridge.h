#ifndef STS_ONNX_RUNTIME_BRIDGE_H
#define STS_ONNX_RUNTIME_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct STSVADSession STSVADSession;

STSVADSession *sts_vad_create_session(
    const char *model_path,
    char *error_message,
    size_t error_message_capacity
);

int sts_vad_run_vad(
    STSVADSession *session,
    const float *samples,
    size_t sample_count,
    const float *state,
    size_t state_count,
    int64_t sample_rate,
    float *probability,
    float *next_state,
    size_t next_state_count,
    char *error_message,
    size_t error_message_capacity
);

void sts_vad_destroy_session(STSVADSession *session);

#ifdef __cplusplus
}
#endif

#endif
